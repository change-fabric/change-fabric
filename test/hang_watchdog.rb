# frozen_string_literal: true

# A test that blocks forever gives CI nothing to report: stdout is a pipe, so
# even the dots before it are still in a buffer when the job is cancelled.
# With CF_TEST_HANG_SECONDS set (CI sets it), a run that outlives the limit
# prints every thread's backtrace, which names the blocked test, and exits 1.
# It writes to STDERR, the real stream: a test that is capturing $stderr when
# the limit hits would otherwise take the report down with it.
module HangWatchdog
  def self.dump(io = STDERR)
    Thread.list.each do |thread|
      io.puts "[hang-watchdog] thread #{thread.inspect}"
      (thread.backtrace || []).each { |line| io.puts "  #{line}" }
    end
  end

  def self.start(seconds)
    Thread.new do
      sleep seconds
      STDERR.puts "[hang-watchdog] test run exceeded #{seconds}s; thread backtraces follow"
      dump
      $stdout.flush
      exit!(1)
    end
  end
end

limit = ENV.fetch("CF_TEST_HANG_SECONDS", "").to_i
HangWatchdog.start(limit) if limit.positive?
