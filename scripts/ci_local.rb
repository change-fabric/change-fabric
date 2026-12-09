#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'time'
require_relative 'suite_pass_cache'
require_relative 'test_shards'

# A local proxy for .github/workflows/ci.yml, so a PR can be admin-bypass merged
# before GitHub Actions finishes without letting a red CI onto main. It runs
# what each ci.yml job runs, prints one PASS, FAIL or SKIP line per job, writes
# a JSON receipt keyed by HEAD sha, and exits non-zero on any FAIL.
#
#   ruby scripts/ci_local.rb [--all]
#
# JOBS must name every ci.yml job and step; test/ci_local_test.rb parses ci.yml
# and fails when one has no entry, so the proxy cannot drift from CI silently.
#
# Differences from CI, on purpose: the four test shards are one full `rake test`
# (a pass recorded by suite_pass_cache for the same tree is reused, otherwise it
# runs behind suite_lock); the coverage check rebuilds the shard reports from
# the split; the platform jobs run only when their paths changed against
# origin/main (--all forces them; ci.yml itself has no such filter); installed
# node_modules are reused rather than `npm ci`ed; the Node version is whatever
# is installed. CI still runs after merge; a red main gets an immediate
# revert-or-fix PR.
module CiLocal
  STATE_DIR = File.join(Dir.home, '.claude', 'cf', 'state', 'ci-local')
  BASE = 'origin/main'
  ENV_STEP = :env # runner plumbing (checkout, setup, artifacts): nothing to run
  DEPS = '[ -d node_modules ] || npm ci'

  # job => { dir:, paths: (nil runs always), steps: { ci.yml step label => how } }.
  # A step label is the step's name, else its run text, else its uses.
  JOBS = {
    'checks' => { steps: {
      'actions/checkout@v5' => ENV_STEP, 'ruby/setup-ruby@v1' => ENV_STEP, 'actions/setup-node@v6' => ENV_STEP,
      'npm ci --ignore-scripts' => DEPS,
      'bundle exec rubocop' => 'bundle exec rubocop',
      'TypeScript smoke test' => 'npm run typecheck',
      'Native adapter contract tests' => 'npm run test:adapters',
      'site build' => "cd site && #{DEPS} && npm test && npm run build"
    } },
    'test' => { steps: {
      'actions/checkout@v5' => ENV_STEP, 'ruby/setup-ruby@v1' => ENV_STEP, 'actions/setup-node@v6' => ENV_STEP,
      'npm ci --ignore-scripts' => DEPS,
      'rake test' => :suite,
      'shard report' => :shard_reports,
      'actions/upload-artifact@v4' => ENV_STEP
    } },
    'ci' => { steps: {
      'actions/checkout@v5' => ENV_STEP, 'ruby/setup-ruby@v1' => ENV_STEP,
      'checks and every shard passed' => :needs,
      'actions/download-artifact@v4' => ENV_STEP,
      'shards covered every test file' => :shard_verify
    } },
    'platform' => { dir: 'platform/api', paths: %w[platform/api/**/* .github/workflows/ci.yml], steps: {
      'actions/checkout@v5' => ENV_STEP, 'actions/setup-node@v6' => ENV_STEP,
      'npm ci' => DEPS,
      'typecheck' => 'npm run typecheck',
      'vitest' => 'npm test',
      'migrations match the schema' => 'npx drizzle-kit check',
      'lambda bundle builds' => 'npm run build'
    } },
    'platform-web' => { dir: 'platform/web', paths: %w[platform/web/**/* .github/workflows/ci.yml], steps: {
      'actions/checkout@v5' => ENV_STEP, 'actions/setup-node@v6' => ENV_STEP,
      'npm ci' => DEPS,
      'typecheck' => 'npm run typecheck',
      'vitest' => 'npm test',
      'app bundle builds' => 'npm run build'
    } }
  }.freeze

  ORDER = %w[checks platform platform-web test ci].freeze

  module_function

  def step_label(step) = step['name'] || step['run'] || step['uses']

  def git(root, *args)
    out, status = Open3.capture2e('git', '-C', root, *args)
    status.success? ? out.strip : nil
  end

  def applies?(job, changed, all: false)
    paths = JOBS.fetch(job)[:paths]
    all || paths.nil? || changed.any? { |file| paths.any? { |glob| File.fnmatch?(glob, file, File::FNM_PATHNAME) } }
  end

  def changed_files(root) = git(root, 'diff', '--name-only', "#{BASE}...HEAD").to_s.lines.map(&:strip)

  # One job's result: { 'status' => PASS|FAIL|SKIP, 'steps' => {label => status} }.
  # Every step runs even after a failure, as in ci.yml's `if: !cancelled()`.
  def run_job(name, ctx)
    spec = JOBS.fetch(name)
    return { 'status' => 'SKIP', 'note' => "no changes under #{spec[:paths].join(', ')}" } unless applies?(name, ctx[:changed], all: ctx[:all])

    steps = spec[:steps].reject { |_, how| how == ENV_STEP }.to_h do |label, how|
      ok = how.is_a?(Symbol) ? send(how, ctx) : ctx[:sh].call(how, File.join(ctx[:root], spec[:dir].to_s), "#{name}-#{label}")
      [ label, ok ? 'PASS' : 'FAIL' ]
    end
    { 'status' => steps.value?('FAIL') ? 'FAIL' : 'PASS', 'steps' => steps }
  end

  # The full suite for this tree: a recorded pass is reused, else it runs behind
  # suite_lock (and the Rakefile records the pass on success).
  def suite(ctx)
    if SuitePassCache.hit?(ctx[:root], ctx[:tree])
      ctx[:suite] = { 'source' => 'suite-pass cache', 'runs' => nil }
      return true
    end
    log = File.join(ctx[:logs], 'test-rake.log')
    cmd = "set -o pipefail; ruby scripts/suite_lock.rb -- bundle exec rake test 2>&1 | tee #{log}"
    ok = ctx[:sh].call(cmd, ctx[:root], 'test-suite', stream: true)
    ctx[:suite] = { 'source' => 'ran', 'runs' => File.exist?(log) ? TestShards.runs_in(File.read(log)) : nil }
    ok
  end

  # The four shard reports CI uploads, rebuilt from the split. With a cached
  # pass the run count is unknown, so only file coverage is checked.
  def shard_reports(ctx)
    runs = ctx.dig(:suite, 'runs')
    ctx[:reports] = (1..4).map do |i|
      { 'shard' => "#{i}/4", 'files' => Dir.chdir(ctx[:root]) { TestShards.for_spec("#{i}/4") }, 'runs' => i == 1 ? runs.to_i : 0 }
    end
    true
  end

  def shard_verify(ctx)
    return false unless ctx[:reports]

    floor = ctx.dig(:suite, 'runs') ? TestShards::MIN_RUNS : 0
    # The local suite runs in one process, so every run is counted on shard 1
    # and shards 2 to 4 carry 0: the per-shard floor applies only to CI's
    # real shards. The total floor above still holds.
    errors = Dir.chdir(ctx[:root]) do
      TestShards.problems(ctx[:reports], TestShards.files, min_runs: floor, min_shard_runs: 0)
    end
    errors.each { |e| ctx[:out].puts "  test shards: #{e}" }
    errors.empty?
  end

  def needs(ctx) = %w[checks test].all? { |job| ctx[:results].dig(job, 'status') == 'PASS' }

  # Output goes to a log under the state dir; a streamed (long) step also tells
  # the human where its log is, since suite_lock may queue for a while.
  def default_sh(logs)
    lambda do |cmd, dir, label, stream: false|
      log = File.join(logs, "#{label.gsub(/[^\w.-]+/, '_')}.log")
      warn "  running: #{cmd[0, 90]} (log #{log})" if stream
      system('bash', '-ec', cmd, chdir: dir, out: stream ? File::NULL : log, err: stream ? File::NULL : %i[child out])
    end
  end

  def run(root: Dir.pwd, all: false, state_dir: STATE_DIR, out: $stdout, sh: nil, changed: nil)
    sha = git(root, 'rev-parse', 'HEAD')
    ctx = { root: root, all: all, out: out, results: {}, tree: git(root, 'rev-parse', 'HEAD^{tree}') }
    ctx[:logs] = File.join(state_dir, sha.to_s)
    FileUtils.mkdir_p(ctx[:logs])
    ctx[:sh] = sh || default_sh(ctx[:logs])
    ctx[:changed] = changed || changed_files(root)
    JOBS.each_key.sort_by { |j| ORDER.index(j) }.each do |job|
      started = Time.now
      result = ctx[:results][job] = run_job(job, ctx)
      detail = result['note'] || result['steps'].select { |_, s| s == 'FAIL' }.keys.join(', ')
      out.puts format('%-4s %-13s %4ds %s', result['status'], job, Time.now - started, detail).rstrip
    end
    write_receipt(ctx, sha, state_dir)
  end

  def write_receipt(ctx, sha, state_dir)
    # A run is only evidence for the tree it started on: HEAD and the checkout
    # must still match it, or an edit made mid-run (or while the suite waited
    # for its lock) would be certified without having been tested.
    unchanged = git(ctx[:root], 'rev-parse', 'HEAD') == sha && git(ctx[:root], 'status', '--porcelain') == '' &&
                git(ctx[:root], 'rev-parse', 'HEAD^{tree}') == ctx[:tree]
    ctx[:out].puts 'FAIL checkout changed while the run was in progress; rerun' unless unchanged
    pass = unchanged && ctx[:results].values.none? { |r| r['status'] == 'FAIL' }
    path = File.join(state_dir, "#{sha}.json")
    body = { 'sha' => sha, 'tree' => ctx[:tree], 'base' => git(ctx[:root], 'rev-parse', BASE), 'at' => Time.now.utc.iso8601,
             'pass' => pass, 'unchanged' => unchanged, 'suite' => ctx[:suite], 'jobs' => ctx[:results] }
    File.write(path, JSON.pretty_generate(body))
    ctx[:out].puts "ci_local #{pass ? 'PASS' : 'FAIL'} at #{sha[0, 12]} (#{path})"
    pass ? 0 : 1
  end

  # True only when the receipt written for `sha` names that sha and passed. A
  # missing or unreadable receipt is no pass.
  def pass_at?(sha, state_dir: STATE_DIR)
    body = JSON.parse(File.read(File.join(state_dir, "#{sha}.json")))
    body['sha'] == sha && body['pass'] == true
  rescue SystemCallError, JSON::ParserError
    false
  end

  # A receipt is for HEAD, so a dirty tree or one behind origin/main proves nothing.
  def preflight(root)
    filters = SuitePassCache::FILTER_VARS.reject { |name| ENV.fetch(name, '').empty? }
    return "unset #{filters.join(', ')}: an inherited suite filter would narrow the run" unless filters.empty?
    return "git fetch origin main failed; refusing to trust a stale #{BASE}" if git(root, 'fetch', '-q', 'origin', 'main').nil?
    return 'worktree has uncommitted or untracked files; commit or clean first' unless git(root, 'status', '--porcelain').to_s.empty?
    return "HEAD is not rebased on #{BASE}" unless system('git', '-C', root, 'merge-base', '--is-ancestor', BASE, 'HEAD')

    nil
  end

  def main(argv)
    problem = preflight(Dir.pwd)
    return warn("ci_local: #{problem}") || 2 if problem

    run(all: argv.include?('--all'))
  end
end

exit(CiLocal.main(ARGV)) if $PROGRAM_NAME == __FILE__
