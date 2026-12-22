# frozen_string_literal: true

require_relative "pulse_helper"
require "open3"
require "rbconfig"
require_relative "../scripts/pulse_stamp"
require_relative "../scripts/cf_project_identity"
require_relative "../scripts/native_hook_install"
require_relative "../scripts/pulse_scope"

# With activated: false (the constructor default here) it must never
# print a dispatch line, arm a watcher or write an engaged cursor.
class PulseStampTest < Minitest::Test
  include PulseHome

  def setup
    super
    @project = File.join(@home, "proj")
    FileUtils.mkdir_p(@project)
    @bin = File.join(@home, "bin")
    FileUtils.mkdir_p(@bin)
    state.update({ "mode" => "merge-ready" })
  end

  def state = CfState.new(host: "claude", project: @project, session_id: @session, root: CfState.root(home: @home), home: @home)

  def stamp(name, at: 0, activated: false, **extra)
    event = { "hook_event_name" => name, "session_id" => @session, "cwd" => @project }.merge(extra.transform_keys(&:to_s))
    PulseStamp.new(event, home: @home, now: t(at), activated: activated, bin: @bin).call
  end

  def install_parts(except: nil)
    (Pulse::READY_PARTS - [ except ].compact).each do |part|
      path = PulseStamp.installed_path(part, bin: @bin, home: @home)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "")
    end
  end

  def workflow_event(plan = nil) = { tool_name: "Workflow", tool_input: { script: plan ? "#{plan}/workflow.js" : "x" } }

  def make_plan
    plan = File.join(@home, ".claude", "cf", "plans", "area", "slug")
    FileUtils.mkdir_p(plan)
    File.write(File.join(plan, "goal.md"), "Goal.\n")
    plan
  end

  def test_short_session_is_silent_and_detects_nothing
    5.times { |i| assert_nil stamp("PostToolUse", at: i, tool_name: "Bash", tool_input: { command: "ls" }) }
    assert_nil state.pulse["detected_trigger"]
    assert state.pulse["last_activity"]
    assert_equal CfProjectIdentity.for(@project).id, state.pulse["project_id"]
  end

  # --- the turn left to the user (SupervisorWaiting has the rules) ---

  def leave_to_user(at: 0)
    stamp("UserPromptSubmit", at: at, prompt: "a private remark")
    stamp("Stop", at: at + 1, last_assistant_message: "Restart the router and tell me what the lamp shows.", background_tasks: [], session_crons: [])
  end

  def test_the_hooks_record_a_wait_apart_from_the_session_record
    leave_to_user
    file = SupervisorWaiting.path(@session)
    assert SupervisorWaiting.new(@session).active?
    assert_equal 0o600, File.stat(file).mode & 0o777
    refute_includes File.read(file), "private remark"
    refute_match(/router|remark/, JSON.generate(state.pulse))
    stamp("UserPromptSubmit", at: 5, prompt: "it is green")
    refute SupervisorWaiting.new(@session).active?
    refute_includes File.read(file), "router"
  end

  def test_no_wait_is_recorded_while_off_or_without_a_session_record
    state.update_pulse { |pulse| pulse["opted_out"] = true }
    leave_to_user
    @session = "unknown"
    leave_to_user
    assert_empty Dir.glob(File.join(@home, ".claude", "cf", "pulse", "*", "waiting.json"))
  end

  def test_the_off_command_removes_the_wait
    leave_to_user
    script = File.expand_path("../scripts/pulse_stamp.rb", __dir__)
    out, status = Open3.capture2e({ "HOME" => @home, "CF_STATE_HOME" => nil }, RbConfig.ruby, script, "off", "--session", @session, "--project", @project)
    assert status.success?, out
    refute File.exist?(SupervisorWaiting.path(@session))
  end

  def test_the_hook_process_records_a_wait_and_prints_nothing
    script = File.expand_path("../scripts/pulse_stamp.rb", __dir__)
    event = { hook_event_name: "Stop", session_id: @session, cwd: @project, stop_hook_active: false, background_tasks: [], session_crons: [],
              last_assistant_message: "Restart the router and tell me what the lamp shows." }
    out, status = Open3.capture2e({ "HOME" => @home, "CF_STATE_HOME" => nil }, RbConfig.ruby, script, stdin_data: JSON.generate(event))
    assert_equal [ "", true ], [ out, status.success? ]
    assert SupervisorWaiting.new(@session).active?
  end

  def test_workflow_start_records_the_trigger_and_plan_path_without_dispatch
    plan = make_plan
    assert_nil stamp("PostToolUse", **workflow_event(plan))
    assert_equal "workflow", state.pulse.dig("detected_trigger", "trigger")
    assert_equal plan, state.pulse["plan_path"]
    refute state.pulse["engaged_at"]
    refute state.pulse["arm_requested_at"]
    assert_empty PulseStore.new(@session).cursor
  end

  def test_plan_path_is_found_under_a_plans_root_not_named_plans
    plan = File.join(@home, "notes", "roadmaps", "slug")
    FileUtils.mkdir_p(plan)
    File.write(File.join(plan, "plan.md"), "Plan.\n")
    stamp("PostToolUse", **workflow_event(plan))
    assert_equal plan, state.pulse["plan_path"]
  end

  def stalls(minutes) = PulsePrecheck.new(@session, now: t(minutes)).deadlines.map { |d| d["reason"] }

  def start_two_agents
    stamp("SubagentStart", agent_id: "a1")
    stamp("SubagentStart", agent_id: "a2")
    stamp("SubagentStop", agent_id: "a2")
  end

  def test_a_newly_started_agent_is_stamped_and_stalls_only_after_15_minutes
    start_two_agents
    assert_equal t(0).iso8601, state.pulse.dig("agents", "a1", "last_tool_at")
    assert_empty stalls(14)
    assert_equal [ "stall:a1" ], stalls(15)
  end

  def test_a_tool_call_begun_after_a_long_quiet_period_counts_as_activity
    start_two_agents
    stamp("PreToolUse", at: 100, agent_id: "a1", tool_name: "Bash", tool_use_id: "u1")
    assert_empty stalls(101)
    assert_empty stalls(144)
    assert_equal [ "stall:a1" ], stalls(145)
  end

  def test_a_finished_call_leaves_a_parallel_one_in_flight_until_it_completes
    start_two_agents
    stamp("PreToolUse", agent_id: "a1", tool_name: "Bash", tool_use_id: "u1")
    stamp("PreToolUse", agent_id: "a1", tool_name: "Read", tool_use_id: "u2")
    stamp("PostToolUse", at: 1, agent_id: "a1", tool_name: "Read", tool_use_id: "u2")
    assert_empty stalls(30)
    stamp("PostToolUse", at: 30, agent_id: "a1", tool_name: "Bash", tool_use_id: "u1")
    assert_equal false, state.pulse.dig("agents", "a1", "tool_in_flight")
    assert_equal [ "stall:a1" ], stalls(45)
  end

  # A wake cannot reach a main agent in a call, so its hung call is the scanner's.
  def test_the_main_agent_is_never_a_stall_here
    stamp("PostToolUse", **workflow_event)
    assert_empty stalls(500)
    stamp("PreToolUse", at: 1, tool_name: "Bash", tool_use_id: "u1")
    assert_empty stalls(46)
  end

  def test_a_failed_or_interrupted_call_does_not_stay_in_flight
    start_two_agents
    stamp("PreToolUse", agent_id: "a1", tool_name: "Bash", tool_use_id: "u1")
    stamp("PostToolUseFailure", at: 1, agent_id: "a1", tool_name: "Bash", tool_use_id: "u1")
    assert_equal [ "stall:a1" ], stalls(16)
    stamp("PreToolUse", at: 20, tool_name: "Bash", tool_use_id: "u2")
    stamp("UserPromptSubmit", at: 21)
    refute state.pulse.dig("agents", "main")
  end

  def test_a_call_waiting_on_the_user_is_not_a_hung_call
    stamp("PostToolUse", **workflow_event)
    stamp("PreToolUse", at: 1, tool_name: "AskUserQuestion", tool_use_id: "u1")
    assert_empty stalls(500)
  end

  def test_opting_out_drops_the_agent_stamps
    start_two_agents
    script = File.expand_path("../scripts/pulse_stamp.rb", __dir__)
    env = { "HOME" => @home, "CF_STATE_HOME" => CfState.root(home: @home) }
    _, status = Open3.capture2e(env, RbConfig.ruby, script, "off", "--session", @session, "--project", @project)
    assert status.success?
    assert_empty PulseStore.new(@session).agents
    assert_nil state.pulse["agents"]
  end

  def test_stop_clears_a_finished_workflow_and_records_background_counts
    stamp("PostToolUse", **workflow_event)
    stamp("Stop", at: 1)
    assert state.pulse["workflow_active"], "no task list, no evidence"
    stamp("Stop", at: 2, background_tasks: [ { "type" => "workflow" } ], session_crons: [ {} ])
    assert state.pulse["workflow_active"]
    assert_equal [ 1, 1 ], state.pulse.values_at("background_tasks", "session_crons")
    stamp("Stop", at: 3, background_tasks: [])
    refute state.pulse["workflow_active"]
  end

  def test_a_completed_workflow_result_clears_the_flag
    stamp("PostToolUse", **workflow_event)
    stamp("PostToolUse", at: 1, tool_response: { "status" => "completed" }, **workflow_event)
    refute state.pulse["workflow_active"]
  end

  def test_a_silent_tool_start_does_not_consume_the_arm_line
    install_parts
    stamp("SubagentStart", agent_id: "a1")
    stamp("SubagentStart", agent_id: "a2")
    assert_nil stamp("PreToolUse", at: 1, activated: true, tool_name: "Bash")
    refute state.pulse["arm_requested_at"]
    assert_includes stamp("PostToolUse", at: 2, activated: true, tool_name: "Bash"), "arm watcher"
  end

  def test_two_open_subagents_trigger_and_stop_closes_them
    stamp("SubagentStart", agent_id: "a1")
    assert_nil state.pulse["detected_trigger"]
    stamp("SubagentStart", at: 1, agent_id: "a2")
    assert_equal "agents", state.pulse.dig("detected_trigger", "trigger")
    stamp("SubagentStop", at: 2, agent_id: "a1")
    assert_equal [ "a2" ], state.pulse["open_subagents"].map { |a| a["id"] }
  end

  def test_away_with_open_work_triggers_but_idle_away_does_not
    state.update({ "availability" => "away" })
    stamp("PostToolUse", tool_name: "Bash", tool_input: {})
    assert_nil state.pulse["detected_trigger"]
    stamp("SubagentStart", at: 1, agent_id: "a1")
    assert_equal "away", state.pulse.dig("detected_trigger", "trigger")
  end

  def test_background_task_counts_as_open_work_for_away
    state.update({ "availability" => "away" })
    stamp("PostToolUse", tool_name: "Bash", tool_input: { "run_in_background" => true })
    assert_equal "away", state.pulse.dig("detected_trigger", "trigger")
  end

  def test_opt_out_stamps_nothing
    state.update_pulse { |pulse| pulse["opted_out"] = true }
    stamp("PostToolUse", **workflow_event)
    assert_nil state.pulse["last_activity"]
  end

  def test_activated_with_every_part_arms_once_then_coalesces
    install_parts
    assert_nil stamp("PostToolUse", activated: true, **workflow_event), "the hook-armed waiter gets the first minute"
    assert state.pulse["engaged_at"]
    assert_includes stamp("PostToolUse", at: 1, activated: true, tool_name: "Bash", tool_input: {}), "pulse engaged: arm watcher"
    assert state.pulse["arm_requested_at"]
    assert_nil stamp("PostToolUse", at: 3, activated: true, tool_name: "Bash", tool_input: {})
    assert_includes stamp("PostToolUse", at: 7, activated: true, tool_name: "Bash", tool_input: {}), "re-arm"
  end

  def test_a_hook_armed_waiter_means_the_model_is_never_asked
    install_parts
    lock = SupervisorWait.lock(@session)
    stamp("PostToolUse", activated: true, **workflow_event)
    assert_nil stamp("PostToolUse", at: 10, activated: true, tool_name: "Bash", tool_input: {})
  ensure
    lock&.close
  end

  def test_engaged_stamp_records_whether_work_is_active_for_the_interval
    install_parts
    stamp("PostToolUse", activated: true, **workflow_event)
    assert_equal true, PulseStore.new(@session).cursor["active"]
    state.update_pulse { |pulse| pulse.delete("workflow_active") }
    stamp("PostToolUse", at: 1, activated: true, tool_name: "Bash", tool_input: {})
    assert_equal false, PulseStore.new(@session).cursor["active"]
  end

  def test_live_watcher_suppresses_the_arm_request_and_a_dead_pid_brings_it_back
    install_parts
    beat = ->(pid) { File.write(File.join(@dir, "watcher.json"), JSON.generate(heartbeat_at: t(0).iso8601, pid: pid, interval: 60)) }
    beat.call(Process.pid)
    assert_nil stamp("PostToolUse", at: 0, activated: true, **workflow_event)
    beat.call(2**22 + 1)
    assert_includes stamp("PostToolUse", at: 1, activated: true, tool_name: "Bash", tool_input: {}), "arm watcher"
  end

  def test_due_line_follows_the_review_interval_and_activity
    install_parts
    File.write(File.join(@dir, "watcher.json"), JSON.generate(heartbeat_at: t(0).iso8601, pid: Process.pid, interval: 99_999))
    stamp("PostToolUse", at: 0, activated: true, **workflow_event)
    assert_nil stamp("PostToolUse", at: 54, activated: true, tool_name: "Bash", tool_input: {})
    assert_equal "[cf] pulse due", stamp("PostToolUse", at: 55, activated: true, tool_name: "Bash", tool_input: {})
    assert_nil stamp("PostToolUse", at: 57, activated: true, tool_name: "Bash", tool_input: {})
    PulseStore.new(@session).advance_cursor("last_pass_at" => t(60).iso8601, "empty_passes" => 1)
    assert_nil stamp("PostToolUse", at: 114, activated: true, tool_name: "Bash", tool_input: {})
    assert_equal "[cf] pulse due", stamp("PostToolUse", at: 115, activated: true, tool_name: "Bash", tool_input: {})
  end

  def test_activated_with_one_part_missing_stays_silent_and_logs_it_once
    install_parts(except: "pulse_integrity")
    2.times { |i| assert_nil stamp("PostToolUse", at: i, activated: true, **workflow_event) }
    log = File.read(File.join(@home, ".claude", "cf", "logs", "pulse.log"))
    assert_equal 1, log.lines.size
    assert_includes log, "pulse_integrity"
    refute state.pulse["engaged_at"]
  end

  def test_a_missing_skill_file_counts_as_a_missing_part
    install_parts(except: "skills/pulse/SKILL.md")
    assert_nil stamp("PostToolUse", activated: true, **workflow_event)
  end

  def test_stop_and_subagent_stop_stamp_but_never_speak
    install_parts
    assert_nil stamp("Stop", activated: true)
    stamp("PostToolUse", activated: true, **workflow_event)
    assert_nil stamp("SubagentStop", at: 400, activated: true, agent_id: "a1")
  end

  def test_unknown_events_bad_session_ids_and_malformed_input_do_not_raise
    assert_nil stamp("SessionStart")
    assert_nil PulseStamp.new({ "hook_event_name" => "Stop", "session_id" => "../x", "cwd" => @project }, home: @home).call
    assert_nil PulseStamp.new({ "hook_event_name" => "Stop", "session_id" => @session, "cwd" => "/no/such" }, home: @home).call
    assert_nil stamp("PostToolUse", tool_name: "Workflow", tool_input: "not a hash")
    assert_nil stamp("PostToolUse", tool_name: 7, tool_input: nil)
  end

  def test_opt_out_cli_sets_and_clears_the_flag_and_refuses_without_a_record
    run = lambda do |*args|
      Open3.capture2e({ "HOME" => @home, "CF_STATE_HOME" => nil }, RbConfig.ruby, File.expand_path("../scripts/pulse_stamp.rb", __dir__), *args)
    end
    out, status = run.call("off", "--session", @session, "--project", @project)
    assert status.success?, out
    assert state.pulse["opted_out"]
    run.call("on", "--session", @session, "--project", @project)
    refute state.pulse["opted_out"]
    _, status = run.call("off", "--session", "unknown", "--project", @project)
    refute status.success?
  end

  def test_dot_dot_is_not_a_session_id
    event = { "hook_event_name" => "Stop", "session_id" => "..", "cwd" => @project }
    assert_nil PulseStamp.new(event, home: @home).call
    refute File.exist?(File.join(@home, ".claude", "cf", "pulse_cursor.json"))
  end

  def test_a_session_with_no_record_is_unknown_not_seeded
    other = CfState.new(host: "claude", project: @project, session_id: "fresh", root: CfState.root(home: @home), home: @home)
    event = { "hook_event_name" => "PostToolUse", "session_id" => "fresh", "cwd" => @project }
    assert_nil PulseStamp.new(event, home: @home).call
    assert_empty other.pulse
    assert_equal({}, other.update_pulse { |pulse| pulse["x"] = 1 })
  end

  def test_pulse_scope_reads_the_recorded_plan_path
    plan = make_plan
    stamp("PostToolUse", **workflow_event(plan))
    sources = PulseScope.new(session: @session, project: @project, home: @home).resolve["sources"]
    assert_equal [ "run_goal" ], sources.map { |s| s["role"] }
  end

  def test_native_hook_install_wires_pulse_for_claude_only_and_unwires_it
    file = File.join(@home, "settings.json")
    foreign = { "hooks" => [ { "type" => "command", "command" => "echo hi" } ] }
    File.write(file, JSON.generate("hooks" => { "SubagentStop" => [ foreign ] }))
    claude = NativeHookInstall.new(path: file, host: "claude", ruby: "/ruby", bin: "/cf bin", backup: false)
    2.times { claude.wire }
    hooks = JSON.parse(File.read(file))["hooks"]
    NativeHookInstall::PULSE_EVENTS.each do |event|
      stamps = hooks.fetch(event).flat_map { |g| g["hooks"] }.select { |h| h["command"].include?("pulse_stamp.rb") }
      assert_equal 1, stamps.size, event
    end
    assert_equal foreign, hooks["SubagentStop"].first
    assert hooks["PostToolUse"].flat_map { |g| g["hooks"] }.any? { |h| h["command"].include?("cf_host_hook.rb") }
    assert_equal 2, hooks["Stop"].size, "Stop carries only the pulse stamp and the waiter for claude"
    NativeHookInstall::WAITER_EVENTS.each do |event, matcher|
      groups = hooks.fetch(event).select { |g| g["hooks"].any? { |h| h["command"].include?("supervisor_wait.rb") } }
      assert_equal 1, groups.size, event
      assert_equal [ matcher, true, SupervisorWait::TIMEOUT_S ], [ groups.first["matcher"], *groups.first["hooks"].first.values_at("asyncRewake", "timeout") ]
    end
    claude.unwire
    after = JSON.parse(File.read(file))["hooks"]
    assert_equal [ foreign ], after["SubagentStop"]
    refute_match(/pulse_stamp|supervisor_wait/, File.read(file))

    codex = File.join(@home, "codex.json")
    NativeHookInstall.new(path: codex, host: "codex", ruby: "/ruby", bin: "/cf bin").wire
    refute_match(/pulse_stamp|supervisor_wait/, File.read(codex))
    refute_includes JSON.parse(File.read(codex))["hooks"].keys, "SubagentStop"
  end

  def open_ids = state.pulse["open_subagents"].map { |agent| agent["id"] }
  def open_two = %w[a1 a2].each { |id| stamp("SubagentStart", agent_id: id) }
  def task(id, type = "subagent") = { "id" => id, "type" => type, "status" => "running" }

  def test_a_stop_with_no_agent_running_drops_agents_that_never_stopped
    open_two
    stamp("Stop", at: 1)
    assert_equal %w[a1 a2], open_ids, "no list, no evidence"
    stamp("Stop", at: 2, background_tasks: [ task("b1", "shell") ])
    assert_empty open_ids
    assert_empty state.pulse["agents"]
    assert_empty PulseStore.new(@session).agents
    assert_empty stalls(60)
  end

  def test_a_stop_keeps_every_agent_that_may_still_run
    open_two
    [ [ task("w1", "workflow") ], [ task("t1", "teammate") ], [ { "type" => "subagent" } ], [ "x" ] ].each do |tasks|
      stamp("Stop", at: 1, background_tasks: tasks)
      assert_equal %w[a1 a2], open_ids, tasks.inspect
    end
  end

  # A nested agent may be missing from the list, but it starts after its parent.
  def test_a_stop_drops_an_unlisted_agent_only_if_it_is_older_than_the_listed_ones
    install_parts
    stamp("SubagentStart", at: 0, agent_id: "dead")
    stamp("SubagentStart", at: 1, agent_id: "parent")
    stamp("SubagentStart", at: 2, agent_id: "nested")
    stamp("Stop", at: 3, background_tasks: [ task("parent") ])
    assert_equal %w[parent nested], open_ids
    refute state.pulse["agents"].key?("dead")
  end

  def test_a_started_or_resumed_session_has_no_agents_yet
    %w[startup resume].each do |source|
      open_two
      stamp("PostToolUse", **workflow_event)
      stamp("PostToolUse", tool_name: "Bash", tool_input: { run_in_background: true })
      %w[compact clear].each { |other| stamp("SessionStart", at: 1, source: other) }
      assert_equal %w[a1 a2], open_ids
      stamp("SessionStart", at: 2, source: source)
      assert_empty open_ids
      assert_empty PulseStore.new(@session).agents
      assert_equal [ nil, nil, {} ], state.pulse.values_at("workflow_active", "background_at", "agents")
    end
  end

  # A denied call gets no closing event of any kind.
  def test_a_denied_call_stops_counting_as_in_flight
    start_two_agents
    stamp("PreToolUse", agent_id: "a1", tool_name: "Bash", tool_use_id: "denied")
    stamp("PostToolUse", at: 44, agent_id: "a1", tool_name: "Read", tool_use_id: "u2")
    assert state.pulse.dig("agents", "a1", "tool_in_flight")
    stamp("PostToolUse", at: 46, agent_id: "a1", tool_name: "Read", tool_use_id: "u3")
    refute state.pulse.dig("agents", "a1", "tool_in_flight")
    assert_equal [ "stall:a1" ], stalls(61) - [ "stall:a2" ]
  end

  def test_one_malformed_entry_does_not_stop_the_stamping
    open_two
    state.update_pulse do |pulse|
      pulse["agents"].merge!("bad" => { "last_tool_at" => "soon" }, "worse" => 3)
      pulse["open_subagents"] << { "id" => "bad" } << 3
      pulse["background_at"] = "soon"
      pulse["agents"]["a1"]["in_flight"] = [ "old form" ]
    end
    stamp("PostToolUse", at: 5, agent_id: "a1", tool_name: "Bash", tool_use_id: "u1")
    assert_equal %w[a1 a2], state.pulse["agents"].keys.sort
    assert_equal %w[a1 a2], open_ids
    assert_equal t(5).iso8601, state.pulse.dig("agents", "a1", "last_tool_at")
  end

  def test_an_agent_waiting_on_a_nested_agent_is_not_stalled
    start_two_agents
    stamp("PreToolUse", at: 1, agent_id: "a1", tool_name: "Agent", tool_use_id: "u1")
    stamp("PostToolUse", at: 59, agent_id: "a2", tool_name: "Bash", tool_use_id: "u2")
    assert_empty stalls(60)
    assert_equal %w[stall:a2], stalls(80), "only the nested one is named"
  end
end
