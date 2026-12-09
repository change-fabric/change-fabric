# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "support/bounded_command"

# BoundedCommand replaces GNU `timeout` in the tests that shell out: a child
# past its bound is killed with its whole process group and the test fails
# with a message naming the command and the bound.
class BoundedCommandTest < Minitest::Test
  def test_returns_output_and_status_within_the_bound
    out, status = BoundedCommand.capture([ "sh", "-c", "echo hi; echo err >&2" ], seconds: 5, merge_err: true)
    assert status.success?
    assert_equal "hi\nerr\n", out
  end

  def test_stderr_is_not_captured_by_default
    out, status = BoundedCommand.capture([ "sh", "-c", "echo hi; echo err >&2" ], seconds: 5)
    assert status.success?
    assert_equal "hi\n", out
  end

  def test_a_slow_child_fails_fast_and_leaves_no_survivor
    Dir.mktmpdir do |dir|
      pidfile = File.join(dir, "grandchild.pid")
      argv = [ "sh", "-c", "sleep 30 & echo $! > #{pidfile}; wait" ]
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = assert_raises(Minitest::Assertion) { BoundedCommand.capture(argv, seconds: 1) }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      assert_equal "#{argv.join(' ')} exceeded its 1s bound and was killed", error.message
      assert_operator elapsed, :<, 5
      grandchild = Integer(File.read(pidfile))
      assert_raises(Errno::ESRCH, "sleep #{grandchild} survived the bound") { Process.kill(0, grandchild) }
    end
  end
end
