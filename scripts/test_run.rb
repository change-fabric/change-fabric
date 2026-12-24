# frozen_string_literal: true

require 'open3'
require 'optparse'
require 'rbconfig'
require 'shellwords'
require_relative 'test_manifest'
require_relative 'changed_tests'
require_relative 'test_shards'
require 'json'
require 'tmpdir'
require 'securerandom'
require 'etc'
require 'find'

# The one local test runner. It reads test/manifest.yml and runs the chosen
# files lane by lane (parallel, serial, container), one ruby process per lane,
# one lane after another: the parallel lane is not yet run in parallel.
#
#   --full         (default) every lane; the lanes together must hold every
#                  test/*_test.rb exactly once, or nothing runs
#   --lane L       one lane
#   --system S     one system's files
#   --changed      files for the paths changed against origin/main, plus
#                  staged, unstaged and untracked ones: a changed test file, a
#                  test named after a changed file, or an entry whose covers
#                  match it
#   --files a,b    those files
#   --dry-run      print the plan and the coverage check, run nothing
#
# A lane with no files is reported by name. A selection with no files at all
# exits 1: an empty run never passes. The exit status is 1 when any lane
# fails. After the lanes it prints one total in minitest's summary format, so
# a caller reading the last summary line (TestShards.runs_in) counts every
# lane.
#
# --full also judges every skip, from the run report each lane writes: a skip
# passes only when test/skip_allowlist.yml lists it, or when the file's
# manifest entry declares env_skip node and the skip names node or
# typescript. Those environment skips are printed as not covered here. Any
# other skip fails the run, so the local pass that feeds the suite-pass cache
# cannot accept a skip CI would refuse.
module TestRun
  module_function

  # The preloads every lane process gets; the Rakefile's TEST_SHARD task
  # carries the same list (test/test_run_test.rb holds them equal).
  RUBY_OPTS = %w[-w -Itest -rgit_fixture -rhang_watchdog -rrun_report -rtest_caps].freeze
  # Files come before a `--`; what follows is minitest's own options (-n, -v).
  LOADER = 'files = ARGV.shift(ARGV.index("--")); ARGV.shift; files.each { |f| require File.expand_path(f) }'
  SUMMARY = /\A(\d+) runs, (\d+) assertions, (\d+) failures, (\d+) errors, (\d+) skips/
  BASE = 'origin/main'
  # Long enough to pull the small image once, far below the 200 s seen when stuck.
  DOCKER_WAIT = 60

  def parse(argv)
    opts = { mode: :full, dry_run: false, test_opts: [] }
    OptionParser.new do |o|
      o.on('--full') { opts[:mode] = :full }
      o.on('--lane L', TestManifest::LANES) { |v| opts.merge!(mode: :lane, lane: v) }
      o.on('--system S', TestManifest::SYSTEMS) { |v| opts.merge!(mode: :system, system: v) }
      o.on('--changed') { opts[:mode] = :changed }
      o.on('--files LIST', Array) { |v| opts.merge!(mode: :files, files: v) }
      o.on('--test-opts STRING') { |v| opts[:test_opts] = Shellwords.split(v) }
      o.on('--dry-run') { opts[:dry_run] = true }
    end.parse!(argv.dup)
    opts
  end

  # The files the options select, before they are grouped by lane.
  def select(opts, root)
    case opts[:mode]
    when :full then Dir.chdir(root) { Dir[TestManifest::GLOB].sort }
    when :lane then TestManifest.files(lane: opts[:lane], root: root)
    when :system then TestManifest.files(system: opts[:system], root: root)
    when :files then opts[:files].map { |f| f.start_with?('test/') ? f : "test/#{f}" }
    when :changed then changed(root, changed_paths(root))
    end
  end

  # [[lane, files]] in lane order. A file with no manifest entry runs in the
  # serial lane, the conservative default.
  def plan(selected, manifest)
    TestManifest::LANES.map do |lane|
      [ lane, selected.select { |f| manifest.dig(File.basename(f), 'lane').then { |l| (l || 'serial') == lane } } ]
    end
  end

  # Problems with a full plan: the union of the lanes must be every test file,
  # each once.
  def coverage_problems(plan, expected)
    planned = plan.flat_map(&:last)
    problems = planned.tally.select { |_, n| n > 1 }.keys.sort.map { |f| "#{f} is in more than one lane" }
    problems += (expected - planned).map { |f| "#{f} is in no lane (add it to #{TestManifest::PATH})" }
    problems + (planned.uniq - expected).map { |f| "#{f} is planned but not a test file" }
  end

  # The full plan straight from the manifest, so a file missing from it, or
  # listed under two lanes, shows up in coverage_problems.
  def full_plan(manifest)
    TestManifest::LANES.map do |lane|
      [ lane, manifest.select { |_, e| e['lane'] == lane }.keys.map { |n| "test/#{n}" }.sort ]
    end
  end

  def changed_paths(root)
    git = ->(*args) { Open3.capture2('git', '-C', root, *args).then { |out, st| st.success? ? out.lines(chomp: true) : [] } }
    base = git.call('merge-base', BASE, 'HEAD').first
    paths = base ? git.call('diff', '--name-only', base, 'HEAD') : []
    paths + git.call('diff', '--name-only', 'HEAD') + git.call('ls-files', '--others', '--exclude-standard')
  end

  def changed(root, paths, manifest = TestManifest.load(root))
    by_name = ChangedTests.for_paths(root, paths).select { |f| f.match?(%r{\Atest/[^/]+_test\.rb\z}) }
    by_cover = manifest.select do |_, e|
      Array(e['covers']).any? { |glob| paths.any? { |p| File.fnmatch?(glob, p, File::FNM_EXTGLOB) } }
    end.keys.map { |n| "test/#{n}" }
    (by_name + by_cover).uniq.sort
  end

  def lane_command(files, test_opts = []) = [ RbConfig.ruby, *RUBY_OPTS, '-e', LOADER, *files, '--', *test_opts ]

  # This run's id, <pid>-<8 hex>: the one the caller passed down in
  # CF_TEST_RUN_ID (a run nested in a test keeps its parent's), else a new
  # one, made once per process. test/home_fixture.rb names each file's private root after it, the
  # run report records it, and containers carry it as cf.owner.
  def run_id(env = ENV) = env.fetch('CF_TEST_RUN_ID') { @run_id ||= "#{Process.pid}-#{SecureRandom.hex(4)}" }

  # The environment each lane process gets: the run id, and RUBYOPT loading
  # test/git_fixture.rb into every child Ruby process a test starts, so a
  # subprocess inherits the isolation (see test/home_fixture.rb).
  def lane_env(root, id, env = ENV)
    preload = "-I#{File.join(File.expand_path(root), 'test')} -rgit_fixture"
    # An inherited CF_TEST_ISOLATION_PID would make the lane a "child" and
    # turn off its scrub, its leak check and its per-file roots.
    { 'CF_TEST_RUN_ID' => id, 'CF_TEST_ISOLATION_PID' => nil,
      'RUBYOPT' => [ env['RUBYOPT'], preload ].compact.reject(&:empty?).join(' ') }
  end

  # The real-home guard. A test can reach the real home without ENV (through
  # Etc.getpwuid.dir), which the in-process leak check cannot see, so each
  # lane is bracketed by a snapshot of the real ~/.claude and ~/.config,
  # found through Etc, never ENV['HOME'].
  #
  # A new top-level entry in either dir always fails. A removed one fails
  # unless LIVE_ENTRIES names it: files a running Claude session on this
  # machine creates and deletes on its own. The dirs' own mtimes are not
  # compared, since those live writes move them. ~/.claude/cf/ (less LIVE_CF),
  # ~/.claude/skills/ (recursive, mtime per entry, capped at TREE_CAP
  # entries), settings*.json and CLAUDE.md are never excluded.
  LIVE_ENTRIES = %w[history.jsonl session-env sessions shell-snapshots todos statsig projects file-history
                    paste-cache stats-cache.json].freeze
  # Under ~/.claude/cf the live session hooks write only these (measured: two
  # minutes of idle on the Mac touched exactly them); nothing else there is
  # excluded.
  LIVE_CF = %r{/\.claude/cf/(?:sessions(?:/|\z)|state/guard_events\.jsonl\z)}
  TREE_CAP = 20_000

  def home_snapshot(home = Etc.getpwuid.dir)
    claude = File.join(home, '.claude')
    snap = [ claude, File.join(home, '.config') ].to_h { |dir| [ dir, File.directory?(dir) ? Dir.children(dir).sort : [] ] }
    %w[cf skills].each { |name| snap[File.join(claude, name)] = tree(File.join(claude, name)) }
    Dir.glob([ 'settings*.json', 'CLAUDE.md' ], base: claude).each do |name|
      snap[File.join(claude, name)] = File.mtime(File.join(claude, name)).to_f
    end
    snap
  end

  # path => mtime for every entry under dir, up to TREE_CAP entries.
  def tree(dir)
    return {} unless File.directory?(dir)

    found = {}
    Find.find(dir) do |path|
      next Find.prune if path.match?(LIVE_CF)

      found[path] = File.lstat(path).mtime.to_f
      break if found.size >= TREE_CAP
    rescue SystemCallError
      next
    end
    found
  end

  # One line per watched path that differs between the snapshots.
  def home_changes(before, after)
    (before.keys | after.keys).sort.filter_map do |path|
      was, now = before[path], after[path]
      next if was == now

      case was || now
      when Array
        added = now.to_a - was.to_a
        removed = (was.to_a - now.to_a) - LIVE_ENTRIES
        next if added.empty? && removed.empty?

        "#{path}: added #{added.inspect}, removed #{removed.inspect}"
      when Hash
        changed = ((was || {}).keys | (now || {}).keys).reject { |key| was.to_h[key] == now.to_h[key] }.sort
        "#{path}: changed #{changed.first(10).inspect}#{changed.size > 10 ? " and #{changed.size - 10} more" : ''}"
      else "#{path}: #{was.nil? ? 'created' : now.nil? ? 'removed' : 'modified'}"
      end
    end
  end

  # Runs one lane's files in one process, streaming its output. Returns
  # [success, summary counts or nil].
  def run_lane(files, root, out, test_opts: [])
    summary = nil
    home = home_snapshot
    status = Open3.popen2e(lane_env(root, run_id), *lane_command(files, test_opts), chdir: root) do |stdin, io, wait|
      stdin.close
      io.each_line do |line|
        out.print line
        summary = line.match(SUMMARY)&.captures&.map(&:to_i) || summary
      end
      wait.value
    end
    touched = home_changes(home, home_snapshot)
    touched.each { |line| out.puts "test run: the lane changed the real home: #{line}" }
    [ status.success? && touched.empty?, summary ]
  end

  def run(argv, root: Dir.pwd, out: $stdout, err: $stderr, runner: method(:run_lane), docker: method(:docker_stuck?))
    opts = parse(argv)
    manifest = TestManifest.load(root)
    if opts[:mode] == :full
      lanes = full_plan(manifest)
      problems = coverage_problems(lanes, select(opts, root))
      unless problems.empty?
        problems.each { |p| err.puts "test run: #{p}" }
        return 1
      end
    else
      lanes = plan(select(opts, root), manifest)
    end
    if !opts[:dry_run] && lanes.to_h['container']&.any? && docker.call
      err.puts "test run: Docker started no container in #{DOCKER_WAIT}s, so nothing ran. This is not a test failure: restart Docker and try again"
      return 1
    end
    execute(lanes, opts, root, out, err, runner)
  rescue OptionParser::ParseError, TestManifest::Invalid => e
    err.puts "test run: #{e.message}"
    2
  end

  # Docker can answer every question and still start no container, and the
  # container lane comes last: half an hour in, its tests would hang one by one.
  # A machine without Docker is left to the tests, which say what they need.
  def docker_stuck?(runner: nil)
    require_relative 'resource_gate'
    require_relative 'triage/command'
    runner ||= Triage::Command.method(:run)
    name = "cf-test-run-#{Process.pid}"
    probe = runner.call([ 'docker', 'run', '--rm', '--name', name, ResourceGate::DOCKER_DF_IMAGE, 'true' ], DOCKER_WAIT)
    runner.call([ 'docker', 'rm', '-f', name ], 10) if probe.timed_out
    probe.timed_out
  end

  def execute(lanes, opts, root, out, err, runner)
    total = lanes.sum { |_, files| files.size }
    lanes.each { |lane, files| out.puts "test run: lane #{lane}: #{files.size} file(s)#{files.empty? ? ', nothing to run' : ''}" }
    if total.zero?
      err.puts 'test run: the selection holds no test files; nothing ran, which is not a pass'
      return 1
    end
    return 0 if opts[:dry_run]

    out.puts "test run: run id #{run_id}"
    with_run_report(opts[:mode] == :full) do |rows|
      results = lanes.reject { |_, files| files.empty? }.map do |lane, files|
        out.puts "test run: lane #{lane} starting (#{files.size} files)"
        ok, summary = opts[:test_opts].empty? ? runner.call(files, root, out) : runner.call(files, root, out, test_opts: opts[:test_opts])
        err.puts "test run: lane #{lane} printed no minitest summary" unless summary
        [ lane, ok && summary, summary ]
      end
      status = report(results, out)
      next status unless rows

      skip_problems(rows.call, TestManifest.load(root), out, err).empty? ? status : 1
    end
  end

  # Runs the block with CF_RUN_REPORT pointing at a report the lanes append
  # to: the caller's own path when it set one (only rows added during this run
  # are read), else a temp file. Yields a reader for those rows, or nil when
  # `enabled` is false.
  def with_run_report(enabled)
    return yield(nil) unless enabled

    Dir.mktmpdir('cf-test-run') do |dir|
      saved = ENV.fetch('CF_RUN_REPORT', nil)
      path = saved.to_s.empty? ? File.join(dir, 'report.jsonl') : saved
      offset = File.exist?(path) ? File.size(path) : 0
      ENV['CF_RUN_REPORT'] = path
      reader = lambda do
        next [] unless File.exist?(path)

        File.open(path) { |io| io.seek(offset) && io.read }.lines.map { |line| JSON.parse(line) }
      end
      yield reader
    ensure
      saved ? ENV['CF_RUN_REPORT'] = saved : ENV.delete('CF_RUN_REPORT')
    end
  end

  ENV_SKIP_MESSAGE = /\b(node|typescript)\b/i

  # Prints and returns the skips no rule accepts. Environment skips are
  # printed as uncovered but do not fail.
  def skip_problems(rows, manifest, out, err, allowed: TestShards.allowlist)
    skips = rows.flat_map { |row| Array(row['skips']).map { |s| [ row['file'], s['name'].to_s.split('#').last, s['message'].to_s ] } }
    env, rest = skips.reject { |file, test, _| allowed.include?([ file, test ]) }.partition do |file, _, message|
      Array(manifest.dig(File.basename(file), 'env_skip')).include?('node') && message.match?(ENV_SKIP_MESSAGE)
    end
    out.puts "test run: #{env.size} environment skip(s) not covered here (node toolchain)" unless env.empty?
    rest.each { |file, test, message| err.puts "test run: skip not on test/skip_allowlist.yml: #{file} #{test} (#{message})" }
    rest
  end

  def report(results, out)
    sums = results.filter_map(&:last).transpose.map(&:sum)
    results.each { |lane, ok, _| out.puts "test run: lane #{lane} #{ok ? 'passed' : 'FAILED'}" }
    out.puts format('%d runs, %d assertions, %d failures, %d errors, %d skips (all lanes)', *sums) unless sums.empty?
    results.all? { |_, ok, _| ok } ? 0 : 1
  end
end

exit TestRun.run(ARGV) if $PROGRAM_NAME == __FILE__
