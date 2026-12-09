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

  def run_tests(body, timeout: "1", libs: [ LIB ])
    env = { "PATH" => "#{@dir}:#{ENV.fetch('PATH')}", "FAKE_LOG" => @log, "CF_RUN_REPORT" => @report,
            "CF_TEST_TIMEOUT" => timeout, "CF_TEST_RUN_ID" => "wd-run" }
    code = "require 'minitest/autorun'; class Stuck < Minitest::Test; #{body}; end"
    Open3.capture2e(env, RbConfig.ruby, *libs.flat_map { |lib| [ "-r", lib ] }, "-e", code)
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

  # run_report removes CF_RUN_REPORT from ENV at startup; the watchdog must
  # still find the destination.
  def test_a_timeout_still_writes_the_record_after_run_report_consumes_the_variable
    run_report = File.expand_path("run_report.rb", __dir__)
    _out, status = run_tests("def test_sleeps = sleep(5)", libs: [ LIB, run_report ])
    assert_equal 1, status.exitstatus
    line = JSON.parse(File.readlines(@report).last)
    assert_equal({ "test" => "Stuck#test_sleeps", "outcome" => "INCOMPLETE" }, line.slice("test", "outcome"))
  end

  def test_a_bounded_call_extends_the_running_test_limit
    out, status = run_tests("def test_long_call = (HangWatchdog.extend_current(4); sleep(1.5))")
    assert_equal 0, status.exitstatus, out
    refute_path_exists @report
  end

  # A bounded container call whose deadline is past the per-test limit must
  # end on its own deadline with INFRA_FAILURE; the watchdog must not exit!
  # the process first.
  def test_a_bounded_call_reaches_its_own_deadline_before_the_watchdog
    File.write(File.join(@dir, "docker"), "#!/bin/sh\necho \"$*\" >> \"$FAKE_LOG\"\n[ \"$1\" = run ] && exec sleep 30\nexit 0\n")
    lib = File.expand_path("../scripts/change_docker", __dir__)
    out, status = run_tests(<<~RUBY.tr("\n", ";"))
      def test_hung_call
      require #{lib.inspect}
      r = ChangeDocker.bounded(%w[docker run --name cf-test-wd img], name: "cf-test-wd", timeout: 2, start_timeout: 10, cleanup_timeout: 1, grace: 0.2)
      puts "OUTCOME=" + r.outcome
      end
    RUBY
    assert_equal 0, status.exitstatus, out
    assert_includes out, "OUTCOME=INFRA_FAILURE"
    refute_includes out, "INCOMPLETE"
  end

  # A detached start whose container never leaves Created must end on its
  # own start bound with InfraFailure, past the 1 s per-test limit.
  def test_a_detached_start_reaches_its_own_failure_before_the_watchdog
    File.write(File.join(@dir, "docker"),
               "#!/bin/sh\necho \"$*\" >> \"$FAKE_LOG\"\n[ \"$1\" = inspect ] && echo created\nexit 0\n")
    lib = File.expand_path("../scripts/change_docker", __dir__)
    out, status = run_tests(<<~RUBY.tr("\n", ";"))
      def test_stuck_start
      require #{lib.inspect}
      ChangeDocker.start_detached(%w[docker run -d --name cf-qa-wd img], name: "cf-qa-wd", timeout: 1, start_timeout: 2, cleanup_timeout: 1, grace: 0.2)
      rescue ChangeDocker::InfraFailure => e
      puts "RAISED=" + e.message.lines.first
      end
    RUBY
    assert_equal 0, status.exitstatus, out
    assert_includes out, "RAISED=INFRA_FAILURE: container cf-qa-wd stayed created past 2s"
    refute_includes out, "INCOMPLETE"
  end

  def test_tests_inside_the_limit_pass_untouched
    out, status = run_tests("def test_quick = assert(true); def test_also_quick = sleep(0.2)", timeout: "2")
    assert_equal 0, status.exitstatus, out
    assert_includes out, "2 runs"
    refute_path_exists @report
  end
end
