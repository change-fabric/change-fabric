# frozen_string_literal: true

require_relative "pulse_helper"
require "open3"
require "rbconfig"
require_relative "../scripts/supervisor_wait"
require_relative "../scripts/supervisor_judge"
require_relative "../scripts/pulse_stamp"

# The waiter on a fake clock and a temp home: no real sleeping.
class SupervisorWaitTest < Minitest::Test
  include PulseHome

  SCRIPT = File.expand_path("../scripts/supervisor_wait.rb", __dir__)
  # A short life, so a silent run takes few polls.
  LIFETIME = 6600
  WOKEN = "<task-notification>woken"
  # What a hook of an interactive terminal session sees.
  ATTENDED = { "CLAUDE_CODE_ENTRYPOINT" => "cli", "CLAUDE_CODE_SESSION_ATTENDED" => "1" }.freeze

  class FakeOwner
    attr_accessor :alive, :session

    def initialize = @alive = true
    def alive? = @alive
    def claim(session) = @session = session
    def current?(session) = @session == session
  end

  def setup
    super
    @prev_env = %w[CF_STATE_HOME CF_TRIAGE_ROOT].to_h { |name| [ name, ENV.fetch(name, nil) ] }
    ENV.delete("CF_STATE_HOME")
    ENV["CF_TRIAGE_ROOT"] = File.join(@home, "triage")
    @project = File.join(@home, "proj")
    FileUtils.mkdir_p(@project)
    @now = t(0)
    @owner = FakeOwner.new
    @err = StringIO.new
    @hooks = []
    state.update({ "mode" => "merge-ready" })
    pulse("engaged_at" => t(0).iso8601)
  end

  def teardown
    @prev_env.each { |name, value| ENV[name] = value }
    super
  end

  def state = CfState.new(host: "claude", project: @project, session_id: @session, root: CfState.root(home: @home), home: @home)

  def pulse(values) = state.update_pulse { |pulse| pulse.merge!(values) }

  # An agent whose last sign of life is at `minute`.
  def agent(id, minute)
    pulse("open_subagents" => [ { "id" => id, "started_at" => t(minute).iso8601 } ],
          "agents" => { id => { "last_tool_at" => t(minute).iso8601, "tool_in_flight" => false } })
  end

  # Runs the block once, when the fake clock reaches `minute`.
  def at(minute, &block) = @hooks << [ t(minute), block ]

  def advance(seconds)
    @now += seconds
    due, @hooks = @hooks.partition { |time, _| time <= @now }
    due.each { |_, block| block.call }
  end

  def waiter(name = "Stop", **extra)
    event = { "hook_event_name" => name, "session_id" => @session, "cwd" => @project }.merge(extra.transform_keys(&:to_s))
    SupervisorWait.new(event, home: @home, clock: -> { @now }, sleeper: ->(s) { advance(s) }, owner: @owner, err: @err, lifetime: @lifetime || LIFETIME, env: @env || ATTENDED)
  end

  def run_waiter(name = "Stop", **extra) = waiter(name, **extra).run

  def minutes = (@now - t(0)) / 60

  def dir = SupervisorAlerts.session_dir(@session)
  def log_rows = File.readlines(File.join(dir, "supervisor.log.jsonl")).map { |line| JSON.parse(line) }
  def decisions = log_rows.map { |row| row["decision"] }
  def saved = JSON.parse(File.read(File.join(dir, "supervisor.json")))

  def save_schedule(minute, state = {})
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "supervisor.json"), JSON.generate(state: state, next_check_at: t(minute).iso8601))
  end

  def scan_alert(subject, kind: "error")
    problem = { "session" => @session, "kind" => kind, "subject" => subject, "project" => "proj", "line" => "[cf] supervisor: proj #{subject}" }
    SupervisorAlerts.new(now: @now).apply([ problem ], keep: ->(_) { true })
  end

  def entry(subject, kind: "error")
    SupervisorAlerts.new(now: @now).entries[SupervisorCore.alert_key(@session, kind, subject)]
  end

  # --- speaking and silence ---

  def test_a_stalled_agent_wakes_the_session_once_with_one_line
    agent("a1", 0)
    assert_equal 2, run_waiter
    assert_equal 1, @err.string.lines.size
    assert_includes @err.string, "stall a1"
    assert_includes @err.string, "cannot confirm a1", "there is no transcript to read"
    assert_in_delta 15, minutes, 1
    assert_equal 0, run_waiter, "the same stall is not a new fact"
    assert_equal 1, @err.string.lines.size
    assert_equal "expired", decisions.last
  end

  # The agent's transcript, with one message at each of `minutes`.
  def write_transcript(id, *minutes)
    file = File.join(@home, ".claude", "projects", "-proj", @session, "subagents", "agent-#{id}.jsonl")
    FileUtils.mkdir_p(File.dirname(file))
    rows = minutes.map { |minute| "#{JSON.generate(type: 'assistant', timestamp: t(minute).iso8601(3), message: { content: 'x' })}\n" }
    File.write(file, rows.join, mode: "a")
  end

  def test_an_agent_that_thinks_while_its_transcript_grows_never_wakes
    agent("a1", 0)
    write_transcript("a1", 0)
    (5..110).step(5) { |minute| at(minute) { write_transcript("a1", minute) } }
    assert_equal 0, run_waiter
    assert_empty @err.string
  end

  def test_a_stall_is_confirmed_when_the_transcript_stops_too
    agent("a1", 0)
    write_transcript("a1", 0, 10)
    assert_equal 2, run_waiter
    assert_in_delta 25, minutes, 1, "measured from the last message"
    refute_includes @err.string, "cannot confirm"
  end

  def test_a_stall_at_the_55_minute_step_is_heard_within_a_minute_with_no_scanner
    pulse("workflow_active" => true)
    agent("a1", 0)
    write_transcript("a1", 0)
    save_schedule(55, "step" => 4)
    assert_equal 2, run_waiter
    assert_includes 15.0..16.0, @now.to_f / 60 - t(0).to_f / 60
    assert_equal 0, run_waiter, "once"
    assert_equal 1, @err.string.lines.size
  end

  def test_a_hung_call_waits_45_minutes
    agent("a1", 0)
    state.update_pulse { |pulse| pulse["agents"]["a1"]["tool_in_flight"] = true }
    assert_equal 2, run_waiter
    assert_in_delta 45, minutes, 1
  end

  def test_the_scanner_and_the_waiter_finding_one_stall_make_one_wake
    agent("a1", 0)
    write_transcript("a1", 0)
    at(15) { scan_alert("a1", kind: "stall") }
    assert_equal 2, run_waiter
    assert_equal 1, @err.string.scan("a1").size
    assert entry("a1", kind: "stall")["acked_at"]
    assert_equal 0, run_waiter
    assert_equal 1, @err.string.lines.size
  end

  def test_a_scanner_stall_for_an_agent_that_has_moved_since_is_acked_silently
    agent("a1", 0)
    at(10) do
      scan_alert("a1", kind: "stall")
      pulse("open_subagents" => [], "agents" => { "a1" => { "last_tool_at" => t(10).iso8601 } })
    end
    at(11) { pulse("agents" => {}) }
    assert_equal 0, run_waiter
    assert entry("a1", kind: "stall")["acked_at"]
    assert_empty @err.string
  end

  def test_steady_work_is_silent_and_follows_the_backoff
    pulse("workflow_active" => true)
    assert_equal 0, run_waiter
    assert_empty @err.string
    assert_equal [ 300, 600, 1200, 2400 ], log_rows.filter_map { |row| row["delay"] }.first(4)
  end

  def test_nothing_to_manage_suspends_after_three_empty_checks
    assert_equal 0, run_waiter
    assert_equal %w[armed sleep sleep suspend], decisions
    assert_in_delta 15, minutes, 1
    assert_empty @err.string
  end

  def test_a_suspended_session_waits_for_a_user_or_work
    run_waiter
    count = decisions.size
    run_waiter
    run_waiter("UserPromptSubmit", prompt: WOKEN)
    run_waiter("SessionStart")
    assert_equal count, decisions.size, "neither a wake nor a stop resumes it"
    [ [ "UserPromptSubmit", { prompt: "go on" } ], [ "SubagentStart", { agent_id: "a1" } ], [ "PostToolUse", { tool_name: "Workflow" } ] ].each do |name, extra|
      before = decisions.count("armed")
      run_waiter(name, **extra)
      assert_equal before + 1, decisions.count("armed"), name
      assert_equal "suspend", decisions.last
    end
  end

  def test_a_stop_that_reports_work_resumes_a_suspended_session
    run_waiter
    pulse("background_tasks" => 1, "counts_at" => @now.iso8601)
    run_waiter
    assert_equal 2, decisions.count("armed")
  end

  def test_an_hour_old_task_count_does_not_block_suspend
    pulse("background_tasks" => 2, "session_crons" => 1, "counts_at" => t(0).iso8601)
    3.times { run_waiter unless log_exists? && decisions.last == "suspend" }
    assert_equal "suspend", decisions.last
    assert_operator minutes, :>, 60
  end

  def log_exists? = File.exist?(File.join(dir, "supervisor.log.jsonl"))

  def test_a_launch_after_the_last_count_counts_as_work_for_an_hour
    facts = ->(minute) { SupervisorWait::Facts.new(@session, state.pulse, t(minute)).to_h["background_tasks"] }
    pulse("background_tasks" => 0, "counts_at" => t(0).iso8601, "background_at" => t(1).iso8601)
    assert_equal [ 1, 0 ], [ facts.call(2), facts.call(61) ]
    pulse("counts_at" => t(2).iso8601)
    assert_equal 0, facts.call(3), "a later count of none wins"
  end

  def test_unreadable_state_is_reported_not_read_as_fine
    at(3) { File.write(File.join(@dir, "pulse_cursor.json"), "{") }
    assert_equal 2, run_waiter
    assert_includes @err.string, "unreadable"
  end

  def test_an_unreadable_session_record_is_reported
    at(3) { Dir.glob(File.join(CfState.root(home: @home), "sessions", "claude", "by-id", "*.json")).each { |file| File.write(file, "{") } }
    assert_equal 2, run_waiter
    assert_includes @err.string, "unreadable session record"
  end

  def test_an_over_budget_command_and_a_red_ci_are_errors
    File.write(File.join(@dir, "pulse_budgets.json"), JSON.generate([ { command: "suite", budget_s: 60, started_at: t(0).iso8601 } ]))
    write_events({ event: "ci_red", pr: 7, at: t(0).iso8601 })
    assert_equal 2, run_waiter
    assert_includes @err.string, "ci_red 7"
    assert_equal 2, run_waiter
    assert_includes @err.string, "over_budget suite"
  end

  def report(unit_state)
    FileUtils.mkdir_p(ENV.fetch("CF_TRIAGE_ROOT"))
    units = [ { unit: "u", repo: "acme/web", group: "g", state: unit_state } ]
    File.write(Triage::Paths.report_file, JSON.generate(units: units, groups: [ { group: "g", name: "launch", done: 9, total: 10 } ]))
  end

  def test_a_band_change_speaks_in_a_session_of_that_repo
    pulse("project_id" => "repo:github.com/acme/web", "workflow_active" => true)
    report("active")
    at(4) { report("escalated") }
    assert_equal 2, run_waiter
    assert_includes @err.string, "launch green to red"
  end

  def test_a_band_change_in_another_repo_is_silent
    pulse("project_id" => "repo:github.com/acme/other", "workflow_active" => true)
    report("active")
    at(4) { report("escalated") }
    assert_equal 0, run_waiter
    assert_empty @err.string
  end

  # --- scanner alerts ---

  def test_a_stall_made_at_the_55_minute_step_is_heard_within_a_scan_and_30_seconds
    pulse("workflow_active" => true)
    save_schedule(55, "step" => 4)
    at(20) { scan_alert("a1", kind: "stall") } # the first scan after the limit is crossed
    assert_equal 2, run_waiter
    assert_operator @now - t(20), :<=, 30
    assert_includes @err.string, "proj a1"
    assert entry("a1", kind: "stall")["acked_at"]
    assert_equal 0, run_waiter, "an acked alert is not spoken again"
  end

  def test_an_alert_for_a_stall_already_spoken_is_acked_without_a_wake
    agent("a1", 0)
    assert_equal 2, run_waiter
    at(minutes + 5) { scan_alert("a1", kind: "stall") }
    assert_equal 0, run_waiter
    assert entry("a1", kind: "stall")["acked_at"]
    assert_equal 1, @err.string.lines.size
  end

  def test_a_malformed_alert_line_is_skipped_and_never_acked
    pulse("workflow_active" => true)
    scan_alert("x")
    File.write(SupervisorAlerts.alert_file(@session), "not json\n[]\n{\"key\":\"zz\"}\n")
    assert_equal 0, run_waiter
    assert_nil entry("x")["acked_at"]
  end

  def test_alert_text_is_one_clean_bounded_line
    pulse("workflow_active" => true)
    scan_alert("a\nb\e[31m#{'c' * 900}")
    assert_equal 2, run_waiter
    assert_equal 1, @err.string.lines.size
    refute_match(/[[:cntrl:]]/, @err.string.chomp)
    assert_operator @err.string.size, :<=, SupervisorWait::LINE_MAX + 1
  end

  # --- the wake cap ---

  # Each round is a new process with a new fact, as after a real wake.
  def wake_with_new_fact(index)
    scan_alert("fact-#{index}")
    run_waiter("UserPromptSubmit", prompt: WOKEN)
  end

  def test_wakes_stop_at_the_cap_across_processes_and_go_on_after_an_hour
    pulse("workflow_active" => true)
    cap = SupervisorWait::Wakes::CAP
    assert_equal [ 2 ] * cap, Array.new(cap) { |i| wake_with_new_fact(i) }
    last = @now
    assert_equal 2, wake_with_new_fact(cap), "held, then spoken"
    assert_includes SupervisorWait::Wakes::RESET_S..(SupervisorWait::Wakes::RESET_S + 60), @now - last
    assert_equal 1, decisions.count("capped"), "logged once, not on every poll"
    assert entry("fact-#{cap}")["acked_at"]
  end

  def test_a_held_alert_stays_unacked_until_a_real_prompt_releases_it
    pulse("workflow_active" => true)
    SupervisorWait::Wakes::CAP.times { |i| wake_with_new_fact(i) }
    held = prompt = nil
    at(minutes + 5) { held = entry("late").fetch("acked_at", :missing).inspect }
    at(minutes + 6) do
      prompt = @now
      waiter("UserPromptSubmit", prompt: "status?").run
    end
    scan_alert("late")
    assert_equal 2, run_waiter
    assert_equal "nil", held
    assert_includes 0..30, @now - prompt
  end

  def test_only_a_typed_prompt_resets_the_cap
    wakes = SupervisorWait::Wakes.new(@session)
    lock = SupervisorWait.lock(@session)
    SupervisorWait::Wakes::CAP.times { wakes.record(@now) }
    run_waiter("Stop", stop_hook_active: true)
    run_waiter("UserPromptSubmit", prompt: WOKEN)
    assert wakes.capped?(@now)
    run_waiter("UserPromptSubmit", prompt: "hello")
    refute wakes.capped?(@now)
  ensure
    lock&.close
  end

  def test_a_cron_prompt_does_not_reset_the_cap
    stamp("Stop", background_tasks: [], session_crons: [ { "prompt" => "check the queue" } ])
    wakes = SupervisorWait::Wakes.new(@session)
    SupervisorWait::Wakes::CAP.times { wakes.record(@now) }
    lock = SupervisorWait.lock(@session)
    run_waiter("UserPromptSubmit", prompt: "check the queue")
    assert wakes.capped?(@now)
    run_waiter("UserPromptSubmit", prompt: "how is the queue?")
    refute wakes.capped?(@now)
  ensure
    lock&.close
  end

  def test_a_main_call_in_flight_keeps_the_waiter_and_never_wakes
    stamp("PreToolUse", tool_name: "Bash", tool_use_id: "u1")
    at(50) { scan_alert("main", kind: "stall") }
    assert_equal 0, run_waiter
    assert_empty @err.string
    assert_equal "expired", decisions.last
    assert_nil entry("main", kind: "stall")["acked_at"], "the scanner's mail is still due"
  end

  def test_nothing_wakes_the_session_at_a_permission_prompt
    stamp("PreToolUse", tool_name: "Bash", tool_use_id: "u1")
    stamp("PermissionRequest", tool_name: "Bash")
    agent("a1", 0)
    at(60) { stamp("PostToolUse", tool_name: "Bash", tool_use_id: "u1") }
    assert_equal 2, run_waiter
    assert_in_delta 60, minutes, 1
  end

  def test_a_wake_that_cannot_be_counted_is_not_made
    pulse("workflow_active" => true)
    scan_alert("x")
    FileUtils.mkdir_p(File.join(dir, "wakes.json.tmp"))
    assert_equal 0, run_waiter
    assert_empty @err.string
    assert_equal "failed", decisions.last
  end

  # --- one waiter, and when it must go ---

  def test_a_second_start_exits_at_once
    lock = SupervisorWait.lock(@session)
    assert_nil SupervisorWait.lock(@session)
    assert_equal 0, run_waiter
    assert_equal t(0), @now
  ensure
    lock&.close
  end

  def test_new_work_brings_a_far_check_forward
    pulse("workflow_active" => true)
    save_schedule(55)
    at(10) { waiter("SubagentStart", agent_id: "a2").run }
    seen = nil
    at(16) { seen = decisions.last }
    run_waiter
    assert_equal "sleep", seen
  end

  def test_a_dead_host_a_new_session_and_an_opt_out_each_end_it_silently
    pulse("workflow_active" => true)
    changes = { "orphaned" => -> { @owner.alive = false }, "stale_session" => -> { @owner.session = "s2" },
                "off" => -> { pulse("opted_out" => true) } }
    changes.each do |reason, change|
      @owner.alive = true
      start = minutes
      at(start + 3, &change)
      assert_equal 0, run_waiter, reason
      assert_equal reason, decisions.last
      assert_in_delta start + 3, minutes, 1
    end
    assert_empty @err.string
  end

  def test_it_leaves_before_the_hook_timeout_and_keeps_the_schedule_for_the_next
    pulse("workflow_active" => true)
    assert_equal 0, run_waiter
    assert_equal "expired", decisions.last
    assert_operator @now - t(0), :<, LIFETIME + 60
    assert_operator SupervisorWait::LIFETIME_S, :>, SupervisorCore::DELAYS.last
    assert_operator SupervisorWait::LIFETIME_S + 600, :<=, SupervisorWait::TIMEOUT_S
    due = saved["next_check_at"]
    at(minutes + 2) { @owner.alive = false }
    run_waiter
    assert_equal due, saved["next_check_at"], "re-arming neither checks early nor restarts the schedule"
  end

  def test_a_machine_that_slept_checks_after_a_grace_not_a_full_step_later
    agent("a1", 0)
    at(6) { @now = t(300) }
    at(301) { agent("a1", 301) }
    assert_equal 0, run_waiter
    assert_includes decisions, "machine_slept"
    assert_operator minutes, :<, 310
    assert_empty @err.string, "an agent that moved again after the sleep did not stall"
  end

  def test_quiet_time_counts_from_the_wake_after_a_sleep
    @lifetime = 82_800
    { false => 315, true => 345 }.each do |in_flight, want|
      @now = t(0)
      FileUtils.rm_rf(dir)
      agent("a1", 0)
      pulse("agents" => { "a1" => { "last_tool_at" => t(0).iso8601, "tool_in_flight" => in_flight } })
      at(6) { @now = t(300) }
      assert_equal 2, run_waiter
      assert_in_delta want, minutes, 1
      assert_match(/stall a1 quiet #{want - 300}m/, @err.string)
    end
  end

  def test_the_next_waiter_still_counts_from_the_wake
    agent("a1", 0)
    at(6) { @now = t(300) }
    assert_equal 0, run_waiter
    assert_operator minutes, :<, 310, "its life ended while the machine slept"
    assert_equal 2, run_waiter
    assert_in_delta 315, minutes, 1
  end

  def test_a_stall_that_was_said_is_not_said_again_after_a_sleep
    agent("a1", 0)
    assert_equal 2, run_waiter
    @lifetime = 82_800
    at(20) { @now = t(300) }
    at(400) { @owner.alive = false }
    assert_equal 0, run_waiter
    assert_equal 1, @err.string.lines.size
  end

  def test_a_wake_from_sleep_brings_one_reminder
    @lifetime = 82_800
    stamp("UserPromptSubmit", prompt: "go")
    stop("Run `bin/reindex` and paste the output here. Should I merge the parser branch?")
    at(1) { @now = t(600) }
    assert_equal 2, run_waiter
    assert_in_delta 605, minutes, 1
    assert_equal 1, @err.string.lines.size
    stamp("UserPromptSubmit", prompt: WOKEN)
    stamp("PreToolUse", tool_name: "AskUserQuestion")
    stop("I asked.")
    assert_equal 2, run_waiter
    assert_in_delta 635, minutes, 1, "the missed ones are not made up for"
  end

  def test_a_hook_timeout_is_logged_and_frees_the_lock
    pulse("workflow_active" => true)
    at(3) { raise SignalException, "TERM" }
    assert_equal 0, run_waiter
    assert_equal "terminated", decisions.last
    assert_empty @err.string
    refute SupervisorAlerts.waiter?(@session)
  end

  def test_an_unengaged_session_leaves_no_files
    pulse("engaged_at" => nil)
    assert_equal 0, run_waiter
    refute File.exist?(dir)
  end

  def test_other_events_and_subagent_tool_calls_do_not_arm
    [ [ "PostToolUse", { tool_name: "Bash" } ], [ "PostToolUse", { tool_name: "Agent", agent_id: "a1" } ], [ "PreToolUse", {} ] ].each do |name, extra|
      assert_equal 0, run_waiter(name, **extra)
    end
    assert_equal t(0), @now
  end

  # `claude -p` and the SDKs wait for this hook before they exit.
  def test_a_headless_or_unknown_session_never_arms
    agent("a1", 0)
    [ %w[sdk-cli 0], %w[sdk-py 0], %w[sdk-ts 0], %w[claude-vscode 1], %w[cli 0], [ "cli", nil ], [ nil, "1" ], [ nil, nil ] ].each do |entry, attended|
      @env = { "CLAUDE_CODE_ENTRYPOINT" => entry, "CLAUDE_CODE_SESSION_ATTENDED" => attended }
      assert_equal 0, run_waiter
      assert_equal [ t(0), nil ], [ @now, @owner.session ], @env.inspect
    end
    refute_path_exists dir
  end

  def test_a_headless_hook_process_returns_at_once
    pulse("engaged_at" => Time.now.utc.iso8601, "agents" => { "a1" => { "last_tool_at" => (Time.now - 3600).utc.iso8601 } })
    event = JSON.generate(hook_event_name: "Stop", session_id: @session, cwd: @project)
    env = { "HOME" => @home, "CLAUDE_CODE_ENTRYPOINT" => "sdk-cli", "CLAUDE_CODE_SESSION_ATTENDED" => "0" }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    out, status = Open3.capture2e(env, RbConfig.ruby, SCRIPT, stdin_data: event)
    assert_equal [ "", 0 ], [ out, status.exitstatus ]
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, SupervisorWait::SETTLE_S
  end

  def test_a_corrupt_state_file_starts_over
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "supervisor.json"), "{")
    assert_equal 0, run_waiter
    assert_equal %w[state_unreadable armed], decisions.first(2)
  end

  # --- waiting on the user ---

  ASK = "Run `bin/reindex` on the server and paste the output here."

  # One hook event through the stamp hook, as the host fires it.
  def stamp(name, **extra)
    event = { "hook_event_name" => name, "session_id" => @session, "cwd" => @project }.merge(extra.transform_keys(&:to_s))
    PulseStamp.new(event, home: @home, now: @now, bin: @home).call
  end

  def stop(message = "ok", tasks: [], active: false)
    stamp("Stop", last_assistant_message: message, background_tasks: tasks, session_crons: [], stop_hook_active: active)
  end

  def wait_on_user(prompt = "how do I reindex?")
    stamp("UserPromptSubmit", prompt: prompt)
    stop(ASK)
  end

  # What the host does with a session left idle: exit 2 starts a turn, which
  # arms a waiter from its prompt and one from its Stop; exit 0 starts nothing.
  # Returns the minutes of the wakes.
  def leave_idle(minutes_max = 60 * 40)
    @lifetime = SupervisorWait::LIFETIME_S # the shipped one: the gaps are longer than LIFETIME
    wakes = []
    while run_waiter == 2
      wakes << minutes.round
      stamp("UserPromptSubmit", prompt: WOKEN)
      yield wakes.size if block_given?
      stop("Asked.", active: true)
      break if minutes > minutes_max
    end
    wakes
  end

  def reminders = @err.string.lines.grep(/waited on the user/)
  def unengage = pulse("engaged_at" => nil)

  def test_a_session_left_idle_gets_all_three_reminders_then_nothing
    [ true, false ].each do |engaged|
      @now = t(0)
      @err = StringIO.new
      unengage unless engaged
      wait_on_user
      times = leave_idle
      assert_equal 3, times.size, engaged.inspect
      [ 30, 90, 210 ].zip(times) { |want, got| assert_in_delta want, got, 2 }
      assert_equal 3, reminders.size
      assert_equal 3, reminders.map { |line| line[/user for ([^.]+)\./, 1] }.uniq.size, "each names the age"
      refute SupervisorAlerts.waiter?(@session)
    end
  end

  def test_an_open_question_wakes_an_idle_session_with_a_command_running
    running = [ { "type" => "shell", "command" => "make site" } ]
    [ true, false ].each do |engaged|
      @now = t(0)
      @err = StringIO.new
      unengage unless engaged
      stamp("UserPromptSubmit", prompt: "tidy the harbour site")
      stop("This still needs your answer: can I swap the ferry timetable over to a narrow layout?", tasks: running)
      at(2) { stamp("UserPromptSubmit", prompt: WOKEN) }
      at(9) { stop("The map page is half done.", tasks: running) }
      assert_equal 2, run_waiter
      assert_in_delta 9, minutes, 1, "due at 5, delivered when the turn ended"
      assert_includes @err.string, "ferry timetable"
      assert_includes @err.string, "AskUserQuestion"
    end
  end

  def test_a_message_of_another_session_does_not_reset_the_cap
    wakes = SupervisorWait::Wakes.new(@session)
    SupervisorWait::Wakes::CAP.times { wakes.record(@now) }
    lock = SupervisorWait.lock(@session)
    run_waiter("UserPromptSubmit", prompt: "Another Claude session sent a message: hi")
    assert wakes.capped?(@now)
  ensure
    lock&.close
  end

  def test_the_reminder_reaches_stderr_as_one_line_and_never_the_log
    wait_on_user
    assert_equal 2, run_waiter
    assert_equal 1, @err.string.lines.size
    assert_includes @err.string, "AskUserQuestion"
    assert_includes @err.string, "bin/reindex"
    assert_includes decisions, "reminded"
    Dir.glob(File.join(@home, "**", "*"), File::FNM_DOTMATCH).select { |file| File.file?(file) && !file.end_with?("/waiting.json") }.each do |file|
      refute_includes File.read(file), "reindex", file
    end
  end

  def test_a_later_return_time_is_kept_by_an_idle_session
    unengage
    stamp("UserPromptSubmit", prompt: "I'll report back in 9 hours")
    stop("Sounds good, I'll wait.")
    times = leave_idle
    [ 540, 600, 720 ].zip(times) { |want, got| assert_in_delta want, got, 3 }
  end

  def test_an_answer_ends_a_wait_only_waiter
    unengage
    wait_on_user
    at(10) { stamp("UserPromptSubmit", prompt: "it printed ok") }
    at(12) { stop("Done, the index is fresh.") }
    assert_equal 0, run_waiter
    assert_equal "done", decisions.last
    assert_in_delta 12, minutes, 1
    assert_empty @err.string
  end

  def test_a_wait_only_waiter_lives_through_a_turn_that_ends_in_a_new_wait
    unengage
    wait_on_user
    at(10) { stamp("UserPromptSubmit", prompt: "it printed ok") }
    at(20) { stop("Now restart the server and tell me what the log says.") }
    assert_equal 2, run_waiter
    assert_in_delta 50, minutes, 1
    assert_includes @err.string, "restart the server"
  end

  def test_a_finished_turn_arms_nothing_in_a_session_pulse_never_engaged
    unengage
    stamp("UserPromptSubmit", prompt: "go")
    stop("Done. All tests pass.")
    %w[UserPromptSubmit Stop].each { |name| assert_equal 0, run_waiter(name, prompt: "go") }
    refute log_exists?
  end

  def test_pulse_off_stops_a_wait_only_waiter_and_clears_the_wait
    unengage
    wait_on_user
    at(10) { pulse("opted_out" => true) }
    assert_equal 0, run_waiter
    assert_equal "off", decisions.last
    refute File.exist?(SupervisorWaiting.path(@session))
    wait_on_user
    refute File.exist?(SupervisorWaiting.path(@session)), "nothing is recorded while off"
  end

  def test_a_wait_only_waiter_looks_at_the_wait_and_scanner_alerts_only
    unengage
    agent("a1", 0)
    wait_on_user
    assert_equal 2, run_waiter
    refute_includes @err.string, "stall"
    @err = StringIO.new
    scan_alert("x") # the scanner sends no email while this waiter has the lock
    assert_equal 2, run_waiter
    assert_includes @err.string, "proj x"
  end

  def test_still_running_starts_over_and_done_ends_it
    unengage
    wait_on_user
    times = leave_idle do |count|
      stamp("PreToolUse", tool_name: "AskUserQuestion", tool_use_id: "q")
      advance(600)
      stamp("PostToolUse", tool_name: "AskUserQuestion", tool_use_id: "q",
                           tool_response: { "answers" => { "Done?" => count == 1 ? "Still running" : "Done" } })
    end
    assert_equal 2, times.size
    assert_in_delta 70, times.last, 2
  end

  def test_nothing_wakes_the_session_while_a_question_is_open
    agent("a1", 0)
    stamp("PreToolUse", tool_name: "AskUserQuestion", tool_use_id: "q")
    at(100) { stamp("PostToolUse", tool_name: "AskUserQuestion", tool_use_id: "q", tool_response: { "answers" => { "q" => "yes" } }) }
    assert_equal 2, run_waiter
    assert_in_delta 100, minutes, 1
  end

  def test_a_main_agent_at_work_or_at_a_permission_prompt_holds_the_reminder
    wait_on_user
    at(20) { stamp("PreToolUse", tool_name: "Bash", tool_use_id: "b") }
    at(50) { stop(ASK, active: true) }
    assert_equal 2, run_waiter
    assert_in_delta 80, minutes, 1, "a turn that went on starts the wait at its own end"
    assert_includes log_rows.map { |row| row["reason"] }, "turn_open"
  end

  def test_away_mode_holds_the_reminder
    state.update({ "availability" => "away" })
    unengage
    wait_on_user
    at(90) { state.update({ "availability" => "active" }) }
    assert_equal 2, run_waiter
    assert_in_delta 90, minutes, 1
    assert_equal 1, log_rows.count { |row| row["reason"] == "away" }, "logged once"
  end

  def test_an_approval_watcher_holds_the_reminder
    wait_on_user
    stamp("UserPromptSubmit", prompt: WOKEN)
    stop("ok", active: true, tasks: [ { "type" => "shell", "command" => "ruby approval_console.rb record r1" } ])
    at(100) do
      stamp("UserPromptSubmit", prompt: WOKEN)
      stop("ok", active: true)
    end
    assert_equal 2, run_waiter
    assert_in_delta 100, minutes, 1
  end

  def test_the_reminder_waits_for_the_wake_cap
    wait_on_user
    wakes = SupervisorWait::Wakes.new(@session)
    at(29) { SupervisorWait::Wakes::CAP.times { wakes.record(@now) } }
    assert_equal 2, run_waiter
    assert_includes decisions, "capped"
    assert_in_delta 89, minutes, 1
    assert_equal 1, reminders.size
  end

  def test_a_wait_keeps_an_engaged_session_from_suspending
    wait_on_user
    seen = nil
    at(29) { seen = decisions.dup }
    run_waiter
    refute_includes seen, "suspend"
    assert_operator seen.count("sleep"), :>=, 3
  end

  def test_a_suspended_session_resumes_for_a_wait
    run_waiter
    assert_equal "suspend", decisions.last
    wait_on_user
    assert_equal 2, run_waiter
    assert_equal 1, reminders.size
  end

  def test_the_text_goes_when_the_session_does
    { "orphaned" => -> { @owner.alive = false }, "stale_session" => -> { @owner.session = "s2" } }.each do |reason, change|
      @owner.alive = true
      wait_on_user
      at(minutes + 3, &change)
      assert_equal 0, run_waiter
      assert_equal reason, decisions.last
      refute File.exist?(SupervisorWaiting.path(@session)), reason
    end
  end

  def test_a_starting_waiter_removes_week_old_files_of_other_sessions
    old, recent = %w[old recent].map { |id| SupervisorWaiting.path(id) }
    [ old, recent ].each do |file|
      FileUtils.mkdir_p(File.dirname(file))
      File.write(file, "{}")
    end
    File.utime(@now - 8 * 86_400, @now - 8 * 86_400, old)
    File.utime(@now - 86_400, @now - 86_400, recent)
    run_waiter
    assert_equal [ false, true ], [ old, recent ].map { |file| File.exist?(file) }
  end

  # --- the judge for a wait, through the real SupervisorJudge ---

  def judge_config(text)
    FileUtils.mkdir_p(File.join(@home, ".claude", "cf"))
    File.write(SupervisorJudge.config_path, text)
  end

  def pass_waiting_eval
    question = SupervisorJudge::WAITING
    FileUtils.mkdir_p(SupervisorJudge.state_dir)
    File.write(SupervisorJudge::Eval.record_path(question), JSON.generate(passed: true, contract: SupervisorJudge.contract(question)))
  end

  # Replaces the one method that would reach the network's caller.
  def with_judge(answer, enabled: true)
    asked = []
    shipped = SupervisorJudge.send(:remove_const, :ENABLED)
    SupervisorJudge.const_set(:ENABLED, enabled)
    real = SupervisorJudge.instance_method(:decide)
    SupervisorJudge.send(:remove_method, :decide)
    SupervisorJudge.define_method(:decide) do |question:, context:, **|
      asked << [ question.id, context ]
      answer
    end
    yield asked
  ensure
    SupervisorJudge.send(:remove_method, :decide)
    SupervisorJudge.define_method(:decide, real)
    SupervisorJudge.send(:remove_const, :ENABLED)
    SupervisorJudge.const_set(:ENABLED, shipped)
  end

  def test_as_shipped_the_judge_is_not_asked_and_no_text_is_kept_for_it
    pass_waiting_eval
    with_judge(false, enabled: SupervisorJudge::ENABLED) do |asked|
      stamp("UserPromptSubmit", prompt: "how do I reindex?")
      stop("Is that the index you meant?")
      refute_includes File.read(File.join(dir, "waiting.json")), "reindex"
      assert_equal 0, run_waiter
      assert_empty asked
    end
  end

  def test_the_judge_is_asked_only_with_its_setting_its_eval_and_the_project_switch
    on = "judge_waiting: on\n"
    unsure = "Is that the index you meant?"
    project_off = "#{on}projects: { '#{@project}': { judge: off } }\n"
    [ [ nil, true, 1 ], [ nil, false, 0 ], [ "judge_waiting: off\n", true, 0 ], [ on, false, 0 ], [ project_off, true, 0 ], [ "#{on}judge: off\n", true, 0 ], [ on, true, 1 ] ].each do |config, passed, calls|
      FileUtils.rm_rf([ SupervisorJudge.config_path, SupervisorJudge.state_dir, dir ])
      judge_config(config) if config
      pass_waiting_eval if passed
      with_judge(false) do |asked|
        stamp("UserPromptSubmit", prompt: "how do I reindex?")
        stop(unsure)
        assert_equal 0, run_waiter, config.inspect
        assert_equal calls, asked.size, config.inspect
        assert_equal [ "waiting", [ "user: how do I reindex?", "assistant: #{unsure}" ] ], asked.first if calls == 1
      end
    end
  end

  def test_a_switch_turned_off_while_the_waiter_sleeps_is_seen
    pass_waiting_eval
    stamp("UserPromptSubmit", prompt: "how do I reindex?")
    stop("Is that the index you meant?")
    at(10) { judge_config("judge_waiting: off\n") }
    with_judge(false) do |asked|
      assert_equal 0, run_waiter
      assert_empty asked
    end
  end

  # --- the real process ---

  def test_the_owner_marker_follows_the_session_the_host_runs_now
    owner = SupervisorWait::Owner.new(pid: Process.pid)
    owner.claim("s1")
    assert owner.current?("s1")
    SupervisorWait::Owner.new(pid: Process.pid).claim("s2")
    refute owner.current?("s1")
    assert owner.alive?
    gone = Process.wait(spawn("true"))
    refute SupervisorWait::Owner.new(pid: gone).alive?
  end

  def test_the_hook_process_exits_zero_on_bad_input
    [ "", "[]", "{", JSON.generate(hook_event_name: "Stop", session_id: "../x", cwd: @project) ].each do |input|
      out, status = Open3.capture2e({ "HOME" => @home }, RbConfig.ruby, SCRIPT, stdin_data: input)
      assert_equal [ "", 0 ], [ out, status.exitstatus ], input
    end
  end

  # As the host runs them: the stamp hook as a process, then the waiter.
  def test_the_hook_processes_remind_a_session_pulse_never_engaged
    unengage
    stop_event = JSON.generate(hook_event_name: "Stop", session_id: @session, cwd: @project, background_tasks: [], last_assistant_message: ASK)
    env = { "HOME" => @home, "CF_STATE_HOME" => nil }.merge(ATTENDED)
    out, status = Open3.capture2e(env, RbConfig.ruby, File.expand_path("../scripts/pulse_stamp.rb", __dir__), stdin_data: stop_event)
    assert_equal [ "", true ], [ out, status.success? ]
    file = SupervisorWaiting.path(@session)
    data = JSON.parse(File.read(file))
    data["wait"].merge!("since" => (Time.now - 1900).utc.iso8601, "last_at" => (Time.now - 1900).utc.iso8601)
    File.write(file, JSON.generate(data))
    out, err, status = Open3.capture3(env, RbConfig.ruby, SCRIPT, stdin_data: stop_event)
    assert_equal [ "", 2 ], [ out, status.exitstatus ]
    assert_match(/\A\[cf\] supervisor: this session has waited on the user for 31 min\..*bin\/reindex.*\n\z/, err)
  end

  # A real wait here: the settle pause of a live hook process.
  def test_the_hook_process_wakes_with_exit_2_and_stderr
    now = Time.now.utc
    pulse("engaged_at" => now.iso8601, "agents" => { "a1" => { "last_tool_at" => (now - 3600).iso8601 } })
    event = JSON.generate(hook_event_name: "Stop", session_id: @session, cwd: @project)
    out, err, status = Open3.capture3({ "HOME" => @home }.merge(ATTENDED), RbConfig.ruby, SCRIPT, stdin_data: event)
    assert_equal [ "", 2 ], [ out, status.exitstatus ]
    assert_includes err, "stall a1"
  end
end
