# frozen_string_literal: true

require_relative "pulse_helper"
require_relative "../scripts/pulse_precheck"

# Files and counters stay frozen while --now moves; time alone must wake it.
class PulsePrecheckTest < Minitest::Test
  include PulseHome

  def check(minutes)
    probe = PulsePrecheck.new(@session, now: t(minutes))
    probe.run.tap { |result| probe.commit(result) if result["due"] }
  end

  def frozen_child(extra = [])
    write_events({ child_id: "w1", state_digest: "d1", at: t(0).iso8601 }, *extra)
  end

  def test_nothing_known_is_not_due
    refute check(500)["due"]
  end

  def test_first_sight_then_quiet_then_stall_then_dedup
    frozen_child
    assert_includes check(1)["reasons"], "state_changed"
    refute check(5)["due"]
    assert_includes check(30)["reasons"], "stall:w1"
    refute check(31)["due"]
  end

  def test_time_alone_makes_a_pass_due_only_after_55_minutes
    frozen_child([ { child_id: "w1", state_digest: "d1", at: t(0).iso8601, done: true } ])
    check(0)
    refute check(54)["due"]
    assert_equal [ "interval" ], check(55)["reasons"]
    refute check(65)["due"]
  end

  def test_heartbeats_do_not_spend_more_passes_than_the_old_20_minute_interval
    PulseStore.new(@session).advance_cursor("engaged_at" => t(0).iso8601, "active" => true)
    assert_equal 4, (0..239).count { |minute| check(minute)["due"] }
  end

  def test_the_interval_is_the_core_backoff
    assert_equal [ 300, 600, 1200, 2400, 3300, 3300 ], [ nil, 1, 2, 3, 4, 9 ].map { |n| PulsePrecheck.interval_s(n) }
  end

  def test_a_change_resets_the_backoff_and_time_alone_does_not
    frozen_child([ { child_id: "w1", state_digest: "d1", at: t(0).iso8601, done: true } ])
    check(0)
    store = PulseStore.new(@session)
    store.advance_cursor("empty_passes" => 3)
    assert_equal [ "interval" ], check(55)["reasons"]
    assert_equal 3, store.cursor["empty_passes"]
    File.write(File.join(@dir, "pulse_events.jsonl"), "#{JSON.generate(event: 'ci_red', at: t(56).iso8601)}\n", mode: "a")
    assert check(56)["due"]
    assert_equal 0, store.cursor["empty_passes"]
  end

  def test_an_agent_still_writing_its_transcript_is_not_stalled
    PulseStore.new(@session).write_agents("a1" => { "last_tool_at" => t(0).iso8601 })
    file = File.join(@home, ".claude", "projects", "-proj", @session, "subagents", "agent-a1.jsonl")
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "#{JSON.generate(type: 'assistant', timestamp: t(12).iso8601)}\n")
    refute check(20)["due"]
    assert_equal [ "stall:a1" ], check(27)["reasons"]
  end

  def test_an_agent_entry_with_no_readable_time_is_a_stall_not_fine
    PulseStore.new(@session).write_agents("a1" => { "last_tool_at" => nil })
    assert_equal [ "stall:a1" ], check(1)["reasons"]
  end

  def test_each_heartbeat_slot_has_its_own_fingerprint
    PulseStore.new(@session).advance_cursor("engaged_at" => t(0).iso8601, "active" => true)
    at = ->(m) { PulsePrecheck.new(@session, now: t(m)).interval_deadline["fingerprint"] }
    assert_equal [ 5, 15, 35, 75, 130 ], (5..140).select { |m| m == 5 || at.(m) != at.(m - 1) }
  end

  def test_over_budget_at_one_and_a_half_times
    File.write(File.join(@dir, "pulse_budgets.json"), JSON.generate([ { command: "suite", budget_s: 1200, started_at: t(0).iso8601 } ]))
    check(1)
    check(21)
    refute check(29)["due"]
    assert_includes check(30)["reasons"], "over_budget:suite"
    refute check(31)["due"]
  end

  def test_unconsumed_watcher_event_is_due_even_when_state_is_frozen
    frozen_child
    check(1)
    write_events({ child_id: "w1", state_digest: "d1", at: t(0).iso8601 }, { event: "ci_red", at: t(2).iso8601 })
    assert_equal [ "event:ci_red" ], check(2)["reasons"]
    refute check(3)["due"]
  end

  def test_state_change_rearms_a_reported_stall
    frozen_child
    check(1)
    assert check(30)["due"]
    write_events({ child_id: "w1", state_digest: "d1", at: t(0).iso8601 }, { child_id: "w1", state_digest: "d2", at: t(31).iso8601 })
    assert_includes check(31)["reasons"], "state_changed"
    assert_includes check(62)["reasons"], "stall:w1"
  end

  def test_pass_overrun_at_max_seconds
    File.write(File.join(@dir, "pulse_pass.json"), JSON.generate(task_id: "t9", started_at: t(0).iso8601))
    refute check(4)["due"]
    assert_includes check(5)["reasons"], "pass_overrun:t9"
  end

  def test_a_due_result_stays_due_until_committed
    frozen_child
    probe = PulsePrecheck.new(@session, now: t(30))
    assert probe.run["due"]
    assert PulsePrecheck.new(@session, now: t(31)).run["due"]
  end

  def test_stall_after_returning_to_an_earlier_state_is_reported_again
    frozen_child
    check(1)
    assert check(30)["due"]
    write_events({ child_id: "w1", state_digest: "d1", at: t(0).iso8601 }, { child_id: "w1", state_digest: "d2", at: t(31).iso8601 },
                 { child_id: "w1", state_digest: "d1", at: t(32).iso8601 })
    check(32)
    assert_includes check(63)["reasons"], "stall:w1"
  end

  def test_malformed_event_rows_are_skipped
    File.write(File.join(@dir, "pulse_events.jsonl"), "[1]\n{\"child_id\":\"w1\"}\nnot json\n")
    refute check(100)["due"]
  end

  def test_budget_only_session_gets_an_initial_pass
    File.write(File.join(@dir, "pulse_budgets.json"), JSON.generate([ { command: "suite", budget_s: 7200, started_at: t(0).iso8601 } ]))
    assert_includes check(1)["reasons"], "state_changed"
    assert_equal [ "flat_state" ], check(46)["reasons"]
  end

  def test_a_hook_engaged_run_with_no_children_or_budgets_still_gets_the_interval
    PulseStore.new(@session).advance_cursor("engaged_at" => t(0).iso8601)
    refute check(60)["due"], "no recorded active work"
    PulseStore.new(@session).advance_cursor("active" => true)
    assert_equal [ "interval" ], check(60)["reasons"]
  end
end
