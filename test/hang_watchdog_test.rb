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

  # Both timers are armed in every run: an unset or unusable limit falls back
  # to the default instead of turning the backstop off.
  def test_an_unset_zero_negative_or_non_numeric_limit_still_arms_the_defaults
    [ nil, "", "0", "-5", "abc" ].each do |value|
      out, status = run_ruby({ "CF_TEST_HANG_SECONDS" => value },
                             "puts Thread.list.map(&:name).compact.sort.join(','); puts HangWatchdog.limit('CF_TEST_HANG_SECONDS', 1200)")
      assert_equal 0, status.exitstatus, "limit #{value.inspect}"
      assert_equal %w[hang-watchdog-per-test,hang-watchdog-process 1200], out.split, "limit #{value.inspect}"
    end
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
