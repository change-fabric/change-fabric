# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "stringio"
require_relative "hang_watchdog"

class HangWatchdogTest < Minitest::Test
  LIB = File.expand_path("hang_watchdog.rb", __dir__)

  def run_ruby(env, code)
    Open3.capture2e(env, RbConfig.ruby, "-r", LIB, "-e", code)
  end

  def test_a_run_past_the_limit_dumps_backtraces_and_exits_one
    out, status = run_ruby({ "CF_TEST_HANG_SECONDS" => "1" }, "def stuck_here = sleep(30); stuck_here")
    assert_equal 1, status.exitstatus
    assert_includes out, "test run exceeded 1s"
    assert_includes out, "stuck_here"
  end

  def test_the_report_survives_a_test_that_is_capturing_stderr
    out, status = run_ruby({ "CF_TEST_HANG_SECONDS" => "1" }, "require 'stringio'; $stderr = StringIO.new; def stuck_capturing = sleep(30); stuck_capturing")
    assert_equal 1, status.exitstatus
    assert_includes out, "stuck_capturing"
  end

  def thread_names = "puts Thread.list.map(&:name).compact.sort.join(',')"

  # The process backstop is armed only when CF_TEST_HANG_SECONDS is set to a
  # positive number; the per-test timer is armed in every run.
  def test_an_unset_zero_negative_or_non_numeric_limit_arms_only_the_per_test_timer
    [ nil, "", "0", "-5", "abc" ].each do |value|
      out, status = run_ruby({ "CF_TEST_HANG_SECONDS" => value }, thread_names)
      assert_equal 0, status.exitstatus, "limit #{value.inspect}"
      assert_equal "hang-watchdog-per-test", out.strip, "limit #{value.inspect}"
    end
  end

  def test_a_set_limit_arms_the_process_timer_with_that_value
    out, status = run_ruby({ "CF_TEST_HANG_SECONDS" => "7" }, "#{thread_names}; sleep 30")
    assert_equal 1, status.exitstatus
    assert_includes out, "hang-watchdog-per-test,hang-watchdog-process"
    assert_includes out, "test run exceeded 7s"
  end

  def parked_helper(queue)
    queue.pop
  end

  def test_dump_includes_a_thread_other_than_the_caller
    queue = Queue.new
    helper = Thread.new { parked_helper(queue) }
    Thread.pass until helper.status == "sleep"
    io = StringIO.new
    HangWatchdog.dump(io)
    assert_includes io.string, "parked_helper"
    assert_includes io.string, __method__.to_s
  ensure
    queue << :done
    helper.join
  end
end
