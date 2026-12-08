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

  def test_without_the_variable_nothing_is_armed
    out, status = run_ruby({ "CF_TEST_HANG_SECONDS" => nil }, "puts Thread.list.size")
    assert_equal 0, status.exitstatus
    assert_equal "1", out.strip
  end

  def test_dump_names_every_thread
    io = StringIO.new
    HangWatchdog.dump(io)
    assert_includes io.string, "[hang-watchdog] thread"
    assert_includes io.string, __method__.to_s
  end
end
