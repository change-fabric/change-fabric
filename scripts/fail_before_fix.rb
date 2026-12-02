#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'open3'
require 'shellwords'
require 'timeout'
require 'tmpdir'
require 'fileutils'

# Report-only fail-before-fix observation for a bug-fix PR. It checks whether
# the new tests failed at the base with an assertion-class failure and passed at
# the head. That is an observation, named assertion_fail_to_pass. It cannot know
# that the failing assertion is the reported bug: a test can fail at the base
# on an unrelated assertion. Matching the observed assertion to the bug is a
# reviewer's judgment, and this script never makes it.
#
# Nothing here gates anything. Every command exits 0, including on a usage
# error or an infrastructure failure, which print "unavailable" with a reason.
#
# Classification. None of the vitest (5.1.2), jest (30.5.2) or Playwright
# (1.65.2) JSON reporters carries an error class: vitest and jest give
# failureMessages as strings, Playwright gives error.message. So the class is
# read from the head of the failure message, and a file that failed to load
# (a vitest or jest file entry that failed with no assertion results, or a
# Playwright top-level error) is classified from its message the same way.
module FailBeforeFix
  VERSION = 1
  RESULTS = %w[assertion_fail_to_pass wrong_reason not_reproducing broken].freeze
  CLASSES = %w[assertion import syntax setup timeout other].freeze
  ANSI = /\e\[[0-9;]*m/
  HEAD_LINES = 4
  DEFAULT_TIMEOUT = 900

  ASSERTION_START = /\A(?:\w*Error \[ERR_ASSERTION\]|AssertionError|(?:Error: )?expect(?:\.\w+)?\(|Error: Snapshot|Snapshot .* mismatched)/
  IMPORT = /Cannot find (?:module|package)|Failed to resolve import|Failed to load url|ERR_MODULE_NOT_FOUND|does not provide an export named|is not exported by/
  SYNTAX = /SyntaxError|Unexpected token|Unexpected identifier|Transform failed|ParseError|error TS\d+|\bTS\d{4}:/
  SETUP = /\b(?:beforeAll|beforeEach|afterAll|afterEach)\b|Hook timed out|for a hook|\bfixture\b|\bsetup\b/i
  TIMEOUT = /Test timeout of \d+ms exceeded|Test timed out in \d+ms|Exceeded timeout of \d+ ?ms|timed out/i

  # What one run produced: the exit code, the parsed failures and where they came from.
  Run = Struct.new(:exit, :failures, :source, :timed_out, :output, keyword_init: true)

  # One failing test, or a failing file when `title` is nil.
  Failure = Struct.new(:file, :title, :line, :klass, :message, :expected, :received, keyword_init: true) do
    def to_h
      { file: file, title: title, line: line, class: klass, expected: expected, received: received,
        message: message.to_s.lines.first(HEAD_LINES).join.strip }
    end
  end

  module_function

  def strip_ansi(text)
    text.to_s.gsub(ANSI, '')
  end

  # The class of a failure, from the head of its message.
  def classify(message)
    head = strip_ansi(message).lines.first(HEAD_LINES).join
    first = head.lines.first.to_s.strip
    return 'assertion' if first.match?(ASSERTION_START)

    case head
    when IMPORT then 'import'
    when SYNTAX then 'syntax'
    when SETUP then 'setup'
    when TIMEOUT then 'timeout'
    else 'other'
    end
  end

  def expected_received(message)
    text = strip_ansi(message)
    expected = text[/^\s*Expected(?: \w+)?:\s*(.+)$/, 1]
    received = text[/^\s*Received(?: \w+)?:\s*(.+)$/, 1]
    [ expected&.strip, received&.strip ]
  end

  def failure(file:, title:, line:, message:)
    expected, received = expected_received(message)
    Failure.new(file: file, title: title, line: line, klass: classify(message), message: strip_ansi(message),
                expected: expected, received: received)
  end

  # Parse a JSON reporter document (vitest, jest, or Playwright) into failures.
  def failures_from_json(data)
    if data.key?('testResults')
      from_jest_shape(data)
    elsif data.key?('suites')
      from_playwright(data)
    end
  end

  def from_jest_shape(data)
    data['testResults'].flat_map do |file|
      failed = (file['assertionResults'] || []).select { |t| t['status'] == 'failed' }
      if failed.empty?
        next [] unless file['status'] == 'failed'

        [ failure(file: file['name'], title: nil, line: nil, message: file['message'].to_s) ]
      else
        failed.map do |t|
          message = Array(t['failureMessages']).join("\n")
          failure(file: file['name'], title: t['fullName'] || t['title'], line: t.dig('location', 'line'), message: message)
        end
      end
    end
  end

  def from_playwright(data)
    top = Array(data['errors']).map { |e| failure(file: nil, title: nil, line: nil, message: e['message'].to_s) }
    top + walk_suites(data['suites'], [])
  end

  def walk_suites(suites, path)
    Array(suites).flat_map do |suite|
      names = path + [ suite['title'] ].compact
      specs = Array(suite['specs']).flat_map do |spec|
        Array(spec['tests']).filter_map { |test| playwright_failure(suite, spec, test, names) }
      end
      specs + walk_suites(suite['suites'], names)
    end
  end

  def playwright_failure(suite, spec, test, names)
    result = Array(test['results']).last
    return nil unless result && %w[failed timedOut interrupted].include?(result['status'])

    message = result.dig('error', 'message') || Array(result['errors']).first&.fetch('message', nil) || result['status']
    title = (names + [ spec['title'] ]).reject { |n| n.to_s.empty? || n == suite['file'] }.join(' > ')
    failure(file: spec['file'] || suite['file'], title: title, line: spec['line'], message: message.to_s)
  end

  # The JSON document in a runner's output: the whole text, else the outermost braces.
  def extract_json(text)
    parsed = parse_hash(text)
    return parsed if parsed

    first = text.index('{')
    last = text.rindex('}')
    first && last && last > first ? parse_hash(text[first..last]) : nil
  end

  def parse_hash(text)
    value = JSON.parse(text)
    value.is_a?(Hash) ? value : nil
  rescue JSON::ParserError
    nil
  end

  # Run a shell command in `dir`, killing its process group on timeout.
  def run_command(command, dir, seconds)
    stdout = stderr = ''
    status = nil
    timed_out = false
    Open3.popen3('/bin/sh', '-c', command, chdir: dir, pgroup: true) do |stdin, out, err, wait|
      stdin.close
      readers = [ Thread.new { out.read }, Thread.new { err.read } ]
      begin
        Timeout.timeout(seconds) { status = wait.value }
      rescue Timeout::Error
        timed_out = true
        kill_group(wait.pid)
        status = wait.value
      end
      stdout, stderr = readers.map(&:value)
    end
    [ stdout, stderr, status&.exitstatus || -1, timed_out ]
  end

  def kill_group(pid)
    Process.kill('TERM', -pid)
    sleep 0.2
    Process.kill('KILL', -pid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  # Run the tests in a tree and read the outcome.
  def observe(command, files, dir, seconds)
    cmd = command.gsub('{files}', files.map { |f| Shellwords.escape(f) }.join(' '))
    stdout, stderr, code, timed_out = run_command(cmd, dir, seconds)
    text = "#{stdout}\n#{stderr}"
    data = extract_json(stdout) || extract_json(text)
    failures = data && failures_from_json(data)
    source = failures ? 'json' : 'text'
    failures ||= text_failures(text, code, timed_out)
    Run.new(exit: code, failures: failures, source: source, timed_out: timed_out, output: text.lines.last(20).join)
  end

  # No JSON reporter output: classify the whole output once, with no per-test detail.
  def text_failures(text, code, timed_out)
    return [] if code.zero? && !timed_out
    return [ Failure.new(klass: 'timeout', message: 'the command timed out') ] if timed_out

    [ failure(file: nil, title: nil, line: nil, message: strip_ansi(text).lines.reject { |l| l.strip.empty? }.join) ]
  end

  def git(repo, *args)
    Open3.capture3('git', '-C', repo, *args)
  end

  # Make a detached worktree for `ref`, link the repo's node_modules into it.
  def add_worktree(repo, ref, label, trees)
    dir = Dir.mktmpdir("cf-fbf-#{label}-")
    FileUtils.rmdir(dir)
    _out, err, status = git(repo, 'worktree', 'add', '--detach', dir, ref)
    raise "worktree for #{ref} failed: #{err.strip}" unless status.success?

    trees << dir
    modules = File.join(repo, 'node_modules')
    File.symlink(modules, File.join(dir, 'node_modules')) if File.directory?(modules) && !File.exist?(File.join(dir, 'node_modules'))
    dir
  end

  def remove_worktrees(repo, trees)
    trees.each do |dir|
      git(repo, 'worktree', 'remove', '--force', dir)
      FileUtils.rm_rf(dir)
    end
    git(repo, 'worktree', 'prune')
  end

  # Copy test files from `ref` into `dir`. Returns the paths that do not exist at that ref.
  def copy_tests(repo, ref, tests, dir)
    tests.select do |path|
      out, _err, status = git(repo, 'show', "#{ref}:#{path}")
      next true unless status.success?

      target = File.join(dir, path)
      FileUtils.mkdir_p(File.dirname(target))
      File.binwrite(target, out)
      false
    end
  end

  def unavailable(reason, base, head)
    { version: VERSION, base: base, head: head, result: 'unavailable', reason: reason, observed: [], failures: [] }
  end

  def check(base:, head:, tests:, command:, repo: '.', seconds: DEFAULT_TIMEOUT)
    return unavailable('no tests named', base, head) if tests.empty?
    return unavailable('no run command given', base, head) if command.to_s.empty?

    trees = []
    begin
      base_dir = add_worktree(repo, base, 'base', trees)
      missing = copy_tests(repo, head, tests, base_dir)
      return unavailable("test file not found at head: #{missing.join(', ')}", base, head) unless missing.empty?

      at_base = observe(command, tests, base_dir, seconds)
      head_dir = add_worktree(repo, head, 'head', trees)
      at_head = observe(command, tests, head_dir, seconds)
      summarize(base, head, at_base, at_head)
    rescue StandardError => e
      unavailable("#{e.class}: #{e.message}", base, head)
    ensure
      remove_worktrees(repo, trees)
    end
  end

  def result_for(at_base, at_head)
    return 'broken' unless at_head.exit.zero? && !at_head.timed_out
    return 'not_reproducing' if at_base.exit.zero? && !at_base.timed_out

    at_base.failures.any? && at_base.failures.all? { |f| f.klass == 'assertion' } ? 'assertion_fail_to_pass' : 'wrong_reason'
  end

  def summarize(base, head, at_base, at_head)
    result = result_for(at_base, at_head)
    summary = {
      version: VERSION, base: base, head: head, result: result, reporter: at_base.source,
      base_exit: at_base.exit, head_exit: at_head.exit,
      failure_classes: at_base.failures.map(&:klass).tally,
      failures: at_base.failures.map(&:to_h), observed: []
    }
    summary[:observed] = observed_assertions(at_base.failures) if result == 'assertion_fail_to_pass'
    summary[:head_output_tail] = at_head.output if result == 'broken'
    summary
  end

  def observed_assertions(failures)
    failures.map { |f| f.to_h.slice(:file, :title, :line, :expected, :received) }
  end

  # The lines of the `## Bug reproduction` block in a PR body.
  def declared_lines(body)
    lines = body.lines.map(&:chomp)
    start = lines.index { |l| l.match?(/\A##\s+Bug reproduction\s*\z/) }
    return [] unless start

    rest = lines.drop(start + 1)
    block = rest.take_while { |l| !l.match?(/\A##\s/) }
    block.filter_map do |line|
      parts = line.sub(/\A\s*(?:[-*]\s+)?/, '').split(' :: ').map(&:strip)
      next if parts.size < 2

      { path: parts[0], title: parts[1], complete: parts.size >= 4 && parts.all? { |p| !p.empty? } }
    end
  end

  def same_test?(declared, observed)
    observed_file = observed['file'].to_s
    path_match = observed_file == declared[:path] || observed_file.end_with?("/#{declared[:path]}")
    path_match && observed['title'].to_s.end_with?(declared[:title])
  end

  # Cross-check the observed tests against the declared reproduction lines.
  def declared(body:, result:)
    declared = declared_lines(body)
    observed = result['result'] == 'assertion_fail_to_pass' ? Array(result['observed']) : []
    undeclared = observed.reject { |o| declared.any? { |d| same_test?(d, o) } }
    unobserved = declared.reject { |d| observed.any? { |o| same_test?(d, o) } }
    {
      version: VERSION, check_result: result['result'],
      undeclared: undeclared.map { |o| o.slice('file', 'title', 'line') },
      declared_not_observed: unobserved.map { |d| d.slice(:path, :title) },
      incomplete_lines: declared.reject { |d| d[:complete] }.map { |d| d.slice(:path, :title) }
    }
  end

  def text_check(summary)
    lines = [ 'fail-before-fix check (report-only observation)' ]
    lines << "result: #{summary[:result]}"
    lines << "reason: #{summary[:reason]}" if summary[:reason]
    lines << "failure classes at base: #{summary[:failure_classes].map { |k, v| "#{k} #{v}" }.join(', ')}" if summary[:failure_classes]&.any?
    Array(summary[:observed]).each do |o|
      lines << "observed: #{o[:file]}:#{o[:line]} #{o[:title]} expected #{o[:expected] || 'not reported'}, " \
               "received #{o[:received] || 'not reported'}"
    end
    lines << 'A reviewer, not this script, decides whether the observed assertion matches the reported bug.'
    "#{lines.join("\n")}\n"
  end

  def text_declared(report)
    lines = [ 'bug reproduction declarations (report-only)' ]
    lines << "check result: #{report[:check_result]}"
    report[:undeclared].each { |o| lines << "undeclared reproducing test: #{o['file']} :: #{o['title']}" }
    report[:declared_not_observed].each { |d| lines << "declared but not observed to fail at base: #{d[:path]} :: #{d[:title]}" }
    report[:incomplete_lines].each { |d| lines << "declared line lacks the four fields: #{d[:path]} :: #{d[:title]}" }
    lines << 'every declared test and every observed test lines up' if lines.size == 2
    "#{lines.join("\n")}\n"
  end

  USAGE = 'usage: fail_before_fix.rb check --base REF --head REF --tests a,b --run "CMD {files}" ' \
          "[--repo DIR] [--timeout SECONDS] [--json]\n       fail_before_fix.rb declared --body FILE --result FILE [--json]"

  # Command line. Every path exits 0; it is a report, never a gate.
  module CLI
    module_function

    def flags(args)
      opts = {}
      until args.empty?
        flag = args.shift
        next unless flag.start_with?('--')

        opts[flag.delete_prefix('--')] = %w[json].include?(flag.delete_prefix('--')) ? true : args.shift
      end
      opts
    end

    def run(argv, out: $stdout)
      args = argv.dup
      command = args.shift
      opts = flags(args)
      case command
      when 'check' then check(opts, out)
      when 'declared' then declared(opts, out)
      else out.puts(USAGE)
      end
      0
    end

    def check(opts, out)
      summary = FailBeforeFix.check(
        base: opts['base'].to_s, head: opts['head'].to_s, tests: opts['tests'].to_s.split(',').map(&:strip).reject(&:empty?),
        command: opts['run'], repo: opts['repo'] || '.', seconds: (opts['timeout'] || DEFAULT_TIMEOUT).to_i
      )
      out.puts(opts['json'] ? JSON.pretty_generate(summary) : FailBeforeFix.text_check(summary))
    end

    def declared(opts, out)
      body = File.read(opts['body'].to_s)
      result = JSON.parse(File.read(opts['result'].to_s))
      report = FailBeforeFix.declared(body: body, result: result)
      out.puts(opts['json'] ? JSON.pretty_generate(report) : FailBeforeFix.text_declared(report))
    rescue Errno::ENOENT, JSON::ParserError, TypeError => e
      out.puts("declared: unavailable (#{e.class})")
    end
  end
end

exit FailBeforeFix::CLI.run(ARGV) if __FILE__ == $PROGRAM_NAME
