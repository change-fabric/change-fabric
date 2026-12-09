# frozen_string_literal: true

require "minitest"

# Runs an argv with a wall-clock bound, in Ruby rather than GNU `timeout`
# (macOS has none). The child runs in its own process group; past the bound
# the whole group gets TERM, then KILL, and the caller's test fails with a
# message naming the command and the bound. stderr merges into the returned
# output only when asked (the Open3.capture2e shape); otherwise it passes
# through, as IO.popen left it.
module BoundedCommand
  GRACE_SECONDS = 2

  module_function

  # Returns [output, Process::Status]. Raises Minitest::Assertion on expiry.
  def capture(argv, seconds:, merge_err: false)
    reader, writer = IO.pipe
    pid = Process.spawn(*argv, pgroup: true, in: File::NULL, out: writer, err: merge_err ? writer : $stderr)
    writer.close
    output = +""
    drain = Thread.new { output << reader.read }
    status = wait(pid, seconds)
    unless status
      kill_group(pid)
      drain.join(GRACE_SECONDS)
      raise Minitest::Assertion, "#{argv.join(' ')} exceeded its #{seconds}s bound and was killed"
    end
    signal("KILL", pid) # a straggler left in the group must not hold the pipe
    drain.join
    [ output, status ]
  ensure
    reader&.close unless reader.nil? || reader.closed?
    drain&.kill if drain&.alive?
  end

  def wait(pid, seconds)
    deadline = now + seconds
    loop do
      _pid, status = Process.wait2(pid, Process::WNOHANG)
      return status if status
      return nil if now >= deadline

      sleep 0.05
    end
  end

  def kill_group(pid)
    signal("TERM", pid)
    deadline = now + GRACE_SECONDS
    until now >= deadline
      return signal("KILL", pid) if Process.wait2(pid, Process::WNOHANG)

      sleep 0.05
    end
    signal("KILL", pid)
    Process.wait2(pid)
  rescue Errno::ECHILD
    nil
  end

  def signal(name, pid)
    Process.kill(name, -pid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
