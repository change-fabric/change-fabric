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

  # A lock double shaped like SuiteLock: a module with WaitExceeded and with_lock.
  def fake_lock(give_up: false, delay: 0)
    entered = []
    Module.new do
      const_set(:WaitExceeded, Class.new(StandardError))
      define_singleton_method(:entered) { entered.size }
      define_singleton_method(:with_lock) do |**, &block|
        raise self::WaitExceeded, "waited 9s for the suite lock held by pid 1; gave up after 9s" if give_up

        entered << 1
        sleep delay
        block.call
      end
    end
  end

  # A cache double that misses until `flip!`, then hits.
  class FlipCache
    attr_reader :recorded

    def initialize = @hit = false
    def flip! = @hit = true
    def hit?(*) = @hit
    def record(*) = (@recorded = true)
  end

  def rake_repo
    root = Dir.mktmpdir("lock-repo")
    @repos = (@repos || []) << root
    File.write(File.join(root, "Gemfile"), "source 'https://rubygems.org'\n")
    File.write(File.join(root, "Rakefile"), "require 'rake/testtask'\nRake::TestTask.new\n")
    [ %w[init -q], %w[add -A], %w[-c user.email=t@e.c -c user.name=t commit -qm i] ].each { |a| system("git", "-C", root, *a) }
    root
  end

  def tests_row(root, runner:, cache: nil, lock: nil)
    ReviewStage1::Run.new(root, runner: runner, cache: cache, lock: lock, files: []).call.results.find { |r| r.id == "tests" || r.id.start_with?("tests:") }
  end

  Done = Struct.new(:exit_code, :output, :timed_out) do
    def success? = exit_code.zero?
  end

  def teardown_repos = (@repos || []).each { |r| FileUtils.rm_rf(r) }

  def test_the_rake_suite_runs_while_holding_the_lock_and_records_a_pass
    root = rake_repo
    lock = fake_lock
    cache = FlipCache.new
    ran = []
    row = tests_row(root, runner: ->(cmd, *) { ran << [ cmd, lock.entered ]; Done.new(0, "", false) }, cache: cache, lock: lock)
    assert_equal "passed", row.status
    assert_includes ran, [ ReviewStage1::TestCommands::RAKE, 1 ]
    assert cache.recorded
  ensure
    teardown_repos
  end

  # Giving up on the lock is not a failing suite: the row says the tests never ran.
  def test_a_lock_wait_that_runs_out_blocks_and_says_the_tests_did_not_run
    root = rake_repo
    ran = false
    report = ReviewStage1::Run.new(root, runner: ->(cmd, *) { ran ||= cmd.include?("rake"); Done.new(0, "", false) },
                                         cache: FlipCache.new, lock: fake_lock(give_up: true), files: []).call
    row = report.results.find { |r| r.id.start_with?("tests:") }
    assert_equal "timed_out", row.status
    assert_includes row.detail, "tests did not run"
    assert_includes row.detail, "suite lock"
    assert_includes report.to_text, "Push again once the queue clears"
    refute ran, "the suite must not start without the lock"
  ensure
    teardown_repos
  end

  # A suite ahead in the queue passed this same tree while we waited.
  def test_a_pass_cached_while_queued_skips_the_run
    root = rake_repo
    cache = FlipCache.new
    lock = fake_lock(delay: 1.1)
    flipper = Thread.new { sleep 0.2; cache.flip! }
    row = tests_row(root, runner: ->(cmd, *) { flunk("suite ran: #{cmd}") if cmd.include?("rake"); Done.new(0, "", false) }, cache: cache, lock: lock)
    flipper.join
    assert_equal "passed", row.status
  ensure
    teardown_repos
  end

  def test_a_failure_after_queueing_notes_the_wait
    root = rake_repo
    lock = fake_lock(delay: 1.1)
    row = tests_row(root, runner: ->(cmd, *) { cmd.include?("rake") ? Done.new(1, "t.rb:1: boom", false) : Done.new(0, "", false) }, cache: FlipCache.new, lock: lock)
    assert_equal "failed", row.status
    assert_match(/queued \d+s for the suite lock/, row.detail)
  ensure
    teardown_repos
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
