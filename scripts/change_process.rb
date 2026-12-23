#!/usr/bin/env ruby
# frozen_string_literal: true

# Runs one host-side step (boot.up, boot.down, a command lane entry) through
# /bin/sh -c in its own process group, with exactly the environment it is
# given (`unsetenv_others`), stdout and stderr merged into one captured
# transcript. A timeout kills the whole group: TERM first, then KILL after a
# grace period, so a step that started children does not leave them running
# past the deadline. A grandchild that called setsid has left the group and is
# out of reach; that is documented, not handled.
#
# A step that exits normally is never killed: boot.up legitimately leaves a
# server running in the background. If such a background child still holds the
# output pipe, reading stops shortly after the step itself exits instead of
# waiting for the server to close it.
module ChangeProcess
  # `outcome` is the run's class for an outcome report: PASS, TEST_FAILURE (the
  # step ran and exited non-zero), or INFRA_FAILURE (killed at its deadline or
  # aborted by its watch). A killed step is never a pass.
  INFRA_FAILURE = 'INFRA_FAILURE'

  Result = Struct.new(:status, :exit_code, :output, :timed_out, :duration, :outcome, keyword_init: true) do
    def success? = status == :pass
    # Killed at a deadline or aborted by its watch.
    def infra_failure? = outcome == INFRA_FAILURE
    def exitstatus = exit_code
  end

  KILL_GRACE_SECONDS = 10
  READ_DRAIN_SECONDS = 2

  module_function

  # `watch`, when given, is called about every 0.1 s while the step runs; a
  # truthy return kills the group at once, as a deadline would.
  def run(cmd, env:, chdir:, timeout: nil, grace: KILL_GRACE_SECONDS, watch: nil)
    reader, writer = IO.pipe
    started = now
    pid = Process.spawn(env, '/bin/sh', '-c', cmd.to_s, unsetenv_others: true, chdir: chdir, pgroup: true,
                                                         in: File::NULL, out: writer, err: writer)
    writer.close
    SuiteLock.worker(pid) if defined?(SuiteLock)
    output = +''
    drain = Thread.new { copy(reader, output) }
    status, timed_out = wait(pid, timeout, grace, watch)
    drain.join(READ_DRAIN_SECONDS)
    drain.kill if drain.alive?
    reader.close unless reader.closed?
    build_result(status, timed_out, output, now - started)
  rescue SignalException
    # The step has its own process group, so stopping this process would leave
    # it running with nobody counting it.
    kill_group(pid, grace) if pid
    raise
  end

  def build_result(status, timed_out, output, duration)
    code = status&.exitstatus
    passed = !timed_out && status&.success?
    outcome = timed_out ? INFRA_FAILURE : 'TEST_FAILURE'
    Result.new(status: passed ? :pass : :fail, exit_code: code, output: output, timed_out: timed_out,
               duration: duration.round(1), outcome: passed ? 'PASS' : outcome)
  end

  def copy(reader, output)
    while (chunk = reader.readpartial(65_536))
      output << chunk
    end
  rescue EOFError, IOError
    nil
  end

  def wait(pid, timeout, grace, watch = nil)
    return [ Process.wait2(pid).last, false ] unless timeout || watch

    deadline = timeout ? now + timeout : Float::INFINITY
    loop do
      _done, status = Process.wait2(pid, Process::WNOHANG)
      return [ status, false ] if status
      break if now >= deadline || watch&.call

      sleep 0.1
    end
    [ kill_group(pid, grace), true ]
  end

  def kill_group(pid, grace)
    signal_group('TERM', pid)
    deadline = now + grace
    while now < deadline
      _done, status = Process.wait2(pid, Process::WNOHANG)
      if status
        signal_group('KILL', pid)
        return status
      end
      sleep 0.1
    end
    signal_group('KILL', pid)
    Process.wait2(pid).last
  rescue Errno::ECHILD
    nil
  end

  def signal_group(signal, pid)
    Process.kill(signal, -pid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
