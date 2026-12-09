# frozen_string_literal: true

require "json"
require "socket"
require "minitest"

# A test that blocks forever gives CI nothing to report: stdout is a pipe, so
# even the dots before it are still in a buffer when the job is cancelled.
# Two timers, both armed in every run, locally and in CI:
#
# - Per test: a test that runs past CF_TEST_TIMEOUT seconds (default 300) is
#   INCOMPLETE. Its name goes to STDERR and, when CF_RUN_REPORT is set, to
#   the run report as one JSON line; the containers labelled with this run's
#   cf.owner are removed; the process exits 1. A killed test never passes.
#   A bounded container call (ChangeDocker.bounded) raises the running
#   test's limit to its own deadline plus grace, cleanup and a margin, so the
#   call reaches its own deadline and reports INFRA_FAILURE first. Each
#   thread has its own slot, so tests run in threads are timed separately.
# - Whole process: armed only when CF_TEST_HANG_SECONDS is set (CI sets it
#   per shard). A run that outlives it prints every thread's backtrace and
#   exits 1. Unset, a long healthy local full suite is never cut off.
#
# The per-test timer is armed in every run.
#
# Both write to STDERR, the real stream: a test that is capturing $stderr when
# the limit hits would otherwise take the report down with it.
module HangWatchdog
  TEST_DEFAULT = 300
  DOCKER_TIMEOUT = 10

  @running = {}
  @lock = Mutex.new

  def self.dump(io = STDERR)
    Thread.list.each do |thread|
      io.puts "[hang-watchdog] thread #{thread.inspect}"
      (thread.backtrace || []).each { |line| io.puts "  #{line}" }
    end
  end

  def self.start(seconds)
    thread = Thread.new do
      sleep seconds
      STDERR.puts "[hang-watchdog] test run exceeded #{seconds}s; thread backtraces follow"
      dump
      $stdout.flush
      exit!(1)
    end
    thread.name = "hang-watchdog-process"
    thread
  end

  # A positive integer from ENV, else the default.
  def self.limit(key, default)
    value = ENV.fetch(key, "").to_i
    value.positive? ? value : default
  end

  def self.run_id
    ENV["CF_TEST_RUN_ID"] ||= "#{Socket.gethostname[/\A[^.]+/]}-#{Process.pid}".gsub(/[^A-Za-z0-9_.-]/, "-")
  end

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def self.begin_test(name, seconds = @per_test)
    @lock.synchronize { @running[Thread.current] = { name: name, started: now, deadline: now + seconds.to_f } }
  end

  def self.end_test
    @lock.synchronize { @running.delete(Thread.current) }
  end

  # Moves the calling thread's test deadline to at least `seconds` from now.
  # Outside a test it does nothing.
  def self.extend_current(seconds)
    @lock.synchronize do
      slot = @running[Thread.current]
      slot[:deadline] = [ slot[:deadline], now + seconds ].max if slot
    end
  end

  def self.start_per_test(seconds)
    @per_test = seconds
    thread = Thread.new do
      loop do
        sleep [ seconds / 10.0, 0.5 ].min
        late = @lock.synchronize { @running.values.find { |slot| now > slot[:deadline] } }
        expire(late[:name], (now - late[:started]).round) if late
      end
    end
    thread.name = "hang-watchdog-per-test"
    thread
  end

  def self.expire(name, seconds)
    reason = "test exceeded its limit after #{seconds}s"
    STDERR.puts "[hang-watchdog] INCOMPLETE: #{name}: #{reason}"
    record(name, reason)
    remove_containers
    dump
    $stdout.flush
    exit!(1)
  end

  def self.record(name, reason)
    # run_report consumes the variable from ENV (so nested runs do not
    # inherit it) and keeps the destination in RunReport.path.
    path = (defined?(RunReport) && RunReport.path) || ENV.fetch("CF_RUN_REPORT", "")
    return if path.empty?

    File.open(path, "a") { |f| f.puts JSON.generate("test" => name, "outcome" => "INCOMPLETE", "reason" => reason) }
  rescue SystemCallError => e
    STDERR.puts "[hang-watchdog] could not write #{path}: #{e.message}"
  end

  # Removes every container labelled with this run's id, each docker call
  # bounded, so a hung daemon cannot hold the exit.
  def self.remove_containers
    ids = docker("ps", "-aq", "--filter", "label=cf.owner=#{run_id}").split
    docker("rm", "-f", *ids) unless ids.empty?
    STDERR.puts "[hang-watchdog] removed #{ids.size} container(s) labelled cf.owner=#{run_id}"
  end

  def self.docker(*args)
    reader, writer = IO.pipe
    pid = Process.spawn("docker", *args, out: writer, err: File::NULL, pgroup: true)
    writer.close
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DOCKER_TIMEOUT
    until Process.wait2(pid, Process::WNOHANG)
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        Process.kill("KILL", -pid)
        Process.wait2(pid)
        break
      end
      sleep 0.05
    end
    reader.read.to_s
  rescue SystemCallError
    ""
  ensure
    reader&.close
  end

  # Wraps each test's run in the per-test timer.
  module PerTest
    def run
      HangWatchdog.begin_test("#{self.class.name}##{name}")
      super
    ensure
      HangWatchdog.end_test
    end
  end
end

HangWatchdog.run_id
Minitest::Test.prepend(HangWatchdog::PerTest)
HangWatchdog.start_per_test(HangWatchdog.limit("CF_TEST_TIMEOUT", HangWatchdog::TEST_DEFAULT))
process_limit = ENV.fetch("CF_TEST_HANG_SECONDS", "").to_i
HangWatchdog.start(process_limit) if process_limit.positive?
