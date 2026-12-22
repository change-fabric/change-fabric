# frozen_string_literal: true

require "minitest/autorun"
require_relative "../scripts/supervisor_core"
require_relative "support/triage_fakes"

class SupervisorCoreTest < Minitest::Test
  NOW = Time.utc(2030, 1, 1, 12)
  IDLE = { "session" => "s1", "open_subagents" => [], "workflow_active" => false, "background_tasks" => 0,
           "session_crons" => 0, "pending_events" => 0 }.freeze

  def core = SupervisorCore

  def ago(seconds) = (NOW - seconds).iso8601

  def busy(quiet_s = 0, extra = {})
    IDLE.merge("open_subagents" => [ { "id" => "a1" } ],
               "agents" => { "a1" => { "last_tool_at" => ago(quiet_s), "tool_in_flight" => false } }).merge(extra)
  end

  # Runs each facts hash through tick, persisting state as JSON like a caller.
  def run_ticks(list)
    state = nil
    list.map do |facts|
      core.tick(state, facts, NOW).tap { |out| state = JSON.parse(JSON.generate(out[:state])) }
    end
  end

  def actions(list) = run_ticks(list).map { |out| out[:action] }

  def report(done, total: 10, states: [])
    { "groups" => [ { "group" => "epic/x", "name" => "x", "done" => done, "total" => total } ],
      "units" => states.map { |state| { "group" => "epic/x", "state" => state } } }
  end

  def test_a_wait_for_the_user_keeps_the_session_armed_without_moving_the_backoff
    waiting = IDLE.merge("waiting_on_user" => true)
    assert_equal [ :sleep ] * 6, actions([ waiting ] * 6)
    assert_equal :suspend, actions([ waiting ] * 3 + [ IDLE ] * 3).last
    assert_equal [ 300, 600, 1200 ], run_ticks([ IDLE, waiting, waiting ]).map { |out| out[:delay] }
  end

  # --- schedule and suspend ---------------------------------------------------

  def test_schedule_backs_off_to_a_55_minute_cap
    assert_equal [ 300, 600, 1200, 2400, 3300, 3300, 3300 ], (0..6).map { |step| core.next_delay(step) }
  end

  def test_empty_needs_every_kind_of_work_absent
    assert core.empty?(IDLE)
    assert core.empty?({})
    { "open_subagents" => [ { "id" => "a" } ], "workflow_active" => true, "background_tasks" => 1, "session_crons" => 1,
      "pending_events" => 1, "errors" => [ { "kind" => "unreadable" } ] }.each do |key, value|
      refute core.empty?(IDLE.merge(key => value)), key
      refute core.empty?({ key.to_sym => value }), "#{key} as a symbol"
    end
    refute core.empty?(nil), "unreadable facts are not empty"
  end

  def test_steady_work_backs_off_silently_and_never_suspends
    out = run_ticks([ busy ] * 7)
    assert_equal [ 300, 600, 1200, 2400, 3300, 3300, 3300 ], out.map { |o| o[:delay] }
    assert_equal [ :sleep ], out.map { |o| o[:action] }.uniq
    assert_empty out.filter_map { |o| o[:line] }
  end

  def test_tool_activity_is_not_a_change_but_new_work_is
    out = run_ticks([ busy(60), busy(30), busy(0), busy(0, "session_crons" => 1) ])
    assert_equal [ 300, 600, 1200, 300 ], out.map { |o| o[:delay] }
  end

  def test_third_consecutive_empty_check_suspends
    out = run_ticks([ IDLE ] * 3)
    assert_equal %i[sleep sleep suspend], out.map { |o| o[:action] }
    assert_nil out.last[:delay]
    assert_nil out.last[:line]
    assert_equal NOW.iso8601, out.last[:state]["suspended_at"]
  end

  def test_work_restarts_the_empty_count
    assert_equal %i[sleep sleep sleep sleep sleep suspend], actions([ IDLE, IDLE, busy, IDLE, IDLE, IDLE ])
  end

  def test_rearm_starts_over_without_repeating_what_was_said
    facts = busy(0, "errors" => [ { "kind" => "ci", "subject" => "main" } ])
    said = run_ticks([ facts, facts ]).last[:state].merge("empty" => 3, "suspended_at" => NOW.iso8601)
    out = core.tick(core.rearm(said), facts, NOW)
    assert_equal [ :sleep, 300, 0 ], [ out[:action], out[:delay], out[:state]["empty"] ]
    refute out[:state].key?("suspended_at")
  end

  # --- what a tick says -------------------------------------------------------

  def test_stall_alerts_once_per_episode
    out = run_ticks([ busy(899), busy(900), busy(900), busy(1000), busy(1000) ])
    assert_equal %i[sleep alert sleep alert sleep], out.map { |o| o[:action] }
    assert_equal "[cf] supervisor: stall a1 quiet 15m", out[1][:line]
    assert_equal 300, out[1][:delay]
  end

  def test_a_resolved_problem_that_returns_alerts_again
    bad = busy(0, "errors" => [ { "kind" => "ci", "subject" => "main" } ])
    assert_equal %i[alert sleep alert], actions([ bad, busy, bad ])
  end

  # Its hung call is the scanner's to report; here it only keeps the waiter on.
  def test_a_main_call_in_flight_is_work_and_never_an_alert
    idle = { "main" => { "last_tool_at" => ago(2700), "tool_in_flight" => false } }
    hung = { "main" => { "last_tool_at" => ago(2700), "tool_in_flight" => true } }
    waiting = hung.merge("a1" => { "last_tool_at" => ago(0) })
    got = [ idle, waiting, hung ].map { |agents| core.tick({}, IDLE.merge("agents" => agents), NOW)[:action] }
    assert_equal %i[sleep sleep sleep], got
    assert core.empty?(IDLE.merge("agents" => idle))
    refute core.empty?(IDLE.merge("agents" => hung))
    assert core.empty?(IDLE.merge("agents" => { "main" => 3 }))
  end

  def test_a_parent_waits_on_a_nested_agent_that_still_works
    parent = { "last_tool_at" => ago(2700), "tool_in_flight" => true, "spawning" => true }
    child = ->(quiet) { { "p" => parent, "c" => { "last_tool_at" => ago(quiet) } } }
    assert core.waits_on_agent?("p", child.call(60), NOW)
    assert core.waits_on_agent?("p", child.call(900), NOW), "the stalled child is named, not its parent"
    assert_match(/\A\[cf\] supervisor: stall c quiet 15m\z/, core.tick({}, IDLE.merge("agents" => child.call(900)), NOW)[:line])
    refute core.waits_on_agent?("p", { "p" => parent, "q" => parent }, NOW), "two that wait on nobody are both named"
    refute core.waits_on_agent?("p", { "p" => parent, "main" => { "last_tool_at" => ago(0) }, "x" => 3 }, NOW)
    refute core.waits_on_agent?("c", child.call(60), NOW)
    assert_equal :sleep, core.tick({}, IDLE.merge("agents" => child.call(60)), NOW)[:action]
  end

  def test_unreadable_input_alerts_once_and_never_suspends
    assert_equal %i[alert sleep sleep sleep], actions([ nil ] * 4)
    broken = core.tick({}, busy(0, "agents" => { "a1" => { "last_tool_at" => "soon" } }), NOW)
    assert_equal "[cf] supervisor: unreadable agent a1", broken[:line]
  end

  def test_an_alert_is_one_short_line
    errors = (1..5).map { |n| { "kind" => "ci", "subject" => "job#{n}\nx#{'y' * 100}" } }
    line = core.tick({}, busy(0, "errors" => errors), NOW)[:line]
    refute_includes line, "\n"
    assert_operator line.length, :<, 260
    assert line.end_with?("(+2 more)")
  end

  # --- stall rule -------------------------------------------------------------

  def test_stall_limits
    [ [ 899, false, false ], [ 900, false, true ], [ 2699, true, false ], [ 2700, true, true ] ].each do |quiet, in_flight, want|
      agent = { "last_tool_at" => ago(quiet), "tool_in_flight" => in_flight }
      assert_equal want, core.stalled?(agent, NOW), agent.inspect
    end
    assert core.stalled?({ "started_at" => ago(900) }, NOW), "no tool yet: measured from the start"
    [ {}, nil, { "last_tool_at" => "soon" } ].each { |bad| assert_raises(core::Unreadable) { core.stalled?(bad, NOW) } }
  end

  # --- alert identity ---------------------------------------------------------

  def test_alert_key_is_stable_and_specific
    key = core.alert_key("s", "stall", "a")
    assert_equal Digest::SHA256.hexdigest("s|stall|a"), key
    others = [ core.alert_key("t", "stall", "a"), core.alert_key("s", "ci", "a"), core.alert_key("s", "stall", "b") ]
    assert_equal 4, [ key, *others ].uniq.size
  end

  def test_unacked_alert_repeats_on_the_backoff
    entry = nil
    clock = NOW
    [ 300, 600, 1200, 2400, 3300, 3300 ].each do |gap|
      assert core.alert_due?(entry, clock)
      entry = JSON.parse(JSON.generate(core.alert_sent(entry, clock)))
      refute core.alert_due?(entry, clock + gap - 1), gap
      clock += gap
    end
    assert_equal NOW.iso8601, entry["first_seen"]
  end

  def test_ack_silences_until_the_alert_resolves_and_recurs
    acked = core.alert_acked(core.alert_sent(nil, NOW), NOW)
    refute core.alert_due?(acked, NOW + 86_400)
    resolved = core.alert_resolved(acked, NOW + 60)
    assert core.alert_due?(resolved, NOW + 61)
    again = core.alert_sent(resolved, NOW + 61)
    assert_equal [ (NOW + 61).iso8601, 0, nil, nil ], again.values_at("first_seen", "step", "acked_at", "resolved_at")
  end

  # --- bands ------------------------------------------------------------------

  def test_band_edges
    got = [ 33, 34, 79, 80 ].map { |done| core.bands(report(done, total: 100)).dig("epic/x", "band") }
    assert_equal %w[red yellow yellow green], got
    assert_equal "red", core.bands(report(9, states: %w[done escalated])).dig("epic/x", "band")
    assert_empty core.bands(report(0, total: 0))
  end

  def test_band_change_reports_only_real_moves
    yellow = report(5)
    assert_empty core.band_change(nil, yellow)
    assert_empty core.band_change(yellow, report(6))
    assert_empty core.band_change(yellow, nil)
    assert_empty core.band_change(yellow, report(0, states: %w[unknown])), "an outage is not a move"
    want = [ { "group" => "epic/x", "name" => "x", "from" => "yellow", "to" => "green" } ]
    assert_equal want, core.band_change(yellow, report(8))
    assert_equal want, core.band_change(core.bands(yellow), report(8))
  end

  def test_tick_speaks_on_a_band_move_even_across_a_failed_read
    out = run_ticks([ report(5), nil, report(8), report(8) ].map { |row| busy(0, "report" => row) })
    assert_equal %i[sleep sleep alert sleep], out.map { |o| o[:action] }
    assert_equal "[cf] supervisor: x yellow to green", out[2][:line]
  end

  def test_bands_read_the_report_the_real_builder_makes
    built = TriageFakes.build("conflict")
    assert_includes built["units"].map { |unit| unit["state"] }, "escalated"
    assert_equal [ "red" ], core.bands(built).values.map { |row| row["band"] }.uniq
  end
end
