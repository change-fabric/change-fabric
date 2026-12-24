# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "stringio"
require "open3"
require "English"
require "rbconfig"
require "fileutils"
require_relative "../scripts/suite_lock"
require_relative "../scripts/machine_queue"
require_relative "../scripts/review_stage1"
require_relative "../scripts/change_env"
require_relative "../scripts/change_process"

class SuiteLockTest < Minitest::Test
  SCRIPT = File.expand_path("../scripts/suite_lock.rb", __dir__)
  ENV_KEYS = [ "PATH", "CF_SUITE_LOCK_DIR", "CF_SUITE_LOCK_POLL", "CF_QUEUE_MEM_MB", "CF_QUEUE_CPUS", "CI", "CF_SUITE_LOCK_MAX_WAIT",
               SuiteLock::HELD_ENV, SuiteLock::SLOT_ENV ].freeze

  def setup
    @dir = Dir.mktmpdir("suite-lock")
    @saved = ENV.to_h.slice(*ENV_KEYS)
    ENV["CF_SUITE_LOCK_DIR"] = @dir
    ENV["CF_SUITE_LOCK_POLL"] = "0.05"
    [ "CI", SuiteLock::HELD_ENV, SuiteLock::SLOT_ENV ].each { |key| ENV.delete(key) }
    ENV["CF_QUEUE_MEM_MB"] = "8000"
    ENV["CF_QUEUE_CPUS"] = "6"
    @holders = []
    # The queue's display asks for the live sessions; never the real ones here.
    FileUtils.mkdir_p(File.join(@dir, "bin"))
    File.write(File.join(@dir, "bin", "claude"), "#!/bin/sh\nexit 1\n", perm: 0o755)
    ENV["PATH"] = "#{File.join(@dir, 'bin')}:#{ENV.fetch('PATH')}"
  end

  def teardown
    (@repos || []).each { |r| FileUtils.rm_rf(r) }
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

  HEALTHY = "Struct.new(:problem).new(nil)"

  # A separate process that runs a job of `kind` for `seconds`.
  def spawn_holder(seconds, kind: "suite", root: "/wt/holder")
    code = "require '#{SCRIPT}'; SuiteLock.with_slot('#{kind}', root: '#{root}', health: #{HEALTHY}) { puts 'held'; $stdout.flush; sleep #{seconds} }"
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
    assert_match(%r{waiting to start suite: running: suite for holder \(pid \d+, /wt/holder\), since \d\d:\d\d:\d\d}, out.string)
  end

  def test_max_wait_failure_is_clear
    spawn_holder(5)
    error = assert_raises(SuiteLock::WaitExceeded) { SuiteLock.with_lock(max_wait: 0.3, out: StringIO.new) { flunk } }
    assert_match(/gave up after/, error.message)
    assert_match(%r{suite for holder \(pid \d+, /wt/holder\)}, error.message)
    _, err, status = Open3.capture3(RbConfig.ruby, SCRIPT, "--max-wait", "0.3", "--", "true")
    assert_equal SuiteLock::EXIT_WAIT_EXCEEDED, status.exitstatus
    assert_match(/\[queue\]/, err)
  end

  def test_exit_status_passes_through
    _, status = Open3.capture2(RbConfig.ruby, SCRIPT, "--", "sh", "-c", "exit 3")
    assert_equal 3, status.exitstatus
  end

  def test_holder_sidecar_clears_after_release
    SuiteLock.with_lock(root: "/wt/x") { assert_match(%r{worktree /wt/x}, File.read(SuiteLock.holder_path)) }
    assert_equal "", File.read(SuiteLock.holder_path)
  end

  def test_health_waits_for_a_real_window_before_judging_swap
    now = 0.0
    slept = []
    health = SuiteLock::Health.new(reader: Memory.new({ total_mb: 1000, available_mb: 500, pressure_normal: true }), swapped: -> { 0 },
                                   clock: -> { now }, pause: ->(seconds) { slept << seconds; now += seconds })
    assert_nil health.problem
    assert_equal [ SuiteLock::Health::MIN_WINDOW ], slept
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
    def lock.with_slot(*) = flunk("a cached pass must not take the lock")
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

  # A lock double shaped like SuiteLock.
  def fake_lock(give_up: false, delay: 0)
    entered = []
    Module.new do
      const_set(:WaitExceeded, Class.new(StandardError))
      define_singleton_method(:entered) { entered.size }
      define_singleton_method(:kinds) { entered.map(&:first) }
      define_singleton_method(:waits) { entered.map(&:last) }
      define_singleton_method(:max_wait) { 100 }
      define_singleton_method(:with_slot) do |kind, max_wait:, **, &block|
        raise self::WaitExceeded, "waited 9s for the machine queue held by pid 1; gave up after 9s" if give_up

        entered << [ kind, max_wait ]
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

  def test_the_rake_suite_runs_while_holding_the_lock_and_records_a_pass
    root = rake_repo
    lock = fake_lock
    cache = FlipCache.new
    ran = []
    row = tests_row(root, runner: ->(cmd, *) { ran << [ cmd, lock.entered ]; Done.new(0, "", false) }, cache: cache, lock: lock)
    assert_equal "passed", row.status
    assert_includes ran, [ ReviewStage1::TestCommands::RAKE, 1 ]
    assert cache.recorded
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
    assert_includes row.detail, "machine queue"
    assert_includes report.to_text, "Push again once the queue clears"
    refute ran, "the suite must not start without the lock"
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
  end

  def test_a_failure_after_queueing_notes_the_wait
    root = rake_repo
    lock = fake_lock(delay: 1.1)
    row = tests_row(root, runner: ->(cmd, *) { cmd.include?("rake") ? Done.new(1, "t.rb:1: boom", false) : Done.new(0, "", false) }, cache: FlipCache.new, lock: lock)
    assert_equal "failed", row.status
    assert_match(/queued \d+s in the machine queue/, row.detail)
  end

  def npm_repo(lane: nil)
    root = Dir.mktmpdir("lock-repo")
    (@repos ||= []) << root
    File.write(File.join(root, "package.json"), JSON.generate("scripts" => { "test" => "vitest" }))
    File.write(File.join(root, "CHANGE.md"), lane) if lane
    [ %w[init -q], %w[add -A], %w[-c user.email=t@e.c -c user.name=t commit -qm i] ].each { |a| system("git", "-C", root, *a) }
    root
  end

  # Another project's suite is as heavy as this repo's own.
  def test_any_projects_test_script_runs_in_a_slot
    lock = fake_lock
    ran = []
    row = tests_row(npm_repo, runner: ->(cmd, *) { ran << [ cmd, lock.entered ]; Done.new(0, "", false) }, lock: lock)
    assert_equal "passed", row.status
    assert_includes ran, [ "npm test", 1 ]
    assert_equal %w[tests], lock.kinds
  end

  def test_the_waits_of_several_test_commands_share_one_limit
    root = npm_repo
    run = ReviewStage1::Run.new(root, runner: ->(*) { Done.new(0, "", false) }, lock: lock = fake_lock(delay: 0.3), files: [])
    2.times { |i| run.send(:run_suite, { name: "t#{i}", run: "make t#{i}", timeout: 5 }) }
    assert_equal 100, lock.waits.first
    assert_in_delta 99.7, lock.waits.last, 0.2
  end

  def test_waiting_and_running_both_stay_inside_the_hooks_time
    timeouts = []
    runner = ->(_command, _root, timeout, *) { (timeouts << timeout) && Done.new(0, "", false) }
    run = ReviewStage1::Run.new(npm_repo, runner: runner, lock: lock = fake_lock, files: [])
    lock.define_singleton_method(:max_wait) { 7200 }
    [ 0, 5000, 8000, 20_000 ].each_with_index do |elapsed, i|
      run.instance_variable_set(:@started, Process.clock_gettime(Process::CLOCK_MONOTONIC) - elapsed)
      run.send(:run_suite, { name: "t", run: "make t#{i}", timeout: 1800 })
    end
    budget = ReviewStage1::HOOK_BUDGET
    [ 7200, budget - 6800, 0, 0 ].zip(lock.waits).each { |expected, waited| assert_in_delta expected, waited, 5 }
    [ 1800, 1800, budget - 8000, 1 ].zip(timeouts).each { |expected, given| assert_in_delta expected, given, 5 }
  end

  def test_a_lane_entry_that_is_not_plainly_a_test_run_takes_no_slot
    run = ReviewStage1::Run.new(npm_repo, runner: ->(*) { Done.new(0, "", false) }, lock: lock = fake_lock, files: [])
    run.send(:run_suite, { name: "ci", run: "bin/ci", timeout: 5, env: {} })
    run.send(:run_suite, { name: "unit", run: "npm test", timeout: 5, env: {} })
    run.send(:run_suite, { name: "rake", run: "bundle exec rake test", timeout: 5, env: {} })
    assert_equal %w[tests suite], lock.kinds
  end

  # A command lane entry has its own bare environment, built before the slot.
  def test_a_queued_command_inside_a_queued_entry_does_not_wait_for_it
    ENV["CF_QUEUE_CPUS"] = "3"
    run = ReviewStage1::Run.new(npm_repo, lock: SuiteLock, files: [])
    bare = ChangeEnv.build(declared: []).to_h[:env].merge("CF_QUEUE_CPUS" => "3")
    inner = "#{RbConfig.ruby} #{SCRIPT} --max-wait 0.3 -- true # npm"
    row = capture_io { @row = run.send(:run_suite, { name: "t", run: inner, timeout: 20, env: bare }) } && @row
    assert_equal "passed", row.status, row.findings.inspect
  end

  # A process that joins the queue and appends `tag` to `log` once it runs.
  def waiter(tag, log, kind: "suite", root: "/wt/a", hold: 0)
    code = "require '#{SCRIPT}'; SuiteLock.with_slot('#{kind}', root: '#{root}', max_wait: 30, health: #{HEALTHY}, " \
           "out: File.open(File::NULL, 'w')) { File.open('#{log}', 'a') { |f| f.puts '#{tag}' }; sleep #{hold} }"
    pid = Process.spawn(RbConfig.ruby, "-e", code)
    wait_for_jobs(jobs.size + 1)
    pid
  end

  def jobs = Dir.exist?(SuiteLock.jobs_dir) ? Dir.children(SuiteLock.jobs_dir) : []

  def wait_for_jobs(count)
    deadline = Time.now + 10
    sleep 0.02 until jobs.size >= count || Time.now > deadline
  end

  def ran(log) = File.exist?(log) ? File.read(log).split : []

  # Runs a job in this process with a stated machine health.
  def slot(kind = "docker", problem: nil, root: "/wt/me", max_wait: 0.3, out: StringIO.new, weight: SuiteLock::WEIGHTS.fetch(kind), &)
    SuiteLock.with_slot(kind, root: root, max_wait: max_wait, out: out, weight: weight, health: Struct.new(:problem).new(problem), &)
  end

  def test_jobs_of_one_project_run_in_arrival_order
    spawn_holder(1)
    log = File.join(@dir, "order.log")
    %w[a b c d].map { |tag| waiter(tag, log) }.each { |pid| Process.wait(pid) }
    assert_equal %w[a b c d], ran(log)
  end

  # One project queues three jobs before another queues one; the second
  # project's job runs second, not last.
  def test_projects_take_turns
    ENV["CF_QUEUE_CPUS"] = "1"
    spawn_holder(2, kind: "docker", root: "/wt/other")
    log = File.join(@dir, "order.log")
    pids = %w[a1 a2 a3].map { |tag| waiter(tag, log, kind: "docker", root: "/wt/a", hold: 0.2) }
    pids << waiter("b1", log, kind: "docker", root: "/wt/b", hold: 0.2)
    pids.each { |pid| Process.wait(pid) }
    assert_equal %w[a1 b1 a2 a3], ran(log)
  end

  def test_jobs_that_fit_run_side_by_side_and_the_next_one_waits
    spawn_holder(5, kind: "cf:change", root: "/wt/a")
    spawn_holder(5, kind: "suite", root: "/wt/b")
    error = assert_raises(SuiteLock::WaitExceeded) { slot { flunk } }
    assert_match(/running: cf:change for a .*, suite for b /, error.message)
  end

  def test_two_suites_never_overlap_even_with_room
    ENV["CF_QUEUE_CPUS"] = "64"
    ENV["CF_QUEUE_MEM_MB"] = "64000"
    spawn_holder(5)
    assert_raises(SuiteLock::WaitExceeded) { slot("suite") { flunk } }
    assert_equal :ran, slot { :ran }
  end

  def test_a_job_larger_than_the_whole_budget_runs_alone
    ENV["CF_QUEUE_MEM_MB"] = "100"
    assert_equal :ran, slot("suite") { :ran }
  end

  # A big job that does not fit is passed by a small one, but not for ever.
  def test_a_blocked_big_job_is_passed_until_it_has_waited_long_enough
    spawn_holder(5, kind: "cf:change", root: "/wt/a")
    big = { "state" => "waiting", "kind" => "cf:change", "pid" => 1, "root" => "/wt/b", "project" => "/wt/b", "mem_mb" => 7000, "cpus" => 3 }
    path, file = SuiteLock::Store.locked { SuiteLock::Store.add(big.merge("queued_at" => Time.now.to_f)) }
    assert_equal :ran, slot { :ran }
    File.write(path, JSON.generate(big.merge("queued_at" => Time.now.to_f - SuiteLock::HOLD_LINE_SECONDS, "seen_at" => Time.now.to_f)))
    assert_match(/the turn of cf:change for b/, assert_raises(SuiteLock::WaitExceeded) { slot(root: "/wt/b") { flunk } }.message)
  ensure
    file&.close
  end

  def test_a_killed_job_frees_its_slot
    holder = spawn_holder(30)
    Process.kill("KILL", holder.pid)
    assert_equal :ran, slot("suite", max_wait: 5) { :ran }
    assert_empty jobs
  end

  # The queueing process is killed while the command it waits on lives on.
  def test_a_command_that_outlives_its_queueing_process_still_counts
    pidfile = File.join(@dir, "child.pid")
    wrapper = Process.spawn(RbConfig.ruby, SCRIPT, "--", "sh", "-c", "echo $$ > #{pidfile}; exec sleep 30", err: File::NULL)
    sleep 0.02 until File.exist?(pidfile) && !File.empty?(pidfile) && jobs.any? && File.read(File.join(SuiteLock.jobs_dir, jobs.first)).include?("worker_started")
    child = File.read(pidfile).to_i
    Process.kill("KILL", wrapper)
    Process.wait(wrapper)
    assert_raises(SuiteLock::WaitExceeded) { slot("suite") { flunk } }

    path = File.join(SuiteLock.jobs_dir, jobs.first)
    assert_in_delta Time.now.to_f, JSON.parse(File.read(path))["orphaned_at"], 10
    old = Time.now.to_f - SuiteLock::ORPHAN_SECONDS - 1
    File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("orphaned_at" => old)))
    assert_equal :ran, slot("suite") { :ran }, "an orphan holds its slot for a limited time"
  ensure
    Process.kill("KILL", child) if child
  end

  def test_stopping_the_queueing_process_stops_its_command
    pidfile = File.join(@dir, "child.pid")
    wrapper = Process.spawn(RbConfig.ruby, SCRIPT, "--", "sh", "-c", "sleep 30 & echo $! > #{pidfile}; wait", err: File::NULL)
    sleep 0.02 until File.exist?(pidfile) && !File.empty?(pidfile)
    sleep 0.2
    Process.kill("TERM", wrapper)
    Process.wait(wrapper)
    assert_raises(Errno::ESRCH) { Process.kill(0, File.read(pidfile).to_i) }
    assert_empty jobs
  end

  # cf:change boots a preview server with nohup, which lives past the run.
  # Swaps a SuiteLock constant for the block, so a limit can be reached quickly.
  def with_limit(name, value)
    saved = SuiteLock.send(:remove_const, name)
    SuiteLock.const_set(name, value)
    yield
  ensure
    SuiteLock.send(:remove_const, name)
    SuiteLock.const_set(name, saved)
  end

  def stubborn_command
    ready = File.join(@dir, "ready")
    FileUtils.rm_f(ready)
    pid = Process.spawn("/bin/sh", "-c", "trap '' TERM; echo > #{ready}; while :; do sleep 0.1; done")
    sleep 0.02 until File.exist?(ready)
    pid
  end

  def test_a_command_that_ignores_the_signal_is_killed
    pid = stubborn_command
    with_limit(:STOP_GRACE, 0.2) { SuiteLock.stop(pid, "TERM") }
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
  end

  def test_a_second_signal_still_stops_the_command
    pid = stubborn_command
    stopping = Thread.new { SuiteLock.stop(pid, "TERM") }
    stopping.report_on_exception = false
    sleep 0.5
    stopping.raise(SignalException, "TERM")
    assert_raises(SignalException) { stopping.join }
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
  end

  def test_a_stop_without_ps_still_reaches_the_command
    pid = stubborn_command
    path = ENV.fetch("PATH")
    ENV["PATH"] = @dir
    with_limit(:STOP_GRACE, 0.2) { SuiteLock.stop(pid, "TERM") }
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
  ensure
    ENV["PATH"] = path
  end

  def test_a_hung_process_in_the_queue_does_not_block_a_job
    FileUtils.mkdir_p(SuiteLock.jobs_dir)
    out = StringIO.new
    File.open(File.join(@dir, "jobs.lock"), "w") do |file|
      file.flock(File::LOCK_EX)
      with_limit(:STORE_WAIT, 0.2) { assert_equal :ran, SuiteLock.with_slot("docker", out: out, root: "/wt/me") { :ran } }
    end
    assert_match(/running without it/, out.string)
  end

  def test_a_server_left_behind_does_not_hold_the_slot
    pidfile = File.join(@dir, "server.pid")
    system(RbConfig.ruby, SCRIPT, "--", "sh", "-c", "nohup sleep 30 >/dev/null 2>&1 & echo $! > #{pidfile}", err: File::NULL)
    server = File.read(pidfile).to_i
    assert Process.kill(0, server)
    assert_equal :ran, slot("suite") { :ran }
  ensure
    Process.kill("KILL", server) if server
  end

  def test_work_inside_a_slot_never_queues
    ENV["CF_QUEUE_CPUS"] = "1"
    nested = slot("cf:change") { slot("suite") { slot { :ran } } }
    assert_equal :ran, nested
    assert_nil ENV.fetch(SuiteLock::SLOT_ENV, nil)
  end

  def test_a_slot_left_in_the_environment_after_its_job_ended_does_not_count
    spawn_holder(5)
    ENV[SuiteLock::SLOT_ENV] = "000000009999-1"
    assert_raises(SuiteLock::WaitExceeded) { slot("suite") { flunk } }
  end

  def test_an_unhealthy_machine_holds_a_job_back
    out = StringIO.new
    error = assert_raises(SuiteLock::WaitExceeded) { slot(problem: "memory is being swapped out at 90 MB/s", out: out) { flunk } }
    assert_match(%r{swapped out at 90 MB/s}, error.message)
  end

  def test_an_unhealthy_machine_runs_nothing_beside_a_running_job
    spawn_holder(5, kind: "docker")
    waiter = SuiteLock::Waiter.new("docker", SuiteLock::WEIGHTS["docker"], "/wt/me", StringIO.new,
                                   health: Struct.new(:problem).new("low memory"), capacity: { mem_mb: 8000, cpus: 6 })
    waiter.send(:join)
    refute waiter.send(:try_start, SuiteLock::UNHEALTHY_WAIT + 1)
  ensure
    waiter&.release
  end

  def test_the_only_job_starts_on_an_unhealthy_machine_in_the_end
    out = StringIO.new
    waiter = SuiteLock::Waiter.new("docker", SuiteLock::WEIGHTS["docker"], "/wt/me", out,
                                   health: Struct.new(:problem).new("low memory"), capacity: { mem_mb: 8000, cpus: 6 })
    waiter.send(:join)
    refute waiter.send(:try_start, SuiteLock::UNHEALTHY_WAIT - 1)
    assert waiter.send(:try_start, SuiteLock::UNHEALTHY_WAIT)
    assert_match(/low memory, but nothing else is running/, out.string)
  ensure
    waiter&.release
  end

  def test_a_broken_queue_runs_the_job_with_a_warning
    File.write(File.join(@dir, "jobs"), "a file where the directory belongs")
    out = StringIO.new
    assert_equal :ran, slot(out: out) { :ran }
    assert_match(/not working .* running without it/, out.string)
  end

  def test_broken_state_files_are_survived
    FileUtils.mkdir_p(SuiteLock.jobs_dir)
    File.write(SuiteLock.turns_path, "{not json")
    File.write(File.join(SuiteLock.jobs_dir, "000000000001-1"), "{not json")
    assert_equal :ran, slot { :ran }
    assert_empty jobs
  end

  def test_a_failed_memory_reading_warns_once_and_carries_on
    health = Object.new
    def health.problem = raise("no reading")
    out = StringIO.new
    assert_equal :ran, SuiteLock.with_slot("docker", root: "/wt/me", max_wait: 1, out: out, health: health) { :ran }
    assert_equal 1, out.string.scan("could not read memory").size
  end

  def test_an_error_in_the_job_is_the_jobs_own
    error = assert_raises(RuntimeError) { slot { raise "job failed" } }
    assert_equal "job failed", error.message
    assert_empty jobs
  end

  def test_ci_has_no_queue
    ENV["CI"] = "true"
    assert_equal :ran, slot { jobs.empty? ? :ran : flunk }
  end

  # A toolkit from before the queue holds only suite.lock.
  def test_a_suite_of_an_older_toolkit_is_waited_for
    File.open(SuiteLock.lock_path, File::RDWR | File::CREAT) do |old|
      old.flock(File::LOCK_EX)
      File.write(SuiteLock.holder_path, "pid 7 worktree /wt/old")
      assert_match(%r{suite for old \(pid 7, /wt/old\)}, assert_raises(SuiteLock::WaitExceeded) { slot("suite") { flunk } }.message)
      pid = waiter("late", File.join(@dir, "late.log"))
      assert_equal :ran, slot { :ran }, "a suite waiting for the old one holds nobody else up"
      Process.kill("KILL", pid)
      Process.wait(pid)
    end
  end

  # An older toolkit's suite names no slot. Work it starts is still inside it.
  def test_work_inside_an_older_toolkits_suite_never_queues
    spawn_holder(5)
    ENV["CF_QUEUE_CPUS"] = "1"
    ENV[SuiteLock::HELD_ENV] = "1"
    assert_equal :ran, slot("cf:change") { :ran }
    ENV[SuiteLock::SLOT_ENV] = "a-job-that-ended"
    assert_raises(SuiteLock::WaitExceeded, "a shell that outlived its suite queues again") { slot("cf:change") { flunk } }
  end

  # The command lane and boot steps run with a bare environment.
  def test_a_step_with_a_bare_environment_is_still_inside_the_slot
    ENV["CF_QUEUE_CPUS"] = "1"
    result = slot("cf:change") do
      env = ChangeEnv.build(declared: [])[:env]
      ChangeProcess.run("#{RbConfig.ruby} #{SCRIPT} --max-wait 0.3 -- true", env: env, chdir: @dir, timeout: 20)
    end
    assert result.success?, result.output
  end

  def test_a_step_that_outlives_a_killed_cf_change_still_counts
    code = "%w[suite_lock change_process].each { |f| require '#{File.dirname(SCRIPT)}/' + f }; " \
           "SuiteLock.with_slot('suite', root: '/wt/a', health: #{HEALTHY}) { ChangeProcess.run('sleep 30', env: ENV.to_h, chdir: '/') }"
    pid = Process.spawn(RbConfig.ruby, "-e", code, err: File::NULL)
    job = -> { jobs.first ? JSON.parse(File.read(File.join(SuiteLock.jobs_dir, jobs.first))) : {} }
    sleep 0.05 until (job.call rescue {})["worker"]
    child = job.call["worker"]
    Process.kill("KILL", pid)
    Process.wait(pid)
    assert_raises(SuiteLock::WaitExceeded) { slot("suite") { flunk } }

    path = File.join(SuiteLock.jobs_dir, jobs.first)
    File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("worker_started" => "another start time")))
    assert_equal :ran, slot("suite") { :ran }, "a reused pid is not the job"
  ensure
    Process.kill("KILL", child) if child
  end

  def test_a_nested_command_does_not_become_the_jobs_worker
    slot do
      SuiteLock.worker(Process.pid)
      assert system(RbConfig.ruby, SCRIPT, "--", "true")
      assert_equal Process.pid, JSON.parse(File.read(File.join(SuiteLock.jobs_dir, jobs.first)))["worker"]
    end
  end

  def test_a_stopped_waiter_does_not_hold_the_line
    stuck = { "state" => "waiting", "kind" => "docker", "pid" => 1, "project" => "/wt/b", "mem_mb" => 1, "cpus" => 1, "queued_at" => Time.now.to_f }
    path, file = SuiteLock::Store.locked { SuiteLock::Store.add(stuck.merge("seen_at" => Time.now.to_f)) }
    assert_raises(SuiteLock::WaitExceeded) { slot { flunk } }
    File.write(path, JSON.generate(stuck.merge("seen_at" => Time.now.to_f - SuiteLock::STALE_WAITER - 1)))
    assert_equal :ran, slot { :ran }
  ensure
    file&.close
  end

  def test_a_failed_note_still_releases_everything
    slot("suite") do
      FileUtils.rm_f(SuiteLock.holder_path)
      FileUtils.mkdir_p(SuiteLock.holder_path)
    end
    FileUtils.rm_rf(SuiteLock.holder_path)
    assert_empty jobs
    refute SuiteLock::Store.held?(SuiteLock.lock_path)
  end

  def test_a_suite_tells_older_toolkits_inside_it_that_the_lock_is_held
    slot("suite") { assert_equal "1", ENV.fetch(SuiteLock::HELD_ENV) }
    slot { assert_nil ENV.fetch(SuiteLock::HELD_ENV, nil) }
  end

  def test_worktrees_of_a_repo_share_a_turn
    repo = File.join(@dir, "repo")
    [ %w[init -q repo], %w[-C repo -c user.email=t@e.c -c user.name=t commit -q --allow-empty -m i], %w[-C repo worktree add -q ../tree] ]
      .each { |args| assert system("git", *args, chdir: @dir) }
    [ repo, File.join(@dir, "tree") ].each { |root| slot(root: root) { :ran } }
    assert_equal [ File.realpath(File.join(repo, ".git")) ], SuiteLock::Store.turns["last"].keys.map { |key| File.realpath(key) }
  end

  def test_a_bad_wait_setting_falls_back
    ENV["CF_SUITE_LOCK_MAX_WAIT"] = "2h"
    assert_equal SuiteLock::MAX_WAIT, SuiteLock.max_wait
  end

  def test_a_waiter_that_gives_up_leaves_nothing_behind
    holder = spawn_holder(5)
    assert_raises(SuiteLock::WaitExceeded) { slot("suite") { flunk } }
    assert_equal [ holder.pid ], jobs.map { |name| name.split("-").last.to_i }
  end

  Memory = Struct.new(:read)

  # --- the pinned goal ---

  def repo(name)
    path = File.join(@dir, name)
    assert system("git", "init", "-q", path)
    path
  end

  def pin(*repos) = QueueGoal.set("ship it", repos)

  def job(project, seq, state: "waiting", kind: "docker", mem: 2000, cpus: 1, **data)
    now = Time.now.to_f
    SuiteLock::Job.new(path: format("%012d-1", seq), data: { "state" => state, "kind" => kind, "project" => project, "mem_mb" => mem, "cpus" => cpus, "cancels" => 0, "session" => nil, "remote" => nil,
                                                             "queued_at" => now, "seen_at" => now, "started_at" => now + seq }.merge(data.transform_keys(&:to_s)))
  end

  def line(running, waiting, goal: %w[g], goals: { "ship it" => goal }, last: {}, links: {})
    pinned = goals.map { |name, ids| QueueGoal::Goal.new(name: name, repos: ids.map { |id| { "path" => id, "id" => id } }) }
    SuiteLock::Line.new(running, waiting, last: last, goals: pinned, links: links, capacity: { mem_mb: 8000, cpus: 6 }, now: Time.now.to_f)
  end

  def seqs(jobs) = jobs.map(&:seq)

  def test_jobs_of_the_goal_go_first_and_take_turns_among_its_repos
    waiting = [ job("a", 1), job("g", 2), job("g", 3), job("h", 4) ]
    assert_equal [ 4, 2, 3, 1 ], seqs(line([], waiting, goal: %w[g h], last: { "g" => 5 }).order)
  end

  def test_nothing_else_starts_while_a_job_of_the_goal_waits
    full = [ job("x", 1, state: "running", mem: 5000) ]
    small = job("a", 2, mem: 100)
    assert_nil line(full, [ small ]).why(small), "without a goal job waiting, others start"
    assert_match(/turn of docker for g \(pinned goal ship it\)/, line(full, [ small, job("g", 3, mem: 4000) ]).why(small))
  end

  def test_nothing_is_stopped_when_there_is_room_for_both
    mine = job("g", 9)
    assert_empty line([ job("a", 1, state: "running", restartable: true) ], [ mine ]).victims(mine)
  end

  def test_the_newest_other_job_is_stopped_when_the_goal_does_not_fit
    running = [ job("a", 1, state: "running", mem: 3000, restartable: true), job("b", 2, state: "running", mem: 3000, restartable: true) ]
    mine = job("g", 9, mem: 4000)
    assert_equal [ 2 ], seqs(line(running, [ mine ]).victims(mine))
    big = job("g", 9, mem: 7000)
    assert_equal [ 1, 2 ], seqs(line(running, [ big ]).victims(big)).sort
    running.last.data["cancel"] = "ship it"
    assert_empty line(running, [ mine ]).victims(mine), "one that is already stopping is enough"
  end

  def test_only_a_job_that_helps_is_stopped
    running = [ job("a", 1, state: "running", kind: "suite", restartable: true), job("b", 2, state: "running", restartable: true) ]
    mine = job("g", 9, kind: "suite")
    assert_equal [ 1 ], seqs(line(running, [ mine ]).victims(mine)), "two suites never overlap, so the other suite is the one in the way"
  end

  def test_nothing_is_stopped_when_it_would_not_be_enough
    running = [ job("a", 1, state: "running", mem: 5000), job("b", 2, state: "running", mem: 2000, restartable: true) ]
    mine = job("g", 9, mem: 4000)
    assert_empty line(running, [ mine ]).victims(mine)
  end

  def test_who_is_never_stopped
    mine = job("g", 9, mem: 7000)
    { "unregistered" => {}, "stopped twice" => { restartable: true, cancels: 2 }, "orphan" => { restartable: true, orphaned_at: 1 } }.each do |why, data|
      assert_empty line([ job("a", 1, state: "running", **data) ], [ mine ]).victims(mine), why
    end
    assert_empty line([ job("g", 1, state: "running", restartable: true) ], [ mine ]).victims(mine), "the goal's own job"
    other = job("b", 9, mem: 7000)
    assert_empty line([ job("a", 1, state: "running", restartable: true) ], [ other ]).victims(other), "for a job outside the goal"
  end

  RANKED = { "one" => %w[p1], "two" => %w[p2], "three" => %w[p3], "four" => %w[p4] }.freeze

  def test_a_higher_goal_goes_before_a_lower_one
    waiting = [ job("x", 1), job("p3", 2), job("p1", 3), job("p2", 4), job("p1", 5) ]
    ranked = line([], waiting, goals: RANKED, last: { "p1" => 9 })
    assert_equal [ 3, 5, 4, 2, 1 ], seqs(ranked.order)
    full = [ job("x", 9, state: "running", mem: 5000) ]
    small = job("p2", 1, mem: 100)
    assert_match(/turn of docker for p1 \(pinned goal one\)/, line(full, [ small, job("p1", 2, mem: 4000) ], goals: RANKED).why(small))
    small = job("p1", 1, mem: 100)
    assert_nil line(full, [ small, job("p2", 2, mem: 4000) ], goals: RANKED).why(small), "a lower goal holds nothing above it back"
  end

  def test_a_goal_stops_only_lower_jobs_and_the_lowest_first
    running = %w[p2 p4 p3].map.with_index(1) { |project, seq| job(project, seq, state: "running", mem: 2500, restartable: true) }
    stopped = ->(mine) { line(running, [ mine ], goals: RANKED).victims(mine).map(&:project) }
    assert_equal %w[p4], stopped.call(job("p1", 9, mem: 2500))
    assert_equal %w[p3 p4], stopped.call(job("p1", 9, mem: 5000)).sort
    assert_equal %w[p4], stopped.call(job("p3", 9, mem: 2500))
    assert_empty stopped.call(job("p3", 9, mem: 5000)), "that would need a higher goal's job to stop"
    assert_empty stopped.call(job("p4", 9, mem: 2500))
    assert_empty stopped.call(job("x", 9, mem: 2500))
  end

  # Of several sets that make enough room, the one that spares higher goals.
  def test_a_higher_goals_job_is_spared_when_a_lower_one_will_do
    running = [ job("p4", 1, state: "running", mem: 1000), job("p3", 2, state: "running", mem: 1000), job("p2", 3, state: "running", mem: 5000) ]
    running.each { |other| other.data["restartable"] = true }
    mine = job("p1", 9, mem: 6500)
    assert_equal %w[p2 p4], line(running, [ mine ], goals: RANKED).victims(mine).map(&:project).sort
  end

  def test_a_low_job_is_stopped_twice_at_most_however_many_goals_arrive
    low = job("p4", 1, state: "running", mem: 6000, restartable: true)
    stops = %w[p3 p2 p1].map do |project|
      mine = job(project, 9, mem: 4000)
      chosen = line([ low ], [ mine ], goals: RANKED).victims(mine)
      low.data["cancels"] += chosen.size
      chosen.size
    end
    assert_equal [ 1, 1, 0 ], stops
    assert_match(/pinned goal four; stopped 2 times already, so it runs to the end/, line([ low ], [], goals: RANKED).standing(low))
  end

  def test_the_status_says_which_goal_may_stop_a_job
    says = ->(project, **data) { line([], [], goals: RANKED).standing(job(project, 1, state: "running", **data)) }
    assert_equal "pinned goal one; runs to the end", says.call("p1", restartable: true)
    assert_equal "pinned goal two; a higher goal may stop it", says.call("p2", restartable: true)
    assert_equal "a pinned goal may stop it", says.call("x", restartable: true)
    assert_equal "pinned goal two; runs to the end", says.call("p2")
  end

  # Starts `command` as a restartable job of an ordinary repo.
  def start_restartable(root, command, log)
    Process.spawn(RbConfig.ruby, SCRIPT, "--name", "scan", "--mem-mb", "6000", "--cpus", "2", "--restartable", "--", "sh", "-c", command,
                  chdir: root, err: log, out: log)
  end

  def test_a_job_stopped_for_the_goal_starts_over_and_succeeds
    goal, other = repo("goal"), repo("other")
    pin(goal)
    runs, log = File.join(@dir, "runs"), File.join(@dir, "scan.log")
    pid = start_restartable(other, "echo $$ >> #{runs}; if [ $(wc -l < #{runs}) -lt 2 ]; then sleep 30 & wait; fi", log)
    sleep 0.02 until File.exist?(runs) && File.size(runs).positive?
    first = File.read(runs).to_i
    out = StringIO.new
    done = slot(root: goal, max_wait: 20, out: out, weight: { mem_mb: 6000, cpus: 2 }) do
      assert_raises(Errno::ESRCH, "the stopped command is gone before the goal runs") { Process.kill(0, first) }
      File.read(runs).lines.size
    end
    assert_equal 1, done, "it does not start over while the goal runs"
    Process.wait(pid)
    assert_equal 0, $CHILD_STATUS.exitstatus, "its caller sees the second run's result"
    assert_equal 2, File.read(runs).lines.size
    assert_match(/stopping scan for other .*to make room for docker for goal \(pinned goal ship it\)/, out.string)
    assert_match(/scan was stopped so the pinned goal ship it can run. This is not a failure/, File.read(log))
  end

  # The request arrives after the work is done and before it is withdrawn.
  def test_a_result_reached_before_the_stop_is_kept
    original = SuiteLock.method(:mark_restartable)
    SuiteLock.define_singleton_method(:mark_restartable) do |value, **options|
      Thread.current.raise(SuiteLock::Preempted) unless value
      original.call(value, **options)
    end
    attempts = 0
    assert_equal :finished, slot { SuiteLock.restartable { (attempts += 1) && :finished } }
    assert_equal 1, attempts
  ensure
    SuiteLock.define_singleton_method(:mark_restartable, original)
  end

  def test_a_job_waiting_for_something_else_says_so
    slot do
      SuiteLock.waiting_for("port 5173") { assert_match(/ran no work yet: waiting for port 5173/, queue_cli.last) }
      refute_match(/5173/, queue_cli.last)
    end
  end

  def test_a_long_wait_polls_less_often
    ENV["CF_SUITE_LOCK_POLL"] = "1"
    assert_equal 1, SuiteLock.poll(59)
    assert_equal 5, SuiteLock.poll(61)
    assert_operator SuiteLock.poll(61), :<, SuiteLock::STALE_WAITER
  end

  def test_a_job_is_only_stoppable_inside_its_restartable_part
    state = -> { SuiteLock::Store.parse(File.join(SuiteLock.jobs_dir, jobs.first))["restartable"] }
    seen = []
    slot do
      seen << state.call
      SuiteLock.restartable { seen << state.call }
      seen << state.call
    end
    assert_equal [ nil, true, false ], seen
  end

  def test_a_stopped_job_leaves_no_worker_thread_behind
    worker = nil
    attempts = 0
    slot(max_wait: 5) do
      attempts += 1
      SuiteLock.restartable do
        next if attempts > 1

        worker = Thread.new do
          sleep
        ensure
          sleep 0.3 # slow to clean up
          raise IOError, "the cleanup failed"
        end
        worker.report_on_exception = false
        SuiteLock::Store.update(File.join(SuiteLock.jobs_dir, jobs.first), "cancel" => "ship it")
        sleep 5
      end
    end
    assert_equal 2, attempts
    refute worker.alive?
  end

  def own_job = File.join(SuiteLock.jobs_dir, jobs.first)

  # What the goal's job does, from inside the job it stops.
  def stop_me = SuiteLock::Store.update(own_job, "cancel" => "ship it") && sleep(5)

  def test_a_job_is_stopped_at_most_twice_and_cleans_up_inside_its_slot
    seen = []
    cleaned = []
    SuiteLock.with_slot("docker", root: "/wt/me", max_wait: 5, out: StringIO.new, health: Struct.new(:problem).new(nil),
                                  on_requeue: -> { cleaned << SuiteLock::Store.parse(own_job)["cancel"] }) do
      seen << SuiteLock::Store.parse(own_job)["cancels"]
      SuiteLock.restartable { stop_me if seen.size < 3 }
    end
    assert_equal [ 0, 1, 2 ], seen
    assert_equal [ "ship it", "ship it" ], cleaned, "it still counts as stopping while it cleans up"
  end

  def test_a_stopped_job_waits_as_long_as_it_takes
    attempts = 0
    ran = File.join(@dir, "goal-ran")
    slot("suite", max_wait: 0.1) do
      attempts += 1
      next assert(File.exist?(ran), "the other job had its turn first") if attempts > 1

      # Its own shell ends, so it is not one of this job's processes.
      code = "require '#{SCRIPT}'; SuiteLock.with_slot('suite', root: '/wt/g', health: #{HEALTHY}) { sleep 1; File.write('#{ran}', '') }"
      outside = { SuiteLock::SLOT_ENV => nil, SuiteLock::HELD_ENV => nil }
      assert system(outside, "/bin/sh", "-c", "\"$0\" -e \"$1\" >/dev/null 2>&1 &", RbConfig.ruby, code)
      wait_for_jobs(2)
      SuiteLock.restartable do
        SuiteLock::Store.update(File.join(SuiteLock.jobs_dir, jobs.min), "cancel" => "ship it")
        sleep 5
      end
    end
    assert_equal 2, attempts
  end

  def test_a_request_from_before_the_restartable_part_does_not_count
    attempts = 0
    slot do
      attempts += 1
      SuiteLock::Store.update(own_job, "cancel" => "ship it")
      SuiteLock.restartable { sleep 0.2 }
    end
    assert_equal 1, attempts
  end

  # Open3 waits for its command when it is interrupted.
  def test_a_command_run_through_open3_is_stopped_too
    attempts = 0
    started = SuiteLock::CLOCK.call
    slot(max_wait: 5) do
      attempts += 1
      SuiteLock.restartable do
        next if attempts > 1

        SuiteLock::Store.update(own_job, "cancel" => "ship it")
        Open3.popen3("sleep 20", pgroup: true) { |*, wait| wait.join }
      end
    end
    assert_operator SuiteLock::CLOCK.call - started, :<, 10
  end

  def test_the_containers_of_a_stopped_command_are_removed_and_no_others
    calls = File.join(@dir, "docker.log")
    File.write(File.join(@dir, "docker"), "#!/bin/sh\necho \"$@\" >> #{calls}\n[ $1 = ps ] && printf 'mine 41\\nother 42\\n'\n", perm: 0o755)
    path = ENV.fetch("PATH")
    ENV["PATH"] = "#{@dir}:#{path}"
    SuiteLock.remove_containers([ 41 ])
    assert_equal "rm -f mine", File.readlines(calls, chomp: true).last

    attempts = 0
    removed = nil
    original = SuiteLock.method(:remove_containers)
    SuiteLock.define_singleton_method(:remove_containers) { |pids| removed = pids }
    left = File.join(@dir, "left")
    slot(max_wait: 5) do
      attempts += 1
      SuiteLock.restartable do
        next if attempts > 1

        # The command goes at once; its child ignores the signal.
        ignore = "trap '' TERM; echo $$ > #{left}; while :; do sleep 0.1; done"
        Thread.new { sleep(0.02) until File.size?(left); SuiteLock::Store.update(own_job, "cancel" => "ship it") }
        Open3.popen3("/bin/sh", "-c", "/bin/sh -c \"$1\" & wait", "x", ignore, pgroup: true) { |*, wait| wait.join }
      end
    end
    pid = File.read(left).to_i
    assert_includes removed, pid
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
  ensure
    SuiteLock.define_singleton_method(:remove_containers, original) if original
    ENV["PATH"] = path
  end

  def test_nothing_is_stopped_on_an_unhealthy_machine
    goal = repo("goal")
    pin(goal)
    victim, file = SuiteLock::Store.locked { SuiteLock::Store.add(job("a", 1, state: "running", mem: 7000, restartable: true, cancels: 0).data) }
    assert_raises(SuiteLock::WaitExceeded) { slot(root: goal, problem: "low memory") { flunk } }
    assert_nil SuiteLock::Store.parse(victim)["cancel"]
    assert_raises(SuiteLock::WaitExceeded) { slot(root: goal) { flunk } }
    assert_equal "ship it", SuiteLock::Store.parse(victim)["cancel"]
  ensure
    file&.close
  end

  def test_only_the_first_of_the_goals_jobs_stops_another
    running = [ job("a", 1, state: "running", mem: 7000, restartable: true) ]
    first, second = job("g", 8), job("g", 9)
    waiting = line(running, [ first, second ])
    assert_equal [ 1 ], seqs(waiting.victims(first))
    first.data["queued_at"] -= SuiteLock::HOLD_LINE_SECONDS
    assert_empty line(running, [ first, second ]).victims(second)
  end

  def test_nothing_is_stopped_while_a_toolkit_without_ranked_goals_waits
    running = [ job("a", 1, state: "running", mem: 7000, restartable: true) ]
    mine, old = job("g", 9), job("b", 8)
    old.data.delete("remote")
    assert_empty line(running, [ mine, old ]).victims(mine)
    old.data["seen_at"] = Time.now.to_f - 3600
    assert_equal [ 1 ], seqs(line(running, [ mine, old ]).victims(mine)), "one that hangs does not count"
  end

  def test_a_hung_docker_does_not_hold_the_cleanup
    File.write(File.join(@dir, "docker"), "#!/bin/sh\nsleep 20\necho late\n", perm: 0o755)
    path = ENV.fetch("PATH")
    ENV["PATH"] = "#{@dir}:#{path}"
    started = SuiteLock::CLOCK.call
    with_limit(:DOCKER_WAIT, 0.3) { SuiteLock.remove_containers([ 41 ]) }
    assert_operator SuiteLock::CLOCK.call - started, :<, 5
  ensure
    ENV["PATH"] = path
  end

  def test_only_known_or_declared_commands_may_start_over
    refute SuiteLock.may_restart?({ max_wait: 600.0 }, %w[bundle exec rake test]), "the commit hook has no time to run twice"
    assert SuiteLock.may_restart?({}, %w[bundle exec rake test])
    ENV["CF_SUITE_LOCK_MAX_WAIT"] = "600"
    refute SuiteLock.may_restart?({}, %w[bundle exec rake test])
    ENV.delete("CF_SUITE_LOCK_MAX_WAIT")
    refute SuiteLock.may_restart?({}, %w[make all])
    assert SuiteLock.may_restart?({ restartable: true }, %w[xcodebuild test])
    _, err = capture_io { refute SuiteLock.may_restart?({ restartable: true }, %w[terraform apply]) }
    assert_match(/--restartable is ignored/, err)
  end

  def test_a_named_command_needs_a_size
    _, err = capture_io { assert_equal 2, SuiteLock.run(%w[--name build -- true]) }
    assert_match(/usage/, err)
    capture_io { assert_equal 2, SuiteLock.run(%w[--mem-mb 10 --cpus 1 -- true]) }
    assert_equal 0, SuiteLock.run(%w[--name build --mem-mb 10 --cpus 1 -- true])
  end

  # An older toolkit has no job file, so it cannot be told to stop.
  def test_the_goal_waits_for_a_suite_of_an_older_toolkit
    goal = repo("goal")
    pin(goal)
    File.open(SuiteLock.lock_path, "w") do |old|
      old.flock(File::LOCK_EX)
      error = assert_raises(SuiteLock::WaitExceeded) { slot("suite", root: goal) { flunk } }
      assert_match(/running: suite/, error.message)
    end
    assert_equal :ran, slot("suite", root: goal) { :ran }
  end

  # Two accounts of one person: same home, different Claude config folders.
  def test_two_accounts_share_one_queue_and_one_goal
    home = File.join(@dir, "home")
    FileUtils.mkdir_p(home)
    goal = repo("goal")
    account = ->(name) { { "HOME" => home, "CLAUDE_CONFIG_DIR" => File.join(home, name), "CF_SUITE_LOCK_DIR" => nil } }
    queue = File.expand_path("../scripts/machine_queue.rb", __dir__)
    assert system(account.call("one"), RbConfig.ruby, queue, "goal", "set", "ship it", goal, out: File::NULL)
    ready = File.join(@dir, "ready")
    pid = Process.spawn(account.call("one"), RbConfig.ruby, SCRIPT, "--name", "scan", "--mem-mb", "10", "--cpus", "1", "--",
                        "sh", "-c", "echo > #{ready}; exec sleep 20", chdir: goal, err: File::NULL)
    sleep 0.02 until File.exist?(ready)
    shown, = Open3.capture2(account.call("two"), RbConfig.ruby, queue)
    assert_match(/Pinned goal 1: ship it/, shown)
    assert_match(/scan for goal \(pid #{pid}, .*; pinned goal ship it; runs to the end$/, shown)
    assert_empty Dir.glob(File.join(home, "{one,two}", "**", "*")), "nothing is kept in an account's folder"
  ensure
    Process.kill("TERM", pid) && Process.wait(pid) if pid
  end

  def queue_cli(*args)
    out, err = StringIO.new, StringIO.new
    [ MachineQueue.main(args, out: out, err: err), out.string + err.string ]
  end

  def test_the_goal_is_set_shown_and_cleared
    a, b = repo("a"), repo("b")
    assert_equal 0, queue_cli("goal", "set", "ship it", a, b, File.join(a, ".")).first
    assert_match(%r{Pinned goal 1: ship it \(.*/a, .*/b\), pinned 20}, queue_cli("goal").last)
    assert_equal 2, QueueGoal.all.first.repos.size
    assert_match(/No pinned goal/, queue_cli("goal", "clear").last)
    assert_empty QueueGoal.all
    status, text = queue_cli("goal", "set", "typo", File.join(@dir, "missing"))
    assert_equal 2, status
    assert_match(/not in a git repo/, text)
    assert_equal 2, queue_cli("nonsense").first
  end

  def test_goals_are_added_ordered_and_removed
    a, b, c = repo("a"), repo("b"), repo("c")
    names = -> { QueueGoal.all.map(&:name) }
    { "one" => a, "two" => b, "three" => c }.each { |name, path| assert_equal 0, queue_cli("goal", "add", name, path).first }
    assert_equal %w[one two three], names.call
    assert_equal 0, queue_cli("goal", "add", "two", b, c).first
    assert_equal [ %w[one two three], 2 ], [ names.call, QueueGoal.all[1].repos.size ]
    assert_match(/Pinned goal 1: three .*\nPinned goal 2: one .*\nPinned goal 3: two /, queue_cli("goal", "order", "three").last)
    [ %w[order nope], %w[clear nope] ].each do |args|
      status, text = queue_cli("goal", *args)
      assert_equal 2, status
      assert_match(/no pinned goal is named nope/, text)
    end
    assert_equal 0, queue_cli("goal", "clear", "one").first
    assert_equal %w[three two], names.call
    assert_equal 0, queue_cli("goal", "set", "only", a).first
    assert_equal %w[only], names.call
  end

  def test_a_remote_id_is_the_host_and_path_of_any_url_form_and_never_a_secret
    [ "https://github.com/Acme/App.git", "https://github.com/acme/app/", "https://alice:s3cret@github.com/acme/app.git", "https://s3cret@github.com:8443/acme/app?token=s3cret#x",
      "https://alice:s3@cret@github.com/acme/app", "git@github.com:acme/app.git", "github.com:/acme/app.git/", "ssh://git@github.com:22/acme/app.git", "git+ssh://git@github.com/acme/app" ].each do |url|
      assert_equal "github.com/acme/app", QueueGoal.remote_id(url), url
    end
    [ "", "/srv/git/app.git", "../app", "file:///srv/app", "https://alice:s3/cret@github.com/acme/app", "https://alice:1/s3cret@github.com/acme/app", "alice:s3@cret@github.com:acme/app",
      "ext::sh -c s3cret", "https://github.com/" ].each { |url| assert_nil QueueGoal.remote_id(url), url }
  end

  def test_an_ssh_alias_is_resolved_and_a_real_host_is_not
    bin = File.join(@dir, "bin")
    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, "ssh"), <<~'SH')
      #!/bin/sh
      for host; do :; done
      case $host in (Work|github.com-work) echo "hostname GitHub.com" ;; (*) echo "hostname other.test" ;; esac
    SH
    File.chmod(0o755, File.join(bin, "ssh"))
    before = ENV.fetch("PATH")
    ENV["PATH"] = "#{bin}:#{before}"
    [ "Work:acme/app", "git@github.com-work:acme/app.git", "ssh://github.com/acme/app" ].each { |url| assert_equal "github.com/acme/app", QueueGoal.remote_id(url), url }
    assert_equal "gitbox/acme/app", QueueGoal.remote_id("https://gitbox/acme/app"), "an alias is for ssh only"
  ensure
    ENV["PATH"] = before
  end

  def covered?(goal, path)
    id = path.empty? ? "" : QueueGoal.repo_id(path)
    goal.covers?(id, QueueGoal.origin_id(id))
  end

  def clone(name, url)
    repo(name).tap { |path| assert system("git", "-C", path, "remote", "add", "origin", url) }
  end

  def test_a_clone_at_another_path_is_covered_and_a_repo_without_a_remote_is_not
    pin(clone("one", "https://github.com/acme/app"), repo("bare"))
    goal = QueueGoal.all.first
    two = clone("two", "git@github.com:acme/app.git")
    assert covered?(goal, two)
    assert_equal "same remote as the goal", linked("s", two).last
    [ clone("three", "git@github.com:acme/api.git"), repo("four"), "" ].each { |path| refute covered?(goal, path), path }
  end

  # Two jobs that rank each other by different answers would each wait for the
  # other on an idle machine. Here git fails in the process of one of them.
  def test_a_git_that_fails_in_one_waiting_process_stops_nobody
    app, api = clone("app", "https://github.com/acme/app"), clone("api", "https://github.com/acme/api")
    far = %w[app api].map { |name| QueueGoal::Goal.new(name: name, repos: [ { "remote" => "github.com/acme/#{name}" } ], set_at: 1) }
    QueueGoal.edit { QueueGoal.save(far) }
    broken = File.join(@dir, "broken")
    FileUtils.mkdir_p(broken)
    git = Open3.capture2("which", "git").first.strip
    File.write(File.join(broken, "git"), "#!/bin/sh\ncase \"$*\" in *get-url*) exit 1;; esac\nexec #{git} \"$@\"\n", perm: 0o755)
    outside = { SuiteLock::SLOT_ENV => nil, SuiteLock::HELD_ENV => nil }
    start = lambda do |root, env|
      Process.spawn(outside.merge(env), RbConfig.ruby, SCRIPT, "--name", File.basename(root), "--mem-mb", "10", "--cpus", "6", "--max-wait", "15", "--",
                    "true", chdir: root, err: File.join(@dir, "#{File.basename(root)}.log"))
    end
    pids = SuiteLock.with_slot("docker", out: StringIO.new, root: @dir, weight: { mem_mb: 10, cpus: 6 }) do
      [ start.call(app, { "PATH" => "#{broken}:#{ENV.fetch('PATH')}" }), start.call(api, {}) ].tap do
        sleep 0.05 until jobs.size == 3
        sleep 0.5 # each has looked at the line at least once
      end
    end
    ended = pids.map { |pid| Process.wait2(pid).last.exitstatus }
    assert_equal [ 0, 0 ], ended, %w[app api].map { |name| File.read(File.join(@dir, "#{name}.log")) }.join
  end

  def test_a_failed_look_at_the_origin_is_not_kept
    two = QueueGoal.repo_id(clone("late", "https://github.com/acme/late"))
    config = File.join(two, "config")
    FileUtils.mv(config, "#{config}.away")
    assert_nil QueueGoal.origin_id(two)
    FileUtils.mv("#{config}.away", config)
    assert_equal "github.com/acme/late", QueueGoal.origin_id(two)
  end

  def test_a_name_another_mac_would_change_is_refused
    path = repo("named")
    [ "x" * 61, "​", "a\nb", "a\e[31mb" ].each { |name| assert_raises(QueueGoal::Invalid, name.inspect) { QueueGoal.set(name, [ path ]) } }
    [ "x" * 60, "café" ].each { |name| assert_equal [ name ], QueueGoal.set(name, [ path ]).map(&:name) }
  end

  # 0.83.0 rewrites the file without a stamp, also for an order or a clear of
  # one goal, which leave every pin's own time as it was.
  def test_a_list_edited_by_an_older_toolkit_is_as_new_as_its_file
    path = repo("old")
    QueueGoal.set("one", [ path ])
    data = JSON.parse(File.read(QueueGoal.path)).except("stamp")
    data["goals"].each { |goal| goal["set_at"] = 1 }
    File.write(QueueGoal.path, JSON.generate(data))
    assert_in_delta QueueGoal.now_ms, QueueGoal.standing["stamp"], 5000
  end

  # An older toolkit needs an `id` in every repo and reads none as no goal.
  def test_a_received_list_has_no_id_for_an_older_reader
    QueueGoal.edit { QueueGoal.save([ QueueGoal::Goal.new(name: "far", repos: [ { "remote" => "github.com/acme/app" } ], set_at: 1) ], stamp: 5, origin: "alice.desk", received_at: 1) }
    data = JSON.parse(File.read(QueueGoal.path))
    assert_equal [ 1, [ { "remote" => "github.com/acme/app" } ] ], [ data["version"], data["goals"][0]["repos"] ]
    assert_equal %w[github.com/acme/app], QueueGoal.all.first.paths
    queue_cli("goal", "clear")
    assert_equal [ [], nil ], JSON.parse(File.read(QueueGoal.path)).values_at("goals", "origin"), "an empty list, not no file"
  end

  def test_every_edit_gets_a_later_stamp_than_the_list_it_replaces
    a = repo("a")
    ahead = QueueGoal.now_ms + 300_000
    QueueGoal.edit { QueueGoal.save([], stamp: ahead) }
    [ %W[set one #{a}], %W[add two #{a}], %w[order two], %w[clear one], %w[clear] ].each.with_index(1) do |args, i|
      assert_equal 0, queue_cli("goal", *args).first
      assert_equal ahead + i, QueueGoal.standing["stamp"], args.first
    end
  end

  def test_a_name_with_other_letters_works_without_a_locale
    queue = File.expand_path("../scripts/machine_queue.rb", __dir__)
    env = { "LC_ALL" => "C", "LANG" => nil, "RUBYOPT" => nil }
    a = repo("a")
    [ [ "set", "Größe", a ], [ "add", "two", a ], %w[order Größe], [] ].each do |args|
      out, err, status = Open3.capture3(env, RbConfig.ruby, queue, "goal", *args)
      assert status.success?, err
      assert_includes out.dup.force_encoding("UTF-8"), "Größe"
    end
    assert_equal %w[Größe two], QueueGoal.all.map(&:name)
  end

  def test_goals_added_at_the_same_moment_are_all_kept
    paths = Array.new(8) { |i| repo("r#{i}") }
    queue = File.join(File.dirname(SCRIPT), "machine_queue.rb")
    pids = paths.map.with_index { |path, i| Process.spawn(RbConfig.ruby, queue, "goal", "add", "g#{i}", path, out: File::NULL) }
    assert(pids.all? { |pid| Process.wait2(pid).last.success? })
    assert_equal Array.new(8) { |i| "g#{i}" }, QueueGoal.all.map(&:name).sort
  end

  def test_a_damaged_entry_costs_no_other_goal
    a, b = repo("a"), repo("b")
    QueueGoal.set("one", [ a ])
    QueueGoal.add("two", [ b ])
    data = JSON.parse(File.read(QueueGoal.path))
    goals = data["goals"]
    [ data.merge("goals" => [ goals[0], { "name" => "bad" }, goals[1] ]), data.merge("version" => 2) ].each_with_index do |damaged, i|
      File.write(QueueGoal.path, text = JSON.generate(damaged))
      assert_equal i.zero? ? %w[one two] : [], QueueGoal.all.map(&:name)
      [ [ "add", "three", a ], %w[order two], %w[clear two] ].each do |args|
        status, said = queue_cli("goal", *args)
        assert_equal 2, status
        assert_match(/this version cannot read/, said)
        assert_equal text, File.read(QueueGoal.path), "an edit that cannot read it all changes nothing"
      end
    end
    assert_equal 0, queue_cli("goal", "set", "one", a).first
    assert_equal %w[one], QueueGoal.all.map(&:name)
  end

  def test_a_goals_name_is_found_as_it_was_typed
    odd = "caf\xC3"
    [ " spaced ", odd ].each { |name| assert_equal 0, queue_cli("goal", "add", name, repo("a")).first }
    assert_equal [ "caf?", "spaced" ], queue_cli("goal", "order", odd).then { QueueGoal.all.map(&:name) }
    [ " spaced ", odd ].each { |name| assert_equal 0, queue_cli("goal", "clear", name).first }
    assert_empty QueueGoal.all
  end

  # --- which goal a session works on ---

  def linked(session, repo)
    link = GoalLinks.of(QueueGoal.all, session: session, repo: (id = repo && QueueGoal.repo_id(repo)), remote: id && QueueGoal.origin_id(id), links: GoalLinks.load)
    [ link.goal&.name, link.why.sub(/ at 20.*/, "") ]
  end

  def pin_two
    a, b = repo("a"), repo("b")
    QueueGoal.set("one", [ a ])
    QueueGoal.add("two", [ a, b ])
    [ a, b ]
  end

  def test_a_session_is_on_the_highest_goal_of_its_repo
    a, b = pin_two
    assert_equal [ "one", "same repo as the goal" ], linked("s", a)
    assert_equal [ "two", "same repo as the goal" ], linked("s", b)
    assert_equal [ nil, "its repo is in no goal" ], linked("s", repo("c"))
    assert_equal [ nil, "not in a git repo" ], linked("s", nil)
    git = [ "git", "-C", a, "-c", "user.name=t", "-c", "user.email=t@example.com" ]
    assert system(*git, "commit", "-q", "--allow-empty", "-m", "x")
    assert system(*git, "worktree", "add", "-q", File.join(@dir, "wt"), err: File::NULL)
    assert_equal [ "one", "same repo as the goal" ], linked("s", File.join(@dir, "wt")), "a worktree is the same repo"
  end

  def test_the_users_correction_beats_the_repo_until_it_is_reset
    a, = pin_two
    GoalLinks.link("s", "two")
    assert_equal [ "two", "linked by hand" ], linked("s", a)
    assert_equal [ "two", "linked by hand" ], linked("s", nil)
    assert_equal [ "one", "same repo as the goal" ], linked("other", a)
    GoalLinks.unlink("s")
    assert_equal [ nil, "taken off by hand" ], linked("s", a)
    GoalLinks.reset("s")
    assert_equal [ "one", "same repo as the goal" ], linked("s", a)
  end

  def test_a_correction_counts_only_for_goals_that_are_pinned
    a, b = pin_two
    GoalLinks.link("linked", "two")
    GoalLinks.unlink("off")
    QueueGoal.set("three", [ a ])
    assert_equal [ "three", "same repo as the goal" ], linked("linked", a)
    assert_equal [ "three", "same repo as the goal" ], linked("off", a), "a goal pinned later goes by the repo"
    assert_equal [ nil, "its repo is in no goal" ], linked("off", b)
  end

  def test_a_link_needs_a_goal_and_its_name_when_there_are_several
    assert_match(/no goal is pinned/, assert_raises(QueueGoal::Invalid) { GoalLinks.link("s") }.message)
    assert_match(/no goal is pinned/, assert_raises(QueueGoal::Invalid) { GoalLinks.unlink("s") }.message)
    pin_two
    assert_match(/name one: "one", "two"/, assert_raises(QueueGoal::Invalid) { GoalLinks.link("s") }.message)
    assert_match(/no pinned goal is named three/, assert_raises(QueueGoal::Invalid) { GoalLinks.link("s", "three") }.message)
    QueueGoal.remove("two")
    GoalLinks.link("s")
    assert_equal [ "one", "linked by hand" ], linked("s", nil)
  end

  def test_damaged_corrections_are_ignored_but_never_overwritten
    a, = pin_two
    GoalLinks.link("s", "two")
    good = JSON.parse(File.read(GoalLinks.path))
    good["x"] = { "goal" => "one" }
    endless = %({ "s": { "goal": "two", "off": [], "at": 1e400 } })
    [ "{", "[]", endless, JSON.generate(good), "{ \"\xFF\": 1 }" ].each do |text|
      File.write(GoalLinks.path, text)
      assert_nil GoalLinks.load
      assert_equal [ "one", "same repo as the goal" ], linked("s", a)
      [ -> { GoalLinks.link("s", "two") }, -> { GoalLinks.unlink("s") }, -> { GoalLinks.reset("s") } ].each do |edit|
        assert_match(/would lose its corrections/, assert_raises(QueueGoal::Invalid, &edit).message)
      end
      assert_equal text, File.read(GoalLinks.path)
    end
    GoalLinks.reset_all
    assert_equal({}, GoalLinks.load)
  end

  def test_a_change_drops_corrections_older_than_a_year
    pin_two
    entry = ->(days) { { "goal" => "two", "off" => [], "at" => Time.now.to_i - (days * 86_400) } }
    File.write(GoalLinks.path, JSON.generate("old" => entry.(366), "new" => entry.(364)))
    GoalLinks.link("s", "one")
    assert_equal %w[new s], GoalLinks.load.keys
  end

  # launchd and cron start jobs without a locale.
  def test_a_goal_with_an_accent_works_without_a_locale
    a = repo("a")
    plain = { "LANG" => nil, "LC_ALL" => "C", "LC_CTYPE" => nil, "CLAUDE_CODE_SESSION_ID" => "s" }
    queue = File.join(File.dirname(SCRIPT), "machine_queue.rb")
    assert system(plain, RbConfig.ruby, queue, "goal", "set", "caf\u00E9", a, out: File::NULL)
    assert_equal [ "caf\u00E9" ], QueueGoal.all.map(&:name)
    GoalLinks.link("s")
    out, status = Open3.capture2e(plain, RbConfig.ruby, SCRIPT, "--name", "scan", "--mem-mb", "10", "--cpus", "1", "--",
                                  RbConfig.ruby, queue, chdir: repo("b"))
    assert status.success?
    refute_match(/not working/, out)
    assert_includes out.dup.force_encoding("UTF-8"), "pinned goal caf\u00E9"
  end

  def test_the_queue_follows_the_correction
    now = Time.now.to_i
    links = { "off" => { "goal" => nil, "off" => [ "ship it" ], "at" => now }, "on" => { "goal" => "ship it", "off" => [], "at" => now } }
    waiting = [ job("g", 1, session: "off"), job("g", 2, session: "plain"), job("x", 3, session: "on"), job("g", 4) ]
    order = seqs(line([], waiting, links: links, last: { "g" => 5 }).order)
    assert_equal [ 3, 2, 4, 1 ], order, "by the user's word, then by repo, with or without a session"

    mine = job("x", 9, session: "on")
    full = { state: "running", mem: 7000 }
    victims = ->(running) { seqs(line([ running ], [ mine ], links: links).victims(mine)) }
    assert_equal [ 1 ], victims.(job("g", 1, **full, session: "off", restartable: true))
    assert_empty victims.(job("g", 1, **full, session: "off")), "only a restartable job is ever stopped"
    assert_empty victims.(job("g", 1, **full, session: "plain", restartable: true)), "a job of the same goal is not"
  end

  def test_a_job_carries_its_session_and_the_queue_reads_the_corrections
    saved = ENV.fetch("CLAUDE_CODE_SESSION_ID", nil)
    _, b = pin_two
    QueueGoal.remove("two")
    ENV["CLAUDE_CODE_SESSION_ID"] = "s"
    GoalLinks.link("s")
    seen = nil
    SuiteLock.with_slot("docker", out: StringIO.new, root: b) do
      now = SuiteLock::Line.read({ mem_mb: 8000, cpus: 6 })
      seen = now.running.map { |job| [ job.data["session"], now.goal_of(job)&.name ] }
    end
    assert_equal [ [ "s", "one" ] ], seen
  ensure
    ENV["CLAUDE_CODE_SESSION_ID"] = saved
  end

  # A second clone of a goal's repo, and a repo with no remote, whose key must
  # be there all the same.
  def test_a_job_carries_its_repos_remote_and_is_ranked_by_it
    QueueGoal.set("app", [ clone("first", "https://github.com/acme/app") ])
    seen = [ clone("second", "git@github.com:acme/app.git"), repo("local") ].map do |root|
      SuiteLock.with_slot("docker", out: StringIO.new, root: root) do
        now = SuiteLock::Line.read({ mem_mb: 8000, cpus: 6 })
        [ SuiteLock::Store.parse(own_job).fetch("remote"), now.goal_of(now.running.first)&.name ]
      end
    end
    assert_equal [ [ "github.com/acme/app", "app" ], [ nil, nil ] ], seen
  end

  def test_a_job_from_a_plain_terminal_does_not_switch_stopping_off
    saved = ENV.fetch("CLAUDE_CODE_SESSION_ID", nil)
    ENV.delete("CLAUDE_CODE_SESSION_ID")
    plain = nil
    SuiteLock.with_slot("docker", out: StringIO.new, root: repo("a")) { plain = SuiteLock::Store.parse(own_job) }
    assert plain.key?("session")
    assert_nil plain["session"]
    mine = job("g", 9)
    waiting = SuiteLock::Job.new(path: format("%012d-1", 10), data: plain.merge("state" => "waiting", "project" => "b"))
    running = job("a", 1, state: "running", mem: 7000, restartable: true)
    assert_equal [ 1 ], seqs(line([ running ], [ mine, waiting ]).victims(mine))
  ensure
    ENV["CLAUDE_CODE_SESSION_ID"] = saved
  end

  def test_the_order_says_who_pinned_the_goal
    saved = ENV.fetch("CLAUDE_CODE_SESSION_ID", nil)
    ENV["CLAUDE_CODE_SESSION_ID"] = "abc-123"
    pin(repo("a"))
    assert_match(/pinned \d{4}-\d\d-\d\d \d\d:\d\d from agent session abc-123 in #{Regexp.escape(Dir.pwd)}$/, queue_cli.last)
    ENV.delete("CLAUDE_CODE_SESSION_ID")
    pin(repo("a"))
    assert_match(/from a terminal in/, queue_cli.last)
    assert_match(/only\s+when the user asked/, queue_cli("--help").last)
  ensure
    ENV["CLAUDE_CODE_SESSION_ID"] = saved
  end

  def test_a_goal_file_of_another_version_or_a_damaged_one_is_no_goal
    pin(repo("a"))
    data = JSON.parse(File.read(QueueGoal.path))
    [ JSON.generate(data.merge("version" => 2)), "{", "[]", '{"version":1,"goals":[{}]}' ].each do |text|
      File.write(QueueGoal.path, text)
      assert_empty QueueGoal.all, text
    end
  end

  def test_the_status_says_who_is_next_and_why
    goal = repo("goal")
    pin(goal)
    spawn_holder(5)
    log = File.join(@dir, "log")
    pids = [ waiter("x", log, root: "/wt/other"), waiter("y", log, root: goal) ]
    text = queue_cli.last
    assert_match(/Running:\n  suite for holder .*3072 MB, 3 cores; runs to the end/, text)
    assert_match(/1\. suite for goal .*; pinned goal ship it; running: suite for holder/, text)
    assert_match(/2\. suite for other .*it is the turn of suite for goal|2\. suite for other .*running: suite/, text)
  ensure
    (pids || []).each { |pid| Process.kill("KILL", pid) && Process.wait(pid) }
  end

  def test_the_status_says_when_the_machine_holds_jobs_back
    pid = nil
    spawn_holder(5)
    pid = waiter("x", File.join(@dir, "log"))
    out = StringIO.new
    MachineQueue.status(out, health: Struct.new(:problem).new("low memory"))
    assert_match(/^Machine: low memory; that holds waiting jobs back/, out.string)
  ensure
    Process.kill("KILL", pid) && Process.wait(pid) if pid
  end

  def test_capacity_is_a_share_of_the_smaller_of_host_and_docker_vm
    memory = Memory.new({ total_mb: 24_576 })
    read = ->(docker, env = {}) { SuiteLock::Capacity.read(env: env, reader: memory, docker: -> { docker }, cpus: 10) }
    assert_equal({ mem_mb: 10_000, cpus: 8 }, read.call(20_000))
    assert_equal 12_288, read.call(nil)[:mem_mb]
    assert_equal({ mem_mb: 5000, cpus: 2 }, read.call(20_000, { "CF_QUEUE_MEM_MB" => "5000", "CF_QUEUE_CPUS" => "2" }))
    assert_equal 1, SuiteLock::Capacity.read(env: {}, reader: memory, docker: -> { nil }, cpus: 2)[:cpus]
  end

  def test_health_reads_pressure_free_memory_and_swap_rate
    now = 0
    swapped = 5000
    problem = lambda do |memory, more|
      health = SuiteLock::Health.new(reader: Memory.new({ total_mb: 1000, available_mb: 500, pressure_normal: true }.merge(memory)),
                                     swapped: -> { swapped }, clock: -> { now })
      now += 1
      swapped += more
      health.problem
    end
    assert_nil problem.call({}, 0), "swap already in use is not a problem"
    assert_nil problem.call({ pressure_normal: nil }, 0)
    assert_nil problem.call({ pressure_normal: false }, 0), "macOS can sit at its warning level all day"
    assert_match(/only 200 MB .* pressure/, problem.call({ pressure_normal: false, available_mb: 200 }, 0))
    assert_nil problem.call({ available_mb: 200 }, 0)
    assert_match(%r{20 MB/s}, problem.call({ pressure_normal: false }, 20))
    assert_match(/only 100 MB/, problem.call({ available_mb: 100 }, 0))
    assert_match(%r{20 MB/s}, problem.call({}, 20))
  end

  def test_default_max_wait_outlasts_three_queued_suites
    assert_operator SuiteLock::MAX_WAIT, :>=, 4 * 1500
  end
end
