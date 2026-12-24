# frozen_string_literal: true

module Triage
  # Runs one external command with a hard timeout and kills it on expiry, with
  # everything it started. The one place short calls to git, gh, ssh and claude
  # go through, so every caller can inject a stub with the same call shape:
  # `runner.call(argv, timeout)` returning a Result.
  module Command
    Result = Struct.new(:out, :err, :ok, :timed_out, keyword_init: true)

    module_function

    # The timeout also covers reading: a child that outlives the command keeps
    # its output open, and would otherwise be waited for.
    def run(argv, timeout)
      pipes = Array.new(2) { IO.pipe }
      pid = Process.spawn(*argv, in: File::NULL, out: pipes[0].last, err: pipes[1].last, pgroup: true)
      pipes.each { |_, writer| writer.close }
      ended = Process.detach(pid)
      readers = pipes.map { |reader, _| Thread.new { reader.read }.tap { |thread| thread.report_on_exception = false } }
      deadline = clock + timeout
      if [ ended, *readers ].all? { |thread| thread.join([ deadline - clock, 0 ].max) }
        done = true
        out, err = readers.map(&:value)
        return Result.new(out: out, err: err, ok: ended.value.success?, timed_out: false)
      end

      Result.new(out: '', err: "timed out after #{timeout}s", ok: false, timed_out: true)
    rescue SystemCallError => e
      Result.new(out: '', err: e.message, ok: false, timed_out: false)
    ensure
      # Also when the caller is interrupted: Ctrl-C does not reach the group.
      kill(-pid) if pid && !done
      readers&.each(&:kill)&.each(&:join)
      pipes&.flatten&.each(&:close)
    end

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def kill(pid)
      Process.kill('KILL', pid)
    rescue SystemCallError
      nil
    end
  end
end
