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

  # An unknown ref or an unusable repo. The CLI turns it into an unavailable
  # report with exit 0; only argv misuse exits 2.
  class RefError < StandardError; end

  # A git repo and the notes a run collects. Every failure nulls one field.
  class Repo
    attr_reader :dir, :notes, :unavailable_reason

    def initialize(dir)
      @dir = File.expand_path(dir)
      @notes = []
      @unavailable_reason = nil
    end

    # Records that part of the run could not check, so the report says so
    # instead of reading as clean.
    def degrade(reason, note = reason)
      @unavailable_reason ||= reason
      note(note)
    end

    def git(*args)
      out, err, status = Open3.capture3('git', '-C', dir, *args)
      raise "git #{args.first} failed: #{err.strip}" unless status.success?

      out
    end

    def rev(ref)
      raise RefError, "repo not found: #{dir}" unless File.directory?(dir)

      out, err, status = Open3.capture3('git', '-C', dir, 'rev-parse', '--verify', "#{ref}^{commit}")
      raise RefError, "unknown ref #{ref}: #{err.strip}" unless status.success?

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
    finish(report, repo)
  end

  def audit(repo:)
    repo = Repo.new(repo)
    raise RefError, "repo not found: #{repo.dir}" unless File.directory?(repo.dir)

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
    finish(report, repo)
  end

  def new_report(mode, base: nil, head: nil)
    report = { 'version' => VERSION, 'mode' => mode }
    report.merge!('base' => base, 'head' => head) if mode == 'signals'
    report.merge!('status' => 'ok', 'status_reason' => nil)
    report.merge(
      'files' => 0, 'signals' => [], 'assertion_states' => nil, 'mocks' => nil, 'not_applicable' => [],
      'unchecked' => { 'languages' => {}, 'typescript_walker' => 'not run' }, 'notes' => []
    )
  end

  # Stamps the status: unavailable, with the first reason, when any part of the
  # run could not check (walker, base tests, a fallback), so it never reads as
  # a clean result. Folds the repo notes into the report.
  def finish(report, repo)
    walker = report.dig('unchecked', 'typescript_walker').to_s
    reason = repo.unavailable_reason || (walker.start_with?('unavailable: ') ? walker.delete_prefix('unavailable: ') : nil)
    report['status'] = reason ? 'unavailable' : 'ok'
    report['status_reason'] = reason
    report['notes'].concat(repo.notes)
    report
  end

  # The report a failed run prints: the same keys as a normal result for the
  # command, with status unavailable and the reason in notes.
  def unavailable_report(command, reason)
    report =
      case command
      when 'reasons' then blank_reasons
      when 'risk' then blank_risk
      else new_report(command == 'audit' ? 'audit' : 'signals')
      end
    report['status'] = 'unavailable'
    report['status_reason'] = reason
    report['notes'] << "test_signals failed: #{reason}"
    report
  end

  def blank_reasons
    {
      'version' => VERSION, 'mode' => 'reasons', 'status' => 'ok', 'status_reason' => nil, 'base' => nil, 'head' => nil,
      'block_found' => false, 'weakenings' => 0, 'explained' => 0, 'unexplained' => [], 'invalid_reasons' => [],
      'unused_reasons' => [], 'unchecked' => { 'languages' => {}, 'typescript_walker' => 'not run' }, 'notes' => []
    }
  end

  def blank_risk
    {
      'version' => VERSION, 'mode' => 'risk', 'status' => 'ok', 'status_reason' => nil, 'base' => nil, 'head' => nil,
      'bug_fix' => false, 'bug_fix_reasons' => [], 'risky_paths_declared' => [], 'risky_paths_hit' => [], 'notes' => []
    }
  end

  def status_suffix(report)
    report['status'] == 'unavailable' ? " [unavailable: #{report['status_reason']}]" : ''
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
    return repo.degrade("base tests unavailable: #{reason}") unless records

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

  # body_unreadable is the path of a body file that could not be read, noted so
  # an empty body is not mistaken for a PR with no block.
  def reasons(repo:, base:, head:, body:, body_unreadable: nil)
    report = signals(repo:, base:, head:)
    weakenings = report['signals'].select { |s| DIFF_ONLY_RULES.include?(s['rule']) }
    entries, found, invalid = parse_test_changes(body)
    explained, unexplained = weakenings.partition { |s| covering_entry(entries, s) }
    unused = entries.reject { |e| weakenings.any? { |s| s['path'] == e[:path] && s['test'] == e[:title] } }
    notes = report['notes'].dup
    notes << "body file unreadable: #{body_unreadable}" if body_unreadable
    notes << 'no `## Test changes` block in the PR body' unless found
    {
      'version' => VERSION, 'mode' => 'reasons', 'status' => report['status'], 'status_reason' => report['status_reason'],
      'base' => report['base'], 'head' => report['head'],
      'block_found' => found, 'weakenings' => weakenings.size, 'explained' => explained.size,
      'unexplained' => unexplained, 'invalid_reasons' => invalid,
      'unused_reasons' => unused.map { |e| e.transform_keys(&:to_s) },
      'unchecked' => report['unchecked'], 'notes' => notes
    }
  end

  MIN_REASON_CHARS = 3
  FENCE = /\A\s*(?:```|~~~)/

  # Returns the entries of the `## Test changes` block, whether it exists and
  # the invalid lines (a field line whose justification has fewer than three
  # alphanumeric characters, or that lacks the three fields). Invalid lines
  # cover nothing. A heading or line inside a fenced code block is ignored.
  def parse_test_changes(body)
    inside = false
    fenced = false
    found = false
    entries = []
    invalid = []
    body.to_s.each_line do |line|
      if FENCE.match?(line)
        fenced = !fenced
        next
      end
      next if fenced

      text = line.chomp.strip
      if text.start_with?('## ') || text == '##'
        inside = TEST_CHANGES_HEADING.match?(text)
        found ||= inside
        next
      end
      next unless inside

      entry, problem = reason_entry(line)
      entries << entry if entry
      invalid << { 'line' => text, 'problem' => problem } if problem
    end
    [ entries, found, invalid ]
  end

  # Returns [entry, nil], [nil, problem] for a field line that cannot cover
  # anything, or [nil, nil] for a line that is not a field line at all.
  def reason_entry(line)
    return [ nil, nil ] unless line.include?(FIELD_SEPARATOR)

    fields = line.sub(REASON_LINE_PREFIX, '').chomp.split(FIELD_SEPARATOR, 3).map { |f| f.strip.delete_prefix('`').delete_suffix('`').strip }
    return [ nil, 'expected `path :: test title :: reason`' ] unless fields.size == 3 && fields.none?(&:empty?)
    return [ nil, "reason needs at least #{MIN_REASON_CHARS} letters or digits" ] if fields[2].scan(/[[:alnum:]]/).size < MIN_REASON_CHARS

    [ { path: fields[0].delete_prefix('./'), title: fields[1], reason: fields[2] }, nil ]
  end

  def covering_entry(entries, signal)
    entries.find { |e| e[:path] == signal['path'] && e[:title] == signal['test'] }
  end

  # A branch name or commit subject marks a bug fix when it starts with, or has
  # a path segment starting with, fix, bugfix or hotfix (`fix:`, `fix(scope):`,
  # `fix/x`, `team/hotfix-x`, the word Fix). `fixture` and `fixup!` do not match.
  BUG_FIX_NAME = %r{(?:^|/)(?:bug|hot)?fix(?:es|ed)?\b}i
  RISKY_FLAGS = GLOB_FLAGS | File::FNM_DOTMATCH

  # Reports whether a range is a bug fix and which changed paths match the
  # globs CHANGE.md declares risky at the base ref (the declaration in force
  # before the change, so a branch cannot shrink its own list). Report-only: no
  # CHANGE.md, no field or a malformed field means an empty list and a note.
  def risk(repo:, base:, head:, bug_fix: false)
    repo = Repo.new(repo)
    base_sha = repo.rev(base)
    head_sha = repo.rev(head)
    reasons = bug_fix_reasons(repo, base_sha, head, head_sha, bug_fix)
    globs = risky_globs(repo, base_sha)
    hits = changed_paths(repo, base_sha, head_sha).select { |path| globs.any? { |glob| risky_match?(glob, path) } }
    report = blank_risk.merge('base' => base_sha, 'head' => head_sha, 'bug_fix' => !reasons.empty?,
                              'bug_fix_reasons' => reasons, 'risky_paths_declared' => globs, 'risky_paths_hit' => hits)
    finish(report, repo)
  end

  # Every path a range touches. Renames and copies are not detected, so a move
  # out of a risky directory shows as a delete there plus an add elsewhere and
  # both paths are tested.
  def changed_paths(repo, base, head)
    repo.git('diff', '--name-status', '-z', '--no-renames', base, head).split("\0").each_slice(2).map(&:last).compact.uniq
  end

  # A pattern matches a path when it matches the path itself or any ancestor
  # directory of it, so `src/auth`, `src/auth/` and `src/auth/**` all cover the
  # tree and `src/authz/x` stays out. A leading `./` is ignored, a bare `**`
  # matches every path and dotfiles match.
  def risky_match?(glob, path)
    stem = glob.sub(%r{\A(?:\./)+}, '').sub(%r{/\*\*\z}, '').sub(%r{/+\z}, '')
    return true if stem == '**'

    segments = path.split('/')
    (1..segments.size).any? { |n| File.fnmatch?(stem, segments.first(n).join('/'), RISKY_FLAGS) }
  end

  def bug_fix_reasons(repo, base, head_ref, head, forced)
    reasons = []
    reasons << 'caller passed --bug-fix' if forced
    branch = head_branch(repo, head_ref)
    reasons << "branch name #{branch}" if branch && BUG_FIX_NAME.match?(branch)
    repo.git('log', '--format=%s', "#{base}..#{head}").each_line do |line|
      subject = line.chomp
      reasons << "commit subject #{subject}" if BUG_FIX_NAME.match?(subject)
    end
    reasons
  rescue StandardError
    repo.degrade('branch and commit subjects unavailable')
    reasons
  end

  # The branch the head ref names, or nil for a detached HEAD, a tag or a sha,
  # so the literal "HEAD" is never read as a branch name.
  def head_branch(repo, head_ref)
    full = repo.git('rev-parse', '--symbolic-full-name', head_ref).strip
    name = full.sub(%r{\Arefs/(?:heads|remotes/[^/]+)/}, '')
    name.empty? || name == 'HEAD' || name.start_with?('refs/') ? nil : name
  end

  # The declared globs, or [] with a note when CHANGE.md or the field is
  # absent (so a first-time declaration never reads as a clean result) or does
  # not validate.
  def risky_globs(repo, base)
    text, _err, status = Open3.capture3('git', '-C', repo.dir, 'show', "#{base}:CHANGE.md")
    block = status.success? ? ChangeFrontmatter.parse(text).dig('change_config', 'test_quality') : nil
    problems = ChangeSchema.test_quality_errors(block)
    unless problems.empty?
      repo.degrade("risky_paths ignored: #{problems.join('; ')}")
      return []
    end

    globs = Array(block && block['risky_paths'])
    repo.note("no risky_paths declared at base #{base[0, 7]}") if globs.empty?
    globs
  rescue StandardError
    repo.degrade('risky_paths ignored: CHANGE.md frontmatter unreadable')
    []
  end

  def format_risk(report)
    lines = [ "test_signals risk#{status_suffix(report)}: bug_fix #{report['bug_fix']}, #{report['risky_paths_hit'].size} risky paths hit" ]
    report['bug_fix_reasons'].each { |r| lines << "  bug fix: #{r}" }
    report['risky_paths_hit'].each { |path| lines << "  risky: #{path}" }
    report['notes'].each { |n| lines << "note: #{n}" }
    lines.join("\n")
  end

  def format_reasons(report)
    lines = [ "test_signals reasons#{status_suffix(report)}: #{report['weakenings']} weakenings, #{report['explained']} explained, #{report['unexplained'].size} unexplained" ]
    report['unexplained'].each do |s|
      lines << "  #{s['path']}:#{s['line']} #{s['rule']} #{s['test']} - #{s['detail']}"
    end
    report['invalid_reasons'].each { |r| lines << "  invalid reason line: #{r['line']} (#{r['problem']})" }
    report['unused_reasons'].each { |r| lines << "  unused reason: #{r['path']} :: #{r['title']} matches no weakening" }
    lines << "typescript walker: #{report['unchecked']['typescript_walker']}"
    report['notes'].each { |n| lines << "note: #{n}" }
    lines.join("\n")
  end

  def format_report(report)
    lines = [ "test_signals #{report['mode']}#{status_suffix(report)}: #{report['files']} TypeScript or JavaScript test files, #{report['signals'].size} signals" ]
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
    rescue StandardError => e
      # An unknown ref, a missing repo or any other failure is an unavailable
      # report in the normal shape with exit 0; only argv misuse exits 2.
      report = TestSignals.unavailable_report(command, e.message)
      out.puts(flags&.key?('json') ? JSON.pretty_generate(report) : unavailable_text(command, report))
      0
    end

    def self.unavailable_text(command, report)
      case command
      when 'reasons' then TestSignals.format_reasons(report)
      when 'risk' then TestSignals.format_risk(report)
      else TestSignals.format_report(report)
      end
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
        body, unreadable = read_body(flags['body'])
        report = TestSignals.reasons(repo:, base: flags['base'], head:, body:, body_unreadable: unreadable)
        [ report, TestSignals.format_reasons(report) ]
      else
        report = TestSignals.audit(repo:)
        [ report, TestSignals.format_report(report) ]
      end
    end

    # An unreadable body file reads as empty, so every weakening is reported
    # unexplained rather than the run failing. Returns [text, unreadable_path].
    def self.read_body(path)
      [ File.read(path), nil ]
    rescue SystemCallError
      [ '', path ]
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
