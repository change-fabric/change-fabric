#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'date'
require 'time'
require 'digest'
require 'fileutils'
require 'tmpdir'
require 'open3'
require_relative 'path_canon'
require_relative 'change_lane'
require_relative 'change_docker'
require_relative 'change_findings'
require_relative 'change_case_result'
require_relative 'change_testcases_evidence'
require_relative 'change_flake_triage'

# The testcases lane in `mode: playwright`: the project's own Playwright suite
# is the deterministic regression check, and cf contributes the pinned browser,
# the trust rule, the verdict and the history.
#
# The runner is host Node, the browser is the pinned browserless container.
# The lane exports CF_BROWSER_WS (a CDP endpoint, reached with
# `chromium.connectOverCDP` through the fixture override in
# skills/testcases/reference/playwright-mode.md) and CF_BASE_URL, then runs
# `npx playwright test --reporter=json` with the project's own config and the
# project's own installed Playwright. Nothing is downloaded: `--no-install`.
#
# Two passes. The first is `--list` with cf's own probe reporter, before any
# browser exists: it learns each project's browser (the JSON reporter drops it)
# and every selected test's file, and it refuses a non-Chromium project or a
# spec outside `trust_paths`. The second is the real run, whose JSON report is
# normalized into one lane verdict by #normalize, independent of the per-test
# findings, so an infrastructure failure fails the lane even when no test did.
class ChangeLaneTestcasesPlaywright < ChangeLane
  LANE = 'testcases'
  DEFAULT_CONFIG = 'playwright.config.ts'
  PROBE_REPORTER = File.expand_path('playwright_probe_reporter.cjs', __dir__)
  PLAYWRIGHT_PACKAGE = File.join('node_modules', '@playwright', 'test', 'package.json')
  QUARANTINE_ANNOTATION = 'quarantine'
  QUARANTINE_UNTIL = /\buntil=(\d{4}-\d{2}-\d{2})\b/
  CHROMIUM = 'chromium'
  LIST_DEADLINE_S = 300
  RUN_DEADLINE_S = 1_800
  ERROR_CLIP = 400
  ANSI = /\e\[[0-9;]*[A-Za-z]/
  ID_SEPARATOR = ' :: '
  SUITE = 'playwright'

  ProcessResult = Struct.new(:stdout, :stderr, :exit_code, :timed_out, keyword_init: true)

  # One test after normalization: `status` is the ChangeCaseResult status
  # (pass, fail, skipped), `kind` says why, and `quarantine` is nil, :live or
  # :expired.
  TestRow = Struct.new(:project, :file, :line, :titles, :test, :kind, :status, :quarantine, :until_on, :reason,
                       :error, :duration_ms, :attempts, keyword_init: true) do
    def id = [ project, file, titles.join(' > ') ].join(ID_SEPARATOR)
    def key = "#{SUITE}/#{id}"
    def executed? = status != 'skipped'
  end

  # The pure half of the lane: the normalization table, from a parsed report
  # and the process result to rows and lane-level problems. No I/O.
  Verdict = Struct.new(:rows, :problems, keyword_init: true)

  # `runner` is the seam a unit test drives: it takes (argv, env:, chdir:,
  # timeout_s:) and returns a ProcessResult. `browser` takes a block and yields
  # the CDP endpoint, so a test needs no container. `today` pins quarantine
  # expiry, a date comparison a test must not wait for.
  def initialize(config, context, runner: nil, browser: nil, today: nil)
    super(config, context)
    @runner = runner || method(:execute)
    @browser = browser
    @today = today
  end

  # Records of the last run, in test order, for the evidence file and the
  # history ledger.
  def case_records = Array(@rows).map { |row| record_for(row) }

  def run
    refusal = static_refusal
    return [ refusal ] if refusal

    selection = probe
    return selection if selection.is_a?(Array)

    result = with_browser { |ws| run_playwright(ws) }
    @rows = result.rows
    write_records
    findings_for(result)
  rescue StandardError => e
    [ finding('testcases run', 'fail', "run error: #{e.message}") ]
  ensure
    FileUtils.rm_rf(@scratch) if @scratch
    @scratch = @artifact_dir = nil
  end

  # The lane's own section of the Markdown report: every test, its result and
  # why, and the tests that were skipped and so counted for nothing.
  def acceptance_section
    return nil if @rows.nil? || @rows.empty?

    lines = [ '### Playwright tests', '', '| Test | Project | Result | Attempts | Note |', '| --- | --- | --- | --- | --- |' ]
    @rows.each do |row|
      lines << "| #{cell(row.titles.join(' > '))} | #{cell(row.project)} | #{row.kind} | #{row.attempts} | #{cell(note_for(row))} |"
    end
    lines.join("\n")
  end

  # Playwright's own version from the project, or nil when it is not
  # installed. Doctor and the lane read it the same way.
  def self.installed_version(root)
    path = File.join(root.to_s, PLAYWRIGHT_PACKAGE)
    return nil unless File.file?(path)

    JSON.parse(File.read(path))['version']
  rescue JSON::ParserError, SystemCallError
    nil
  end

  # Whether a repo-relative path is covered by `trust_paths`: the exact file,
  # a directory (with or without a trailing slash), or a glob. A glob's `*`
  # stays in one directory and `**/` crosses them, as File.fnmatch reads it.
  def self.covered?(path, trust_paths)
    Array(trust_paths).map(&:to_s).any? do |entry|
      pattern = entry.sub(%r{\A\./}, '')
      next false if pattern.empty? || pattern.start_with?('/', '..')

      dir = pattern.chomp('/')
      flags = File::FNM_PATHNAME | File::FNM_EXTGLOB | File::FNM_DOTMATCH
      path == dir || File.fnmatch?("#{dir}/**/*", path, flags) || File.fnmatch?(pattern, path, flags)
    end
  end

  # The doctor lines for a repo in playwright mode.
  def self.doctor_lines(lane)
    root = lane.dir
    version = installed_version(root)
    cfg = playwright_config(lane)
    lines = [ "testcases: mode playwright, config #{cfg}, grep #{lane['playwright'].is_a?(Hash) ? lane['playwright']['grep'].inspect : 'none'}" ]
    lines << if version
      "testcases: Playwright #{version} (the project's own; cf pins only the browser)"
    else
      'warning: lanes.testcases.mode is playwright but @playwright/test is not installed in this repo; run npm ci'
    end
    lines << 'error: lanes.testcases.trust_paths must cover the Playwright config and the spec directory' if Array(lane['trust_paths']).empty?
    lines
  end

  def self.playwright_config(lane)
    section = lane['playwright']
    (section.is_a?(Hash) && section['config'].to_s != '' ? section['config'] : DEFAULT_CONFIG).to_s
  end

  # The normalization table. `report` is the parsed JSON reporter output (or
  # nil), `process` the ProcessResult. Returns rows plus lane-level problems,
  # each `{check:, detail:}`. Pure, so every row of the table is a unit test.
  def self.normalize(report, process, today:, root:)
    return Verdict.new(rows: [], problems: [ unparseable(process) ]) unless report.is_a?(Hash) && report['suites'].is_a?(Array)

    rows = collect(report, today: today, root: root)
    Verdict.new(rows: rows, problems: lane_problems(report, rows, process))
  end

  def self.unparseable(process)
    tail = ChangeFlakeTriage.safe(process&.stderr.to_s.strip.lines.last(3).join(' '), ERROR_CLIP)
    { check: 'unparseable reporter output', detail: "the Playwright JSON report was missing, empty or unreadable#{tail.empty? ? '' : "; stderr: #{tail}"}" }
  end

  def self.lane_problems(report, rows, process)
    problems = []
    errors = Array(report['errors'])
    errors.each do |error|
      problems << { check: 'reporter error', detail: ChangeFlakeTriage.safe(clean(error['message'] || error['value'] || error), ERROR_CLIP) }
    end
    executed = rows.select(&:executed?)
    problems << { check: 'empty selection', detail: 'zero tests were selected; a lane that ran nothing proves nothing' } if rows.empty?
    problems << { check: 'nothing executed', detail: "all #{rows.size} selected test(s) were skipped or fixme" } if !rows.empty? && executed.empty?
    problems << { check: 'no passing test', detail: "#{executed.size} test(s) ran and none passed" } if executed.any? && executed.none? { |row| row.status == 'pass' }
    problems.concat(incomplete_problems(rows, process))
    problems.concat(runner_error(report, rows, process, errors))
    problems
  end

  def self.incomplete_problems(rows, process)
    problems = []
    problems << { check: 'incomplete run', detail: "the run hit its #{RUN_DEADLINE_S}s deadline and was killed" } if process&.timed_out
    interrupted = rows.select do |row|
      %i[interrupted not_run].include?(row.kind) || (row.kind == :timed_out && row.quarantine != :live)
    end
    unless interrupted.empty?
      names = interrupted.first(3).map { |row| row.titles.join(' > ') }.join('; ')
      problems << { check: 'incomplete run', detail: "#{interrupted.size} test(s) were interrupted, timed out or never started (#{names})" }
    end
    problems
  end

  def self.runner_error(report, rows, process, errors)
    return [] if process.nil? || process.exit_code.to_i.zero? || errors.any? || process.timed_out

    stats = report['stats'].is_a?(Hash) ? report['stats'] : {}
    explained = stats['unexpected'].to_i.positive? || stats['flaky'].to_i.positive? ||
                rows.any? { |row| %i[fail timed_out unexpected_pass flaky interrupted not_run].include?(row.kind) }
    return [] if explained

    tail = ChangeFlakeTriage.safe(process.stderr.to_s.strip.lines.last(3).join(' '), ERROR_CLIP)
    [ { check: 'runner error', detail: "playwright exited #{process.exit_code} with no failing test in the report#{tail.empty? ? '' : "; stderr: #{tail}"}" } ]
  end

  def self.collect(report, today:, root:)
    base = report.dig('config', 'rootDir').to_s
    entries = []
    walk(report['suites'], [], true) do |spec, titles|
      Array(spec['tests']).each { |test| entries << [ spec, titles, test ] }
    end
    seen = Hash.new(0)
    entries.map do |spec, titles, test|
      row = row_for(spec, titles, test, base: base, today: today, root: root)
      seen[row.id] += 1
      # The same title twice in one file and project is two tests; the later
      # one keeps its own identity rather than overwriting the first.
      row.titles = row.titles[0...-1] + [ "#{row.titles.last} (##{seen[row.id]})" ] if seen[row.id] > 1
      row
    end
  end

  # Top-level suites are file suites, whose title is the file name and so is
  # not part of a test's title path; nested suites are describe blocks.
  def self.walk(suites, titles, top, &block)
    suites.each do |suite|
      nested = top ? [] : titles + [ suite['title'].to_s ]
      Array(suite['specs']).each { |spec| block.call(spec, nested + [ spec['title'].to_s ]) }
      walk(Array(suite['suites']), nested, false, &block)
    end
  end

  def self.row_for(spec, titles, test, base:, today:, root:)
    absolute = File.expand_path(spec['file'].to_s, base.empty? ? root : base)
    results = Array(test['results'])
    kind = classify(test, results)
    quarantine = quarantine_of(test)
    state = quarantine_state(quarantine, today)
    TestRow.new(project: test['projectName'].to_s, file: relative(absolute, root), line: spec['line'], titles: titles,
                test: test, kind: kind, status: status_of(kind), quarantine: state, until_on: quarantine&.fetch(:until_on, nil),
                reason: quarantine&.fetch(:reason, nil), error: failure_text(results.last), duration_ms: results.sum { |r| r['duration'].to_i },
                attempts: [ results.size, 1 ].max)
  end

  # Why a test ended the way it did, from the reporter's own status and its
  # attempts. `expected` covers both a pass and a `test.fail()` that failed.
  def self.classify(test, results)
    status = test['status']
    last = results.last
    return :interrupted if last && last['status'] == 'interrupted'
    return :skipped if test['expectedStatus'] == 'skipped' || (!results.empty? && results.all? { |r| r['status'] == 'skipped' })
    return :not_run if status == 'skipped' || results.empty?

    case status
    when 'expected' then :pass
    when 'flaky' then :flaky
    when 'unexpected' then unexpected_kind(test, last)
    else :interrupted
    end
  end

  def self.unexpected_kind(test, last)
    return :unexpected_pass if test['expectedStatus'] == 'failed'

    last && last['status'] == 'timedOut' ? :timed_out : :fail
  end

  def self.status_of(kind)
    case kind
    when :pass, :flaky then 'pass'
    when :skipped, :not_run then 'skipped'
    else 'fail'
    end
  end

  def self.quarantine_of(test)
    note = Array(test['annotations']).find { |a| a.is_a?(Hash) && a['type'].to_s == QUARANTINE_ANNOTATION }
    return nil unless note

    description = note['description'].to_s
    date = description[QUARANTINE_UNTIL, 1]
    parsed = begin
      date && Date.iso8601(date)
    rescue Date::Error
      nil
    end
    { until_on: parsed, reason: description.sub(/;?\s*until=\S+/, '').strip }
  end

  # `live` only while the date is in the future. Today, the past and a date
  # nobody could parse all read as no shield, so a typo never mutes a test.
  def self.quarantine_state(quarantine, today)
    return nil unless quarantine

    quarantine[:until_on] && quarantine[:until_on] > today ? :live : :expired
  end

  def self.failure_text(result)
    return nil unless result.is_a?(Hash)

    error = result['error'] || Array(result['errors']).first
    return nil unless error

    ChangeFlakeTriage.safe(clean(error.is_a?(Hash) ? error['message'] : error), ERROR_CLIP)
  end

  def self.clean(text) = text.to_s.gsub(ANSI, '').gsub(/\s+/, ' ').strip

  def self.relative(absolute, root)
    PathCanon.relative(absolute, root) || absolute
  end

  private

  # --- refusals before any Node runs -------------------------------------------

  def static_refusal
    cfg = config_rel
    return refusal("playwright.config #{cfg.inspect} must stay inside the repo") if cfg.start_with?('/', '..') || cfg.include?('/../')
    return refusal("playwright config #{cfg} does not exist") unless File.file?(config_path)

    trust = Array(@config['trust_paths'])
    if trust.empty? || !self.class.covered?(cfg, trust)
      return refusal("lanes.testcases.trust_paths must cover the Playwright config #{cfg} and the spec directory; " \
                     'refusing to run unapproved project code')
    end
    return refusal("trust_paths covers only #{cfg}; add the spec directory too") if trust.all? { |entry| entry.to_s.sub(%r{\A\./}, '') == cfg }
    return refusal('@playwright/test is not installed in this repo; run npm ci') unless self.class.installed_version(root)

    nil
  end

  def refusal(detail) = finding('trust_paths', 'fail', detail)

  # --- the list pass -----------------------------------------------------------

  # Runs `--list` with the probe reporter, before any container. Returns the
  # parsed probe, or findings when the selection must not run.
  def probe
    out = File.join(scratch, 'probe.json')
    result = @runner.call(playwright_argv('--list', "--reporter=#{PROBE_REPORTER}"), env: base_env.merge('CF_PROBE_OUT' => out),
                                                                                  chdir: root, timeout_s: LIST_DEADLINE_S)
    data = read_json(out)
    return [ finding('runner error', 'fail', list_failure(result)) ] unless data.is_a?(Hash) && data['tests'].is_a?(Array)

    return [ finding('empty selection', 'fail', 'zero tests were selected; a lane that ran nothing proves nothing') ] if data['tests'].empty?

    projects = chromium_problems(data)
    return projects unless projects.empty?

    uncovered = coverage_problems(data)
    return uncovered unless uncovered.empty?

    data
  end

  def list_failure(result)
    tail = ChangeFlakeTriage.safe(result.stderr.to_s.strip.lines.last(3).join(' '), ERROR_CLIP)
    "playwright --list produced no usable listing (exit #{result.exit_code})#{tail.empty? ? '' : "; stderr: #{tail}"}"
  end

  # Chromium over CDP only. A Firefox or WebKit project is named and rejected
  # rather than quietly run in the wrong browser.
  def chromium_problems(data)
    used = data['tests'].map { |t| t['project'] }.uniq
    bad = Array(data['projects']).select { |p| used.include?(p['name']) && p['browser'].to_s != CHROMIUM }
    bad.map do |project|
      finding("project #{project['name']}", 'fail',
              "project #{project['name'].inspect} uses #{project['browser']}; the testcases lane drives Chromium over CDP only. " \
              'Remove it from the selection (--grep or project dependencies) or run it outside cf. It is never swapped for Chromium.')
    end
  end

  def coverage_problems(data)
    trust = Array(@config['trust_paths'])
    files = data['tests'].map { |t| self.class.relative(t['file'].to_s, root) }.uniq
    outside = files.reject { |file| self.class.covered?(file, trust) }
    return [] if outside.empty?

    [ refusal("trust_paths does not cover #{outside.size} spec file(s), e.g. #{outside.first(3).join(', ')}; add the spec directory") ]
  end

  # --- the real run ------------------------------------------------------------

  def run_playwright(ws)
    out = File.join(artifact_dir, 'playwright.json')
    FileUtils.rm_f(out)
    process = @runner.call(playwright_argv('--reporter=json'), env: base_env.merge('CF_BROWSER_WS' => ws, 'PLAYWRIGHT_JSON_OUTPUT_NAME' => out),
                                                              chdir: root, timeout_s: RUN_DEADLINE_S)
    report = read_json(out) || parse_stdout(process.stdout)
    self.class.normalize(report, process, today: today, root: root)
  end

  def parse_stdout(text)
    JSON.parse(text.to_s)
  rescue JSON::ParserError
    nil
  end

  def read_json(path)
    return nil unless File.file?(path) && !File.zero?(path)

    JSON.parse(File.read(path))
  rescue JSON::ParserError, SystemCallError
    nil
  end

  # The container the browser runs in. A run that already has one (the
  # change_run browser session) reuses it; a standalone run starts its own.
  def with_browser(&block)
    return @browser.call(&block) if @browser

    session = @context.respond_to?(:browserless) ? @context.browserless : nil
    return yield session.ws_endpoint if session

    network = @context.respond_to?(:network) ? @context.network : nil
    ChangeDocker.with_browserless(network: network, run_id: run_id) { |live| yield live.ws_endpoint }
  end

  def playwright_argv(*extra)
    argv = [ 'npx', '--no-install', 'playwright', 'test', '--config', config_path, *extra ]
    grep = grep_tag
    argv += [ '--grep', grep ] if grep
    argv
  end

  def base_env = { 'CF_BASE_URL' => base_url, 'FORCE_COLOR' => '0', 'NO_COLOR' => '1' }

  # `--grep` on the invocation wins over the config's `playwright.grep`, the
  # way `--suite` narrowed the YAML mode: a property of this run, not the repo.
  def grep_tag
    invoked = @context.respond_to?(:grep_select) ? @context.grep_select.to_s : ''
    return invoked unless invoked.empty?

    section = @config['playwright']
    value = section.is_a?(Hash) ? section['grep'].to_s : ''
    value.empty? ? nil : value
  end

  def execute(argv, env:, chdir:, timeout_s:)
    Open3.popen3(env, *argv, chdir: chdir, pgroup: true) do |stdin, out, err, wait|
      stdin.close
      readers = [ out, err ].map { |io| Thread.new { io.read.to_s } }
      timed_out = !wait.join(timeout_s)
      if timed_out
        begin
          Process.kill('KILL', -wait.pid)
        rescue SystemCallError
          nil
        end
        wait.join
      end
      ProcessResult.new(stdout: readers[0].value, stderr: readers[1].value, exit_code: wait.value.exitstatus, timed_out: timed_out)
    end
  rescue SystemCallError => e
    ProcessResult.new(stdout: '', stderr: e.message, exit_code: 127, timed_out: false)
  end

  # --- findings and records ----------------------------------------------------

  def findings_for(result)
    findings = result.problems.map { |problem| finding(problem[:check], 'fail', problem[:detail]) }
    result.rows.each do |row|
      findings << test_finding(row)
      findings << quarantine_finding(row) if row.quarantine == :expired
    end
    findings
  end

  def test_finding(row)
    failing = row.status == 'fail'
    status = failing && row.quarantine != :live ? 'fail' : 'pass'
    Finding.new(lane: LANE, check: "#{row.titles.join(' > ')} [#{row.project}]", status: status,
                severity: status == 'fail' ? 'high' : '', target: base_url, location: location(row),
                detail: detail_for(row), attempts: row.attempts, flaky: row.kind == :flaky, step_ms: nil)
  end

  def detail_for(row)
    case row.kind
    when :pass then "passed#{quarantine_note(row)}"
    when :flaky then "passed after #{row.attempts} attempts (flaky; routed to flake triage)#{quarantine_note(row)}"
    when :skipped, :not_run then 'skipped; not counted'
    when :unexpected_pass then "marked test.fail() but passed#{quarantine_note(row)}"
    when :timed_out then "timed out: #{row.error}#{quarantine_note(row)}"
    when :interrupted then "interrupted#{quarantine_note(row)}"
    else "#{row.error || 'failed'}#{quarantine_note(row)}"
    end
  end

  def quarantine_note(row)
    return '' unless row.quarantine == :live

    " (quarantined until #{row.until_on.iso8601}: #{ChangeFlakeTriage.safe(row.reason, ERROR_CLIP)})"
  end

  def quarantine_finding(row)
    detail = row.until_on ? "quarantine expired #{row.until_on.iso8601}" : 'quarantine date is missing or not YYYY-MM-DD'
    Finding.new(lane: LANE, check: "#{row.titles.join(' > ')} [#{row.project}] quarantine", status: 'warn', severity: 'medium',
                target: base_url, location: location(row),
                detail: "#{detail}; the real result counts, so fix it or re-quarantine it with a new date")
  end

  def location(row) = row.line ? "#{row.file}:#{row.line}" : row.file

  def note_for(row)
    return quarantine_note(row).strip unless row.quarantine.nil? || row.quarantine == :expired
    return 'quarantine expired' if row.quarantine == :expired

    row.kind == :pass ? '' : (row.error || '')
  end

  def record_for(row)
    ChangeCaseResult.new(
      key: row.key, suite: SUITE, id: row.id, persona: nil, status: row.status,
      attempts: Array(row.test['results']).each_with_index.map do |attempt, index|
        { 'attempt' => index + 1, 'outcome' => attempt['status'], 'duration_ms' => attempt['duration'] }
      end,
      duration_ms: row.duration_ms, started_at: Array(row.test['results']).first&.dig('startTime'), commit: commit, run_id: run_id,
      quarantined: row.quarantine == :live && row.status == 'fail', quarantine_reason: row.quarantine == :live ? row.reason : nil,
      case_hash: case_hash(row)
    )
  end

  # The spec file's own bytes with the test's identity: editing a test starts
  # a new definition for flake triage, as editing a suite case does.
  def case_hash(row)
    path = File.join(root, row.file)
    Digest::SHA256.hexdigest("#{row.id}\0#{File.file?(path) ? File.read(path) : ''}")[0, 16]
  end

  def write_records
    dir = evidence_dir
    return unless dir

    ChangeTestcasesEvidence.new(dir).write_records(case_records)
  end

  # --- small helpers -----------------------------------------------------------

  def finding(check, status, detail)
    Finding.new(lane: LANE, check: check, status: status, severity: status == 'fail' ? 'high' : '', target: base_url, detail: detail)
  end

  def cell(text) = ChangeFlakeTriage.safe(text.to_s, 160).gsub(/[|\r\n]/, ' ')

  # Real path: Playwright reports files by their resolved location, and on macOS
  # a temp dir under /var is really /private/var.
  def root = @root_path ||= File.realpath(@config.dir)

  def config_rel = self.class.playwright_config(@config)

  def config_path = File.expand_path(config_rel, root)

  def today = @today || Date.today

  def evidence_dir = @context.respond_to?(:evidence_dir) ? @context.evidence_dir : nil

  def run_id = @context.respond_to?(:run_id) ? @context.run_id : nil

  def commit = @context.respond_to?(:commit) ? @context.commit : nil

  def artifact_dir = @artifact_dir ||= evidence_dir || scratch

  def scratch = @scratch ||= Dir.mktmpdir('cf-playwright-')
end
