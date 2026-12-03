#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'open3'
require 'tmpdir'
require_relative 'change_frontmatter'
require_relative 'change_schema'

# Report-only test detector for the cf:test-quality rubric. It reads the tests
# a git range adds or changes (signals) or every test file in a tree (audit)
# and reports focused or skipped tests, tests with no assertion, tautologies,
# weakened assertions and a mock audit. It is a signal, never a gate: it exits
# 0 always, except 2 on a usage error, and nothing here blocks a push or merge.
#
# The Ruby side owns git and the report. The TypeScript and JavaScript parsing
# is scripts/test_signals_ts.cjs, which loads the target repo's own
# `typescript` package. Without `node` or that package the TypeScript fields
# are null with a note. Uses only the Ruby standard library, and every
# subprocess takes an argument array.
#
# Assertion states per test: has_assertion, no_assertion (every call resolved
# and none asserts) and unknown (a call could not be resolved). Only
# no_assertion is exact. Unknown is reported and never blocks.
module TestSignals
  VERSION = 1
  # Equal to the `auto: paths:` list in skills/test-quality/SKILL.md; a test
  # keeps the two in step.
  TEST_GLOBS = [
    '**/test/**',
    '**/tests/**',
    '**/spec/**',
    '**/__tests__/**',
    '**/e2e/**',
    '**/*.{test,spec}.{js,jsx,mjs,cjs,ts,tsx,mts,cts}',
    '**/*_test.rb',
    '**/test_*.py',
    '**/*Test.php'
  ].freeze
  TS_EXTENSIONS = %w[.js .jsx .mjs .cjs .ts .tsx .mts .cts].freeze
  LANGUAGE_EXTENSIONS = { 'ruby' => %w[.rb], 'python' => %w[.py], 'php' => %w[.php] }.freeze
  OTHER_CODE_EXTENSIONS = %w[.go .java .kt .swift .rs .cs .scala .ex .exs .clj .c .cc .cpp].freeze
  WALKER = File.join(__dir__, 'test_signals_ts.cjs')
  EXACT_RULES = %w[focused_test skipped_test no_assertion].freeze
  DIFF_ONLY_RULES = %w[assertion_removed expected_changed].freeze
  GLOB_FLAGS = File::FNM_PATHNAME | File::FNM_EXTGLOB
  USAGE = <<~TEXT
    usage: test_signals.rb signals --base REF [--head REF] [--repo DIR] [--json]
           test_signals.rb audit [--repo DIR] [--json]
           test_signals.rb reasons --base REF --body FILE [--head REF] [--repo DIR] [--json]
           test_signals.rb risk --base REF [--head REF] [--repo DIR] [--bug-fix] [--json]
  TEXT

  module_function

  def test_file?(path)
    TEST_GLOBS.any? { |glob| File.fnmatch?(glob, path, GLOB_FLAGS) }
  end

  def ts_file?(path)
    TS_EXTENSIONS.include?(File.extname(path))
  end

  # Counts test files in languages the detector does not parse, so an
  # unparsed language shows as unchecked files and never as zero findings.
  def unchecked_languages(paths)
    counts = LANGUAGE_EXTENSIONS.transform_values { 0 }.merge('other' => 0)
    paths.each do |path|
      ext = File.extname(path)
      lang = LANGUAGE_EXTENSIONS.find { |_name, exts| exts.include?(ext) }&.first
      lang ||= 'other' if OTHER_CODE_EXTENSIONS.include?(ext)
      counts[lang] += 1 if lang
    end
    counts
  end

  # A git repo and the notes a run collects. Every failure nulls one field.
  class Repo
    attr_reader :dir, :notes

    def initialize(dir)
      @dir = File.expand_path(dir)
      @notes = []
    end

    def git(*args)
      out, err, status = Open3.capture3('git', '-C', dir, *args)
      raise "git #{args.first} failed: #{err.strip}" unless status.success?

      out
    end

    def rev(ref)
      out, err, status = Open3.capture3('git', '-C', dir, 'rev-parse', '--verify', "#{ref}^{commit}")
      raise ArgumentError, "unknown ref #{ref}: #{err.strip}" unless status.success?

      out.strip
    end

    # Extracts the tree at a ref into a directory, so helper imports resolve
    # against that ref and the working tree is never touched.
    def extract(ref, into)
      statuses = Open3.pipeline([ 'git', '-C', dir, 'archive', ref ], [ 'tar', '-x', '-C', into ])
      raise "git archive #{ref} failed" unless statuses.all?(&:success?)
    end

    def note(text)
      @notes << text
      nil
    end
  end

  # Runs the TypeScript walker over a tree and returns its records, or nil
  # with a reason when it cannot run.
  module Walker
    module_function

    def run(root:, ts_root:, files:)
      return [ [], nil ] if files.empty?

      out, err, status = Open3.capture3('node', WALKER, stdin_data: JSON.generate('root' => root, 'tsRoot' => ts_root, 'files' => files))
      return [ nil, "walker failed: #{err.lines.first.to_s.strip}" ] unless status.success?

      records = out.lines.filter_map { |line| parse_line(line) }
      unavailable = records.find { |rec| rec['kind'] == 'unavailable' }
      return [ nil, unavailable['reason'] ] if unavailable

      [ records, nil ]
    rescue Errno::ENOENT
      [ nil, 'node not found' ]
    end

    def parse_line(line)
      JSON.parse(line)
    rescue JSON::ParserError
      nil
    end
  end

  # What the walker found in one tree, grouped for the rule code.
  Scan = Struct.new(:tests, :markers, :mocks, :conditionals, :parse_errors, keyword_init: true) do
    def self.from(records)
      by = records.group_by { |rec| rec['kind'] }
      new(tests: by.fetch('test', []), markers: by.fetch('marker', []), mocks: by.fetch('mock', []),
          conditionals: by.fetch('conditional_skip', []), parse_errors: by.fetch('parse_error', []))
    end
  end

  # Scopes a scan to lines: nil means every line (audit), else per-file added lines.
  class Scope
    # `deleted` holds the lines next to a pure deletion, so a test that only
    # lost lines still counts as changed.
    def initialize(added, deleted = {})
      @added = added
      @deleted = deleted
    end

    def all? = @added.nil?

    def line?(path, line)
      return true if all?

      lines = @added[path]
      lines == :all || lines&.include?(line)
    end

    def range?(path, first, last)
      return true if all?

      lines = @added[path]
      return true if lines == :all

      ((lines || []) + (@deleted[path] || [])).any? { |n| n.between?(first, last) }
    end
  end

  def signals(repo:, base:, head:)
    repo = Repo.new(repo)
    base_sha = repo.rev(base)
    head_sha = repo.rev(head)
    changed = repo.git('diff', '--name-status', '-M', '--diff-filter=AMR', base_sha, head_sha).lines.map { |row| status_row(row) }
    changed = changed.select { |row| test_file?(row[:path]) }
    added, deleted = diff_lines(repo, base_sha, head_sha, changed)
    ts_rows = changed.select { |row| ts_file?(row[:path]) }
    report = new_report('signals', base: base_sha, head: head_sha)
    report['files'] = ts_rows.size
    report['unchecked']['languages'] = unchecked_languages(changed.map { |row| row[:path] }.reject { |path| ts_file?(path) })
    scan_signals(repo, report, ts_rows, base_sha, head_sha, Scope.new(added, deleted))
    report['notes'].concat(repo.notes)
    report
  end

  def audit(repo:)
    repo = Repo.new(repo)
    paths = tracked_files(repo).select { |path| test_file?(path) }
    ts = paths.select { |path| ts_file?(path) }
    report = new_report('audit')
    report['files'] = ts.size
    report['not_applicable'] = DIFF_ONLY_RULES.map { |rule| { 'rule' => rule, 'reason' => 'not applicable (needs a diff)' } }
    report['unchecked']['languages'] = unchecked_languages(paths.reject { |path| ts_file?(path) })
    records, reason = Walker.run(root: repo.dir, ts_root: repo.dir, files: ts)
    if records
      apply_walker(report, Scan.from(records), Scope.new(nil), nil, 'scope' => 'present')
    else
      walker_unavailable(report, reason)
    end
    report['notes'].concat(repo.notes)
    report
  end

  def new_report(mode, base: nil, head: nil)
    report = { 'version' => VERSION, 'mode' => mode }
    report.merge!('base' => base, 'head' => head) if mode == 'signals'
    report.merge(
      'files' => 0, 'signals' => [], 'assertion_states' => nil, 'mocks' => nil, 'not_applicable' => [],
      'unchecked' => { 'languages' => {}, 'typescript_walker' => 'not run' }, 'notes' => []
    )
  end

  def status_row(row)
    status, from, to = row.chomp.split("\t")
    { status: status[0], base_path: status.start_with?('R') ? from : to || from, path: to || from }
  end

  def tracked_files(repo)
    repo.git('ls-files', '-z').split("\0")
  rescue StandardError
    repo.note('file list unavailable: not a git repo, scanned the tree')
    Dir.glob('**/*', base: repo.dir).select { |p| File.file?(File.join(repo.dir, p)) && !p.match?(%r{\A(node_modules|\.git)/}) }
  end

  # Added line numbers per path (a newly added file is every line) and the
  # lines next to pure deletions.
  def diff_lines(repo, base, head, rows)
    added = rows.select { |row| row[:status] == 'A' }.to_h { |row| [ row[:path], :all ] }
    deleted = {}
    current = nil
    repo.git('diff', '-U0', '--src-prefix=a/', '--dst-prefix=b/', base, head).each_line do |line|
      current = line.chomp.delete_prefix('+++ b/') if line.start_with?('+++ b/')
      next unless (m = line.match(/\A@@ -\S+ \+(\d+)(?:,(\d+))? @@/))
      next if added[current] == :all

      start = m[1].to_i
      count = (m[2] || '1').to_i
      (deleted[current] ||= []).push(start, start + 1) if count.zero?
      (added[current] ||= []).concat((start...(start + count)).to_a)
    end
    [ added, deleted ]
  end

  def scan_signals(repo, report, rows, base, head, scope)
    Dir.mktmpdir('test-signals-') do |tmp|
      head_dir = File.join(tmp, 'head')
      Dir.mkdir(head_dir)
      repo.extract(head, head_dir)
      records, reason = Walker.run(root: head_dir, ts_root: repo.dir, files: rows.map { |r| r[:path] })
      return walker_unavailable(report, reason) unless records

      head_scan = Scan.from(records)
      base_tests = base_tests_for(repo, tmp, base, rows)
      apply_walker(report, head_scan, scope, base_tests, 'scope' => 'added', 'rows' => rows)
    end
  rescue StandardError => e
    walker_unavailable(report, "walker unavailable: #{e.message}")
  end

  # Tests of the changed files as they stood at base, keyed by head path.
  def base_tests_for(repo, tmp, base, rows)
    existing = rows.reject { |row| row[:status] == 'A' }
    return {} if existing.empty?

    base_dir = File.join(tmp, 'base')
    Dir.mkdir(base_dir)
    repo.extract(base, base_dir)
    records, reason = Walker.run(root: base_dir, ts_root: repo.dir, files: existing.map { |r| r[:base_path] })
    return repo.note("base tests unavailable: #{reason}") && {} unless records

    by_base = Scan.from(records).tests.group_by { |t| t['file'] }
    existing.to_h { |row| [ row[:path], by_base.fetch(row[:base_path], []) ] }
  end

  def walker_unavailable(report, reason)
    report['unchecked']['typescript_walker'] = "unavailable: #{reason}"
    report['notes'] << "TypeScript checks unavailable: #{reason}"
    report
  end

  def apply_walker(report, scan, scope, base_tests, opts)
    scope_name = opts.fetch('scope')
    report['unchecked']['typescript_walker'] = 'ran'
    scan.parse_errors.each { |rec| report['notes'] << "#{rec['file']}: #{rec['reason']}, not checked" }
    tests = scan.tests.select { |t| scope.range?(t['file'], t['line'], t['end_line']) }
    signals = []
    add = lambda do |rule, rec, extra|
      signals << { 'rule' => rule, 'exact' => EXACT_RULES.include?(rule), 'path' => rec['file'], 'line' => rec['line'],
                   'scope' => scope_name }.merge(extra)
    end
    marker_signals(scan, scope, add)
    tests.each { |t| test_signals(t, add) }
    diff_signals(tests, base_tests, add) if base_tests
    mock_signals(scan, scope, report, add)
    report['assertion_states'] = tally(tests)
    report['signals'] = signals.sort_by { |s| [ s['path'], s['line'], s['rule'] ] }
  end

  def marker_signals(scan, scope, add)
    scan.markers.each do |m|
      next unless scope.line?(m['file'], m['line'])

      rule = m['marker'] == 'focused' ? 'focused_test' : 'skipped_test'
      add.call(rule, m, 'test' => m['title'], 'detail' => "#{m['form']} left in")
    end
    scan.conditionals.each do |c|
      add.call('conditional_skip', c, 'test' => c['test'], 'detail' => c['detail']) if scope.line?(c['file'], c['line'])
    end
  end

  def test_signals(test, add)
    base = { 'test' => test['title'], 'assertion_state' => test['state'] }
    case test['state']
    when 'no_assertion'
      add.call('no_assertion', test, base.merge('detail' => "#{test['calls']} calls, all resolved, 0 assertions"))
    when 'unknown'
      add.call('assertion_unknown', test, base.merge('detail' => "unresolved: #{test['unresolved'].join('; ')}"))
    end
    test['tautologies'].each do |t|
      add.call('tautology', test.merge('line' => t['line']), base.merge('detail' => t['detail']))
    end
    add.call('mock_only_assertion', test, base.merge('detail' => 'every assertion is a bare call or count check on a mock')) if test['mock_only']
  end

  # Existing tests, matched by file and title path, compared with their base.
  def diff_signals(tests, base_tests, add)
    tests.group_by { |t| [ t['file'], t['title'] ] }.each do |(file, _title), group|
      before = base_tests.fetch(file, []).select { |b| b['title'] == group.first['title'] }
      group.each_with_index do |head, i|
        base = before[i]
        next unless base

        removed_or_changed(head, base, add)
      end
    end
  end

  def removed_or_changed(head, base, add)
    extra = { 'test' => head['title'], 'assertion_state' => head['state'] }
    if head['assertions'] < base['assertions']
      add.call('assertion_removed', head, extra.merge('detail' => "assertions went from #{base['assertions']} to #{head['assertions']}"))
    end
    gone = multiset_minus(base['expected'], head['expected'])
    came = multiset_minus(head['expected'], base['expected'])
    return if gone.empty? || came.empty?

    add.call('expected_changed', head, extra.merge('detail' => "expected #{gone.first} became #{came.first} under the same title"))
  end

  def multiset_minus(left, right)
    rest = right.dup
    left.reject do |item|
      idx = rest.index(item)
      idx && rest.delete_at(idx)
    end
  end

  def mock_signals(scan, scope, report, add)
    mocks = scan.mocks.select { |m| scope.line?(m['file'], m['line']) }
    mocks.select { |m| m['own'] }.each do |m|
      add.call('own_module_mock', m, 'test' => '', 'detail' => "mocks #{m['spec']}, the repo's own code")
    end
    report['mocks'] = {
      'files_with_mocks' => mocks.map { |m| m['file'] }.uniq.size,
      'own_module_mocks' => mocks.count { |m| m['own'] },
      'boundary_mocks' => mocks.count { |m| !m['own'] }
    }
  end

  def tally(tests)
    counts = { 'has_assertion' => 0, 'no_assertion' => 0, 'unknown' => 0 }
    tests.each { |t| counts[t['state']] += 1 }
    counts
  end

  # Weakening reasons. The agent states, per weakening, the spec or
  # requirement that justifies it in a `## Test changes` block of the PR body:
  # one line per weakening, `<path> :: <test title> :: <justification>`. A
  # weakening is an assertion_removed or expected_changed signal. This returns
  # the ones no line covers. The machine finds the weakening; a reviewer
  # judges the stated reason, which is never graded here. Report-only.
  TEST_CHANGES_HEADING = /\A##\s+Test changes\s*\z/i
  REASON_LINE_PREFIX = /\A\s*(?:[-*+]\s+(?:\[[ xX]\]\s+)?)?/
  FIELD_SEPARATOR = ' :: '

  def reasons(repo:, base:, head:, body:)
    report = signals(repo:, base:, head:)
    weakenings = report['signals'].select { |s| DIFF_ONLY_RULES.include?(s['rule']) }
    entries, found = parse_test_changes(body)
    explained, unexplained = weakenings.partition { |s| covering_entry(entries, s) }
    notes = report['notes'].dup
    notes << 'no `## Test changes` block in the PR body' unless found
    {
      'version' => VERSION, 'mode' => 'reasons', 'base' => report['base'], 'head' => report['head'],
      'block_found' => found, 'weakenings' => weakenings.size, 'explained' => explained.size,
      'unexplained' => unexplained, 'unchecked' => report['unchecked'], 'notes' => notes
    }
  end

  # Returns the entries of the `## Test changes` block and whether it exists.
  # A line with an empty justification is not an entry, so it covers nothing.
  def parse_test_changes(body)
    inside = false
    found = false
    entries = []
    body.to_s.each_line do |line|
      text = line.chomp.strip
      if text.start_with?('## ') || text == '##'
        inside = TEST_CHANGES_HEADING.match?(text)
        found ||= inside
        next
      end
      entry = inside && reason_entry(line)
      entries << entry if entry
    end
    [ entries, found ]
  end

  def reason_entry(line)
    fields = line.sub(REASON_LINE_PREFIX, '').chomp.split(FIELD_SEPARATOR, 3).map { |f| f.strip.delete_prefix('`').delete_suffix('`').strip }
    return nil unless fields.size == 3 && fields.none?(&:empty?)

    { path: fields[0].delete_prefix('./'), title: fields[1], reason: fields[2] }
  end

  def covering_entry(entries, signal)
    entries.find { |e| e[:path] == signal['path'] && e[:title] == signal['test'] }
  end

  # A branch name or commit subject that starts with `fix` (a conventional
  # prefix, `fix:`, `fix(scope):`, `fix/` or the word Fix) marks a bug fix.
  # `fixture` does not match.
  BUG_FIX_PREFIX = /\Afix(?:es|ed)?\b/i

  # Reports whether a range is a bug fix and which changed paths match the
  # globs CHANGE.md declares risky at the base ref (the declaration in force
  # before the change, so a branch cannot shrink its own list). Report-only: no
  # CHANGE.md, no field or a malformed field means an empty list and a note.
  def risk(repo:, base:, head:, bug_fix: false)
    repo = Repo.new(repo)
    base_sha = repo.rev(base)
    head_sha = repo.rev(head)
    reasons = bug_fix_reasons(repo, base_sha, head_sha, bug_fix)
    globs = risky_globs(repo, base_sha)
    paths = repo.git('diff', '--name-only', '-z', base_sha, head_sha).split("\0")
    hits = paths.select { |path| globs.any? { |glob| risky_match?(glob, path) } }
    {
      'version' => VERSION, 'mode' => 'risk', 'base' => base_sha, 'head' => head_sha,
      'bug_fix' => !reasons.empty?, 'bug_fix_reasons' => reasons,
      'risky_paths_declared' => globs, 'risky_paths_hit' => hits, 'notes' => repo.notes
    }
  end

  # File.fnmatch? with FNM_PATHNAME does not let a trailing `/**` reach nested
  # files, so a glob ending in `/**` matches when any ancestor directory of the
  # path matches the glob without that suffix.
  def risky_match?(glob, path)
    return true if File.fnmatch?(glob, path, GLOB_FLAGS)
    return false unless glob.end_with?('/**')

    stem = glob.delete_suffix('/**')
    dirs = path.split('/')[0...-1]
    (1..dirs.size).any? { |n| File.fnmatch?(stem, dirs.first(n).join('/'), GLOB_FLAGS) }
  end

  def bug_fix_reasons(repo, base, head, forced)
    reasons = []
    reasons << 'caller passed --bug-fix' if forced
    branch = repo.git('rev-parse', '--abbrev-ref', 'HEAD').strip
    reasons << "branch name #{branch}" if BUG_FIX_PREFIX.match?(branch)
    repo.git('log', '--format=%s', "#{base}..#{head}").each_line do |line|
      subject = line.chomp
      reasons << "commit subject #{subject}" if BUG_FIX_PREFIX.match?(subject)
    end
    reasons
  rescue StandardError
    repo.note('branch and commit subjects unavailable')
    reasons
  end

  # The declared globs, or [] with a note when CHANGE.md or the field is
  # absent or does not validate. A directory glob ending in / covers its tree.
  def risky_globs(repo, base)
    text, _err, status = Open3.capture3('git', '-C', repo.dir, 'show', "#{base}:CHANGE.md")
    return [] unless status.success?

    block = ChangeFrontmatter.parse(text).dig('change_config', 'test_quality')
    problems = ChangeSchema.test_quality_errors(block)
    return Array(block && block['risky_paths']).map { |g| g.end_with?('/') ? "#{g}**" : g } if problems.empty?

    repo.note("risky_paths ignored: #{problems.join('; ')}")
    []
  rescue StandardError
    repo.note('risky_paths ignored: CHANGE.md frontmatter unreadable')
    []
  end

  def format_risk(report)
    lines = [ "test_signals risk: bug_fix #{report['bug_fix']}, #{report['risky_paths_hit'].size} risky paths hit" ]
    report['bug_fix_reasons'].each { |r| lines << "  bug fix: #{r}" }
    report['risky_paths_hit'].each { |path| lines << "  risky: #{path}" }
    report['notes'].each { |n| lines << "note: #{n}" }
    lines.join("\n")
  end

  def format_reasons(report)
    lines = [ "test_signals reasons: #{report['weakenings']} weakenings, #{report['explained']} explained, #{report['unexplained'].size} unexplained" ]
    report['unexplained'].each do |s|
      lines << "  #{s['path']}:#{s['line']} #{s['rule']} #{s['test']} - #{s['detail']}"
    end
    lines << "typescript walker: #{report['unchecked']['typescript_walker']}"
    report['notes'].each { |n| lines << "note: #{n}" }
    lines.join("\n")
  end

  def format_report(report)
    lines = [ "test_signals #{report['mode']}: #{report['files']} TypeScript or JavaScript test files, #{report['signals'].size} signals" ]
    report['signals'].each do |s|
      kind = s['exact'] ? 'exact' : 'hint'
      lines << "  #{s['path']}:#{s['line']} #{s['rule']} (#{kind}, #{s['scope']}) #{s['test']} - #{s['detail']}"
    end
    states = report['assertion_states']
    lines << "assertion states: #{states ? states.map { |k, v| "#{k} #{v}" }.join(', ') : 'unavailable'}"
    mocks = report['mocks']
    lines << "mocks: #{mocks ? mocks.map { |k, v| "#{k} #{v}" }.join(', ') : 'unavailable'}"
    report['not_applicable'].each { |na| lines << "not applicable: #{na['rule']} (#{na['reason']})" }
    lines << "unchecked languages: #{report['unchecked']['languages'].map { |k, v| "#{k} #{v}" }.join(', ')}"
    lines << "typescript walker: #{report['unchecked']['typescript_walker']}"
    report['notes'].each { |n| lines << "note: #{n}" }
    lines.join("\n")
  end

  # Command line. Always exits 0 except 2 on a usage error.
  module CLI
    VALUE_FLAGS = %w[--base --head --repo --body].freeze
    COMMANDS = %w[signals audit reasons risk].freeze

    def self.run(argv, out: $stdout, err: $stderr)
      command, *rest = argv
      return usage(err) unless COMMANDS.include?(command)

      flags = parse(rest)
      return usage(err) unless flags
      return usage(err) if command != 'audit' && !flags['base']
      return usage(err) if command == 'reasons' && !flags['body']

      report, text = build(command, flags)
      out.puts(flags.key?('json') ? JSON.pretty_generate(report) : text)
      0
    rescue ArgumentError => e
      err.puts e.message
      2
    rescue StandardError => e
      out.puts(JSON.generate('version' => VERSION, 'mode' => command, 'signals' => [], 'notes' => [ "test_signals failed: #{e.message}" ]))
      0
    end

    def self.build(command, flags)
      repo = flags.fetch('repo', Dir.pwd)
      head = flags.fetch('head', 'HEAD')
      case command
      when 'signals'
        report = TestSignals.signals(repo:, base: flags['base'], head:)
        [ report, TestSignals.format_report(report) ]
      when 'risk'
        report = TestSignals.risk(repo:, base: flags['base'], head:, bug_fix: flags.key?('bug-fix'))
        [ report, TestSignals.format_risk(report) ]
      when 'reasons'
        report = TestSignals.reasons(repo:, base: flags['base'], head:, body: read_body(flags['body']))
        [ report, TestSignals.format_reasons(report) ]
      else
        report = TestSignals.audit(repo:)
        [ report, TestSignals.format_report(report) ]
      end
    end

    # An unreadable body file reads as empty, so every weakening is reported
    # unexplained rather than the run failing.
    def self.read_body(path)
      File.read(path)
    rescue SystemCallError
      ''
    end

    def self.parse(args)
      flags = {}
      queue = args.dup
      until queue.empty?
        flag = queue.shift
        if %w[--json --bug-fix].include?(flag)
          flags[flag.delete_prefix('--')] = true
        elsif VALUE_FLAGS.include?(flag) && (value = queue.shift)
          flags[flag.delete_prefix('--')] = value
        else
          return nil
        end
      end
      flags
    end

    def self.usage(err)
      err.puts USAGE
      2
    end
  end
end

exit TestSignals::CLI.run(ARGV) if __FILE__ == $PROGRAM_NAME
