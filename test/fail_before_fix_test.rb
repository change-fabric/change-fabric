# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"
require_relative "git_fixture"
require_relative "../scripts/fail_before_fix"

# The check runs a stub test runner in real git worktrees of a temp repo. The
# stub reads directives from the test file (`class:` for the base failure, and
# `head: fail` to keep failing after the fix) and prints a vitest-shaped JSON
# report, so every result and every failure class is exercised without a real
# test runner.
class FailBeforeFixTest < Minitest::Test
  STUB = <<~'RUBY'
    require "json"
    MESSAGES = {
      "assertion" => "Error: expect(received).toBe(expected) // Object.is equality\n\nExpected: 2\nReceived: 1\n    at x.test.js:3",
      "import" => "Error: Cannot find module './missing' imported from x.test.js",
      "syntax" => "SyntaxError: Unexpected token '}'",
      "setup" => "Error: beforeEach hook failed",
      "timeout" => "Error: Test timeout of 5000ms exceeded.",
      "other" => "TypeError: x is not a function"
    }.freeze
    state = File.read("src/state.txt").strip
    results = ARGV.map do |file|
      directives = File.read(file).lines.to_h { |l| l.strip.split(": ", 2) }
      klass = directives.fetch("class", "assertion")
      failing = state == "bug" ? klass != "none" : directives["head"] == "fail"
      message = failing ? MESSAGES.fetch(state == "fixed" ? "assertion" : klass) : ""
      { "name" => file, "status" => failing ? "failed" : "passed", "message" => "",
        "assertionResults" => [ { "fullName" => "cart totals", "title" => "totals", "status" => failing ? "failed" : "passed",
                                  "location" => { "line" => 3, "column" => 1 },
                                  "failureMessages" => failing ? [ message ] : [] } ] }
    end
    puts JSON.generate("testResults" => results)
    exit(results.any? { |r| r["status"] == "failed" } ? 1 : 0)
  RUBY

  def setup
    @dirs = []
  end

  def teardown
    @dirs.each { |dir| FileUtils.remove_entry(dir) }
  end

  def repo_with(test_body)
    dir = Dir.mktmpdir
    @dirs << dir
    GitFixture.git_init(dir, "-b", "main")
    GitFixture.git(dir, "config", "user.email", "fixture@example.com")
    GitFixture.git(dir, "config", "user.name", "Fixture")
    FileUtils.mkdir_p(File.join(dir, "src"))
    File.write(File.join(dir, "stub.rb"), STUB)
    File.write(File.join(dir, "src/state.txt"), "bug\n")
    commit(dir, "base")
    base = GitFixture.git(dir, "rev-parse", "HEAD").strip
    File.write(File.join(dir, "src/state.txt"), "fixed\n")
    FileUtils.mkdir_p(File.join(dir, "tests"))
    File.write(File.join(dir, "tests/cart.test.js"), test_body)
    commit(dir, "fix")
    [ dir, base, GitFixture.git(dir, "rev-parse", "HEAD").strip ]
  end

  def commit(dir, message)
    GitFixture.git(dir, "add", "-A")
    GitFixture.git(dir, "commit", "-q", "-m", message)
  end

  def run_check(test_body, tests: "tests/cart.test.js", command: "ruby stub.rb {files}")
    dir, base, head = repo_with(test_body)
    out = StringIO.new
    argv = [ "check", "--base", base, "--head", head, "--tests", tests, "--run", command, "--repo", dir, "--json" ]
    assert_equal 0, FailBeforeFix::CLI.run(argv, out: out)
    [ JSON.parse(out.string), dir, out.string ]
  end

  def assert_clean(dir)
    list = GitFixture.git(dir, "worktree", "list", "--porcelain")
    assert_equal 1, list.lines.count { |l| l.start_with?("worktree ") }, list
  end

  def test_assertion_fail_to_pass_with_observed_values
    result, dir, = run_check("class: assertion\n")
    assert_equal "assertion_fail_to_pass", result["result"]
    observed = result["observed"].first
    assert_equal "cart totals", observed["title"]
    assert_equal 3, observed["line"]
    assert_equal "2", observed["expected"]
    assert_equal "1", observed["received"]
    assert_clean(dir)
  end

  def test_each_other_failure_class_is_wrong_reason
    %w[import syntax setup timeout other].each do |klass|
      result, dir, = run_check("class: #{klass}\n")
      assert_equal "wrong_reason", result["result"], klass
      assert_equal({ klass => 1 }, result["failure_classes"])
      assert_empty result["observed"]
      assert_clean(dir)
    end
  end

  def test_passing_at_base_is_not_reproducing
    result, dir, = run_check("class: none\n")
    assert_equal "not_reproducing", result["result"]
    assert_clean(dir)
  end

  def test_failing_at_head_is_broken
    result, dir, = run_check("class: assertion\nhead: fail\n")
    assert_equal "broken", result["result"]
    assert_clean(dir)
  end

  def test_missing_test_at_head_is_unavailable_and_cleans_up
    result, dir, = run_check("class: assertion\n", tests: "tests/nope.test.js")
    assert_equal "unavailable", result["result"]
    assert_match(/not found at head/, result["reason"])
    assert_clean(dir)
  end

  def test_bad_ref_is_unavailable_and_exits_zero
    dir, _base, head = repo_with("class: assertion\n")
    out = StringIO.new
    code = FailBeforeFix::CLI.run([ "check", "--base", "nope", "--head", head, "--tests", "tests/cart.test.js",
                                    "--run", "true", "--repo", dir, "--json" ], out: out)
    assert_equal 0, code
    assert_equal "unavailable", JSON.parse(out.string)["result"]
    assert_clean(dir)
  end

  def test_run_timeout_is_classified_timeout
    dir, base, head = repo_with("class: assertion\n")
    summary = FailBeforeFix.check(base: base, head: head, tests: [ "tests/cart.test.js" ], command: "sleep 30",
                                  repo: dir, seconds: 1)
    assert_equal "broken", summary[:result]
    assert_equal({ "timeout" => 1 }, summary[:failure_classes])
    assert_clean(dir)
  end

  def test_declared_reports_undeclared_and_unobserved_tests
    result, = run_check("class: assertion\n")
    body = File.join(@dirs.first, "body.md")
    result_file = File.join(@dirs.first, "result.json")
    File.write(result_file, JSON.generate(result))
    File.write(body, "intro\n\n## Bug reproduction\n\n- tests/other.test.js :: other :: a value :: issue 1, the report\n\n## Next\n")
    out = StringIO.new
    FailBeforeFix::CLI.run([ "declared", "--body", body, "--result", result_file, "--json" ], out: out)
    report = JSON.parse(out.string)
    assert_equal [ "cart totals" ], report["undeclared"].map { |o| o["title"] }
    assert_equal [ "other" ], report["declared_not_observed"].map { |d| d["title"] }
  end

  def test_declared_matches_a_declared_test
    result, = run_check("class: assertion\n")
    body = File.join(@dirs.first, "body.md")
    result_file = File.join(@dirs.first, "result.json")
    File.write(result_file, JSON.generate(result))
    File.write(body, "## Bug reproduction\n- tests/cart.test.js :: cart totals :: expects 2, gets 1 :: issue 4, totals are off\n")
    out = StringIO.new
    FailBeforeFix::CLI.run([ "declared", "--body", body, "--result", result_file, "--json" ], out: out)
    report = JSON.parse(out.string)
    assert_empty report["undeclared"]
    assert_empty report["declared_not_observed"]
    assert_empty report["incomplete_lines"]
  end

  def test_playwright_and_file_level_shapes_classify_by_message
    playwright = { "errors" => [ { "message" => "Error: Cannot find module './x'" } ],
                   "suites" => [ { "title" => "a.spec.ts", "file" => "a.spec.ts", "specs" => [
                     { "title" => "saves", "file" => "a.spec.ts", "line" => 9,
                       "tests" => [ { "results" => [ { "status" => "failed",
                                                       "error" => { "message" => "Error: \e[2mexpect(\e[22m\e[31mlocator\e[39m)" } } ] } ] } ] } ] }
    failures = FailBeforeFix.failures_from_json(playwright)
    assert_equal %w[import assertion], failures.map(&:klass)
    jest = { "testResults" => [ { "name" => "b.test.js", "status" => "failed", "message" => "SyntaxError: Unexpected token", "assertionResults" => [] } ] }
    assert_equal %w[syntax], FailBeforeFix.failures_from_json(jest).map(&:klass)
  end

  def test_output_never_claims_proof
    _result, dir, json = run_check("class: assertion\n")
    dir2, base, head = repo_with("class: assertion\n")
    out = StringIO.new
    FailBeforeFix::CLI.run([ "check", "--base", base, "--head", head, "--tests", "tests/cart.test.js",
                             "--run", "ruby stub.rb {files}", "--repo", dir2 ], out: out)
    [ json, out.string, FailBeforeFix::USAGE ].each { |text| refute_match(/proved|proof|prove/i, text) }
    assert_clean(dir)
  end
end
