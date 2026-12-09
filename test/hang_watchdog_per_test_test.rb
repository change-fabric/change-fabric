# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

# The per-test timer, run in a child process so its exit! cannot end this
# run. A fake docker on PATH logs calls and lists one labelled container, so
# no real daemon is touched.
class HangWatchdogPerTestTest < Minitest::Test
  LIB = File.expand_path("hang_watchdog.rb", __dir__)

  FAKE = <<~SH
    #!/bin/sh
    echo "$*" >> "$FAKE_LOG"
    [ "$1" = ps ] && echo "abc123"
    exit 0
  SH

  def setup
    @dir = Dir.mktmpdir("cf-watchdog")
    File.write(File.join(@dir, "docker"), FAKE)
    File.chmod(0o755, File.join(@dir, "docker"))
    @log = File.join(@dir, "calls.log")
    @report = File.join(@dir, "report.jsonl")
  end

  def teardown = FileUtils.rm_rf(@dir)

  def run_tests(body, timeout: "1")
    env = { "PATH" => "#{@dir}:#{ENV.fetch('PATH')}", "FAKE_LOG" => @log, "CF_RUN_REPORT" => @report,
            "CF_TEST_TIMEOUT" => timeout, "CF_TEST_RUN_ID" => "wd-run" }
    code = "require 'minitest/autorun'; class Stuck < Minitest::Test; #{body}; end"
    Open3.capture2e(env, RbConfig.ruby, "-r", LIB, "-e", code)
  end

  def test_a_test_past_its_limit_is_incomplete_and_its_containers_are_removed
    out, status = run_tests("def test_sleeps = sleep(5)")
    assert_equal 1, status.exitstatus
    assert_includes out, "INCOMPLETE: Stuck#test_sleeps"
    line = JSON.parse(File.readlines(@report).last)
    assert_equal({ "test" => "Stuck#test_sleeps", "outcome" => "INCOMPLETE" }, line.slice("test", "outcome"))
    calls = File.readlines(@log, chomp: true)
    assert_includes calls, "ps -aq --filter label=cf.owner=wd-run"
    assert_includes calls, "rm -f abc123"
  end

  def test_a_bounded_call_extends_the_running_test_limit
    out, status = run_tests("def test_long_call = (HangWatchdog.extend_current(4); sleep(1.5))")
    assert_equal 0, status.exitstatus, out
    refute_path_exists @report
  end

  def test_tests_inside_the_limit_pass_untouched
    out, status = run_tests("def test_quick = assert(true); def test_also_quick = sleep(0.2)", timeout: "2")
    assert_equal 0, status.exitstatus, out
    assert_includes out, "2 runs"
    refute_path_exists @report
  end
end
