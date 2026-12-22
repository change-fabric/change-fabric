# frozen_string_literal: true

require_relative "pulse_helper"
require_relative "../scripts/pulse_stamp"
require_relative "../scripts/supervisor_wait"

# The hook inputs the supervisor builds against, and what the stamp hook makes
# of them. Shapes recorded on Claude Code 2.1.354. Files named synthetic_* were
# written by hand from the same measurements, not captured.
class SupervisorFixturesTest < Minitest::Test
  include PulseHome

  FIXTURES = File.expand_path("fixtures/supervisor", __dir__)
  AGENT = "a60254d4663e78ffd"

  def setup
    super
    @prev_state = ENV.delete("CF_STATE_HOME")
    state.update({ "mode" => "merge-ready" })
  end

  def teardown
    ENV["CF_STATE_HOME"] = @prev_state
    super
  end

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURES, "#{name}.json")))
  end

  def state = CfState.new(host: "claude", project: @home, session_id: @session, root: CfState.root(home: @home), home: @home)

  def stamp(name, minute = 0, **extra)
    event = fixture(name).merge("session_id" => @session, "cwd" => @home).merge(extra.transform_keys(&:to_s))
    PulseStamp.new(event, home: @home, now: t(minute), bin: @home).call
    state.pulse
  end

  def open_ids = state.pulse["open_subagents"].map { |agent| agent["id"] }

  def test_stop_input_lists_background_tasks_and_session_crons
    stop = fixture("stop_busy")

    assert_equal "Stop", stop["hook_event_name"]
    assert_includes [ true, false ], stop["stop_hook_active"]
    assert_equal(%w[shell subagent], stop["background_tasks"].map { |t| t["type"] })
    assert(stop["background_tasks"].all? { |t| t["id"] && t["status"] == "running" })
    assert_equal %w[id next_fire_at prompt recurring schedule], stop["session_crons"].first.keys.sort
    assert_kind_of Float, stop["session_crons"].first["next_fire_at"], "epoch milliseconds"
  end

  def test_subagent_events_carry_agent_id_and_main_thread_stop_does_not
    start = fixture("subagent_start")
    tool = fixture("post_tool_use_subagent")

    assert_equal start["agent_id"], tool["agent_id"]
    assert_kind_of Integer, tool["duration_ms"]
    refute fixture("stop_busy").key?("agent_id")
  end

  def test_internal_agents_stop_with_an_empty_type
    assert_equal "general-purpose", fixture("subagent_stop")["agent_type"]
    assert_equal "", fixture("subagent_stop_internal")["agent_type"]
  end

  def test_a_wake_arrives_as_a_user_prompt_submit
    prompt = fixture("user_prompt_submit_rewake")["prompt"]

    assert prompt.start_with?("<task-notification>")
    assert_includes prompt, "Stop hook feedback"
  end

  def test_fixtures_hold_no_local_paths
    Dir[File.join(FIXTURES, "*.json")].each do |path|
      refute_match(%r{/Users/|/private/tmp|claude-501}, File.read(path), File.basename(path))
    end
  end

  # --- what the stamp hook records from them ---

  def test_stop_counts_tasks_and_crons_and_a_later_stop_clears_them
    record = stamp("stop_busy")
    assert_equal [ 2, 1, t(0).iso8601 ], record.values_at("background_tasks", "session_crons", "counts_at")
    record = stamp("synthetic_stop_after_wake", 4)
    assert_equal [ 0, 0, t(4).iso8601 ], record.values_at("background_tasks", "session_crons", "counts_at")
  end

  def test_unknown_task_entries_count_as_work_and_break_nothing
    assert_equal [ 2, 1 ], stamp("synthetic_stop_unknown_entries").values_at("background_tasks", "session_crons")
  end

  def test_a_stopping_subagent_is_not_counted_as_open_work
    stamp("subagent_start")
    assert_equal [ AGENT ], open_ids
    assert_equal 1, stamp("subagent_stop", 1)["background_tasks"], "the shell stays, the stopping agent does not"
    assert_empty open_ids
    refute state.pulse["agents"].key?(AGENT)
  end

  def test_an_internal_agent_never_closes_a_tracked_one
    stamp("subagent_start")
    stamp("synthetic_pre_tool_use_main")
    stamp("subagent_stop_internal", 1)
    stamp("subagent_stop_internal", 1, agent_id: AGENT)
    stamp("subagent_stop_internal", 1, agent_id: "")
    assert_equal [ AGENT ], open_ids
    assert_equal [ AGENT, "main" ], state.pulse["agents"].keys.sort
  end

  def test_an_internal_agent_that_used_a_tool_leaves_no_entry_to_stall
    stamp("post_tool_use_subagent", agent_id: "acc10d6c4c6313507")
    stamp("subagent_stop_internal", 1)
    assert_empty state.pulse["agents"]
  end

  def test_tool_events_are_told_apart_by_agent_id
    stamp("synthetic_pre_tool_use_main")
    record = stamp("synthetic_pre_tool_use_subagent")
    assert_equal [ AGENT, "main" ], record["agents"].keys.sort
    record = stamp("post_tool_use_subagent", 1)
    assert_equal [ false, true ], [ AGENT, "main" ].map { |id| record["agents"][id]["tool_in_flight"] }
  end

  # --- which of them the waiter treats as the user ---

  def test_only_a_typed_prompt_resets_the_wake_cap
    wakes = SupervisorWait::Wakes.new(@session)
    SupervisorWait::Wakes::CAP.times { wakes.record(t(0)) }
    %w[user_prompt_submit_rewake synthetic_stop_after_wake synthetic_post_tool_use_agent_launch synthetic_user_prompt_submit].each do |name|
      event = fixture(name).merge("session_id" => @session, "cwd" => @home)
      SupervisorWait.new(event, sleeper: ->(_) { }, owner: SupervisorWait::Owner.new(pid: Process.pid),
                                env: { "CLAUDE_CODE_ENTRYPOINT" => "cli", "CLAUDE_CODE_SESSION_ATTENDED" => "1" }).run
      assert_equal name != "synthetic_user_prompt_submit", wakes.capped?(t(0)), name
    end
  end
end
