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
      refute live?(grandchild), "sleep #{grandchild} survived the bound"
    end
  end

  # A killed orphan stays a zombie where PID 1 does not reap it (some CI
  # containers), so signal 0 still succeeds. A zombie runs nothing: count it dead.
  def test_a_zombie_counts_as_killed
    pid = Process.spawn("sleep", "30")
    Process.kill("KILL", pid)
    sleep 0.05 until process_state(pid)&.start_with?("Z")
    refute live?(pid)
  ensure
    Process.wait(pid) if pid
  end

  private

  def live?(pid)
    state = process_state(pid)
    !state.nil? && !state.start_with?("Z")
  end

  def process_state(pid)
    out = `ps -o stat= -p #{Integer(pid)}`.strip
    out.empty? ? nil : out
  end
end
