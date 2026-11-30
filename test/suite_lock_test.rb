# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "stringio"
require "open3"
require "rbconfig"
require "fileutils"
require_relative "../scripts/suite_lock"
require_relative "../scripts/review_stage1"

class SuiteLockTest < Minitest::Test
  SCRIPT = File.expand_path("../scripts/suite_lock.rb", __dir__)
  ENV_KEYS = [ "CF_SUITE_LOCK_DIR", "CF_SUITE_LOCK_POLL", SuiteLock::HELD_ENV ].freeze

  def setup
    @dir = Dir.mktmpdir("suite-lock")
    @saved = ENV.to_h.slice(*ENV_KEYS)
    ENV["CF_SUITE_LOCK_DIR"] = @dir
    ENV["CF_SUITE_LOCK_POLL"] = "0.05"
    ENV.delete(SuiteLock::HELD_ENV)
    @holders = []
  end

  def teardown
    @holders.each do |io|
      Process.kill("TERM", io.pid)
      io.close
    rescue SystemCallError
      nil
    end
    ENV_KEYS.each { |k| ENV.delete(k) }
    @saved.each { |k, v| ENV[k] = v }
    FileUtils.rm_rf(@dir)
  end

  # A separate process that holds the lock for `seconds`.
  def spawn_holder(seconds)
    code = "require '#{SCRIPT}'; SuiteLock.with_lock(root: '/wt/holder') { puts 'held'; $stdout.flush; sleep #{seconds} }"
    io = IO.popen([ RbConfig.ruby, "-e", code, { err: File::NULL } ])
    @holders << io
    assert_equal "held\n", io.gets
    io
  end

  def test_serializes_two_runs
    log = File.join(@dir, "order.log")
    cmd = "echo start >> #{log}; sleep 0.4; echo end >> #{log}"
    pids = Array.new(2) { Process.spawn(RbConfig.ruby, SCRIPT, "--", "sh", "-c", cmd, out: File::NULL, err: File::NULL) }
    pids.each { |pid| Process.wait(pid) }
    assert_equal %w[start end start end], File.read(log).split
  end

  def test_waiter_prints_the_holder_line
    spawn_holder(1.5)
    out = StringIO.new
    ran = false
    SuiteLock.with_lock(max_wait: 10, out: out) { ran = true }
    assert ran
    assert_match(%r{waiting for the full-suite lock, held by pid \d+ worktree /wt/holder}, out.string)
  end

  def test_max_wait_failure_is_clear
    spawn_holder(5)
    error = assert_raises(SuiteLock::WaitExceeded) { SuiteLock.with_lock(max_wait: 0.3, out: StringIO.new) { flunk } }
    assert_match(/gave up after/, error.message)
    assert_match(%r{held by pid \d+ worktree /wt/holder}, error.message)
    _, err, status = Open3.capture3(RbConfig.ruby, SCRIPT, "--max-wait", "0.3", "--", "true")
    assert_equal SuiteLock::EXIT_WAIT_EXCEEDED, status.exitstatus
    assert_match(/suite-lock/, err)
  end

  def test_exit_status_passes_through
    _, status = Open3.capture2(RbConfig.ruby, SCRIPT, "--", "sh", "-c", "exit 3")
    assert_equal 3, status.exitstatus
  end

  def test_holder_sidecar_clears_after_release
    SuiteLock.with_lock(root: "/wt/x") { assert_match(%r{worktree /wt/x}, File.read(SuiteLock.holder_path)) }
    assert_equal "", File.read(SuiteLock.holder_path)
  end

  def test_reentrant_when_already_held
    assert_equal :ok, SuiteLock.with_lock(max_wait: 0.2) { SuiteLock.with_lock(max_wait: 0.2) { :ok } }
  end

  # A cached pass is answered before any lock is taken, so it never waits even
  # while another run holds the lock.
  def test_cached_pass_never_waits_for_the_lock
    spawn_holder(5)
    cache = Object.new
    def cache.hit?(*) = true
    def cache.record(*) = flunk("a hit must not record")
    lock = Object.new
    def lock.with_lock(*) = flunk("a cached pass must not take the lock")
    root = Dir.mktmpdir("lock-repo")
    File.write(File.join(root, "Gemfile"), "source 'https://rubygems.org'\n")
    File.write(File.join(root, "Rakefile"), "require 'rake/testtask'\nRake::TestTask.new\n")
    [ %w[init -q], %w[add -A], %w[-c user.email=t@e.c -c user.name=t commit -qm i] ].each { |a| system("git", "-C", root, *a) }
    runner = ->(*) { flunk("suite must not run") }
    report = ReviewStage1::Run.new(root, runner: runner, cache: cache, lock: lock, files: []).call
    row = report.results.find { |r| r.id == "tests" }
    assert_equal "passed", row.status
  ensure
    FileUtils.rm_rf(root) if root
  end

  def waiter(tag, log)
    code = "require '#{SCRIPT}'; SuiteLock.with_lock(max_wait: 30, out: File.open(File::NULL, 'w')) { File.open('#{log}', 'a') { |f| f.puts '#{tag}' } }"
    Process.spawn(RbConfig.ruby, "-e", code, err: File::NULL)
  end

  def wait_for_tickets(count)
    deadline = Time.now + 10
    sleep 0.05 until Dir.children(SuiteLock.queue_dir).size >= count || Time.now > deadline
  end

  # Waiters get the lock in arrival order even though every one polls.
  def test_waiters_run_in_arrival_order
    spawn_holder(1.5)
    log = File.join(@dir, "order.log")
    pids = %w[a b c d].map do |tag|
      pid = waiter(tag, log)
      wait_for_tickets(%w[a b c d].index(tag) + 1)
      pid
    end
    pids.each { |pid| Process.wait(pid) }
    assert_equal %w[a b c d], File.read(log).split
  end

  def test_ticket_sequence_is_monotonic_and_cleaned_up
    a = SuiteLock.take_ticket
    b = SuiteLock.take_ticket
    assert_operator File.basename(b), :>, File.basename(a)
    FileUtils.rm_f([ a, b ])
    SuiteLock.with_lock(max_wait: 1, out: StringIO.new) { assert_empty Dir.children(SuiteLock.queue_dir) }
  end

  def test_stale_tickets_of_dead_processes_are_pruned
    FileUtils.mkdir_p(SuiteLock.queue_dir)
    pid = Process.spawn("true")
    Process.wait(pid)
    stale = File.join(SuiteLock.queue_dir, format("%012d-%d", 0, pid))
    File.write(stale, "/wt/dead\n")
    ran = false
    SuiteLock.with_lock(max_wait: 2, out: StringIO.new) { ran = true }
    assert ran
    refute File.exist?(stale)
  end

  def test_a_waiter_that_gives_up_leaves_no_ticket
    spawn_holder(5)
    assert_raises(SuiteLock::WaitExceeded) { SuiteLock.with_lock(max_wait: 0.2, out: StringIO.new) { flunk } }
    assert_empty Dir.children(SuiteLock.queue_dir)
  end

  def test_default_max_wait_outlasts_three_queued_suites
    assert_operator SuiteLock::MAX_WAIT, :>=, 4 * 1500
  end
end
