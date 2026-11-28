#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'English'

# A machine-wide lock so full test suites queue instead of colliding. Several
# agents in separate worktrees each start a ~25 minute `rake test` (pre-commit
# hook, stage 1 review gate, direct runs); three at once cause timing flakes
# and truncated gate failures, and a `ps` check before starting races.
#
# One lock file under the cf state dir, taken with File#flock (macOS has no
# flock(1)). The kernel drops the lock when the holder dies, so a crashed run
# never wedges the queue. A sidecar file names the holder (PID and worktree)
# so a waiter can say who it is waiting on.
#
#   ruby scripts/suite_lock.rb [--max-wait SECONDS] -- COMMAND...
#
# Exit status is the command's, or 75 when the wait exceeded the maximum.
# Callers check the suite-pass cache BEFORE taking the lock, so a cached pass
# never waits. Never wrap a targeted single-file run.
#
# Budget: the wait is outside the stage 1 suite timeout (1800s), which starts
# only once the lock is held. MAX_WAIT 3000s plus that 1800s plus lint stays
# under the review gate hook's 5400s budget.
module SuiteLock
  DEFAULT_DIR = File.join(Dir.home, '.claude', 'cf', 'state')
  MAX_WAIT = 3000
  POLL = 1.0
  REPORT_EVERY = 60
  HELD_ENV = 'CF_SUITE_LOCK_HELD'
  EXIT_WAIT_EXCEEDED = 75

  class WaitExceeded < StandardError; end

  module_function

  def dir = ENV.fetch('CF_SUITE_LOCK_DIR', DEFAULT_DIR)

  def lock_path = File.join(dir, 'suite.lock')

  def holder_path = File.join(dir, 'suite.lock.holder')

  def max_wait = Float(ENV.fetch('CF_SUITE_LOCK_MAX_WAIT', MAX_WAIT))

  def poll = Float(ENV.fetch('CF_SUITE_LOCK_POLL', POLL))

  def holder_line
    info = File.read(holder_path).strip
    info.empty? ? 'another run (holder unknown)' : info
  rescue SystemCallError
    'another run (holder unknown)'
  end

  # Runs the block while holding the lock. Reentrant through HELD_ENV, so a
  # wrapped command that reaches another wrapper does not deadlock on itself.
  def with_lock(max_wait: self.max_wait, out: $stderr, root: Dir.pwd, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
    return yield if ENV[HELD_ENV] == '1'

    FileUtils.mkdir_p(dir)
    File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |lock|
      wait_for(lock, max_wait, out, clock)
      File.write(holder_path, "pid #{Process.pid} worktree #{root} since #{Time.now.utc.strftime('%FT%TZ')}\n")
      begin
        saved = ENV.fetch(HELD_ENV, nil)
        ENV[HELD_ENV] = '1'
        yield
      ensure
        saved ? ENV[HELD_ENV] = saved : ENV.delete(HELD_ENV)
        File.write(holder_path, '')
      end
    end
  end

  def wait_for(lock, max_wait, out, clock)
    started = clock.call
    reported = nil
    until lock.flock(File::LOCK_EX | File::LOCK_NB)
      waited = clock.call - started
      raise WaitExceeded, "waited #{waited.round}s for the suite lock held by #{holder_line}; gave up after #{max_wait.round}s" if waited >= max_wait

      if reported.nil? || waited - reported >= REPORT_EVERY
        out.puts("[suite-lock] waiting for the full-suite lock, held by #{holder_line} (#{waited.round}s so far)")
        reported = waited
      end
      sleep(poll)
    end
  end

  def run(argv)
    wait = max_wait
    if argv.first == '--max-wait'
      argv.shift
      wait = Float(argv.shift)
    end
    argv.shift if argv.first == '--'
    return warn('usage: suite_lock.rb [--max-wait SECONDS] -- COMMAND...') || 2 if argv.empty?

    status = with_lock(max_wait: wait) { system(*argv) }
    status.nil? ? 127 : ($CHILD_STATUS&.exitstatus || 1)
  rescue WaitExceeded => e
    warn("[suite-lock] #{e.message}")
    EXIT_WAIT_EXCEEDED
  end
end

exit(SuiteLock.run(ARGV)) if $PROGRAM_NAME == __FILE__
