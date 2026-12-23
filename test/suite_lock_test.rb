# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "stringio"
require "open3"
require "rbconfig"
require "fileutils"
require_relative "../scripts/suite_lock"
require_relative "../scripts/review_stage1"
require_relative "../scripts/change_env"
require_relative "../scripts/change_process"

class SuiteLockTest < Minitest::Test
  SCRIPT = File.expand_path("../scripts/suite_lock.rb", __dir__)
  ENV_KEYS = [ "CF_SUITE_LOCK_DIR", "CF_SUITE_LOCK_POLL", "CF_QUEUE_MEM_MB", "CF_QUEUE_CPUS", "CI", "CF_SUITE_LOCK_MAX_WAIT",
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
    assert_includes row.detail, "suite lock"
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
    assert_match(/queued \d+s for the suite lock/, row.detail)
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
  def slot(kind = "docker", problem: nil, root: "/wt/me", max_wait: 0.3, out: StringIO.new, &)
    SuiteLock.with_slot(kind, root: root, max_wait: max_wait, out: out, health: Struct.new(:problem).new(problem), &)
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
