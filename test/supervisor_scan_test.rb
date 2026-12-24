# frozen_string_literal: true

require_relative "pulse_helper"
require "open3"
require "rbconfig"
require_relative "../scripts/goal_links"
require_relative "../scripts/supervisor_scan"
require_relative "../scripts/pulse_stamp"

class SupervisorScanTest < Minitest::Test
  include PulseHome

  PID = 4242

  def setup
    super
    @prev_queue = ENV.fetch("CF_SUITE_LOCK_DIR", nil)
    ENV["CF_SUITE_LOCK_DIR"] = File.join(@home, "queue") # the goals' folder too
    @mails = []
    @live = [ PID ]
    @started = t(-61)
    session_file
  end

  def teardown
    ENV["CF_SUITE_LOCK_DIR"] = @prev_queue
    super
  end

  def session_file(text = nil, pid: PID, session: @session, **extra)
    dir = File.join(@home, ".claude", "sessions")
    FileUtils.mkdir_p(dir)
    data = { "pid" => pid, "sessionId" => session, "cwd" => "/work/demo", "startedAt" => t(-60).to_i * 1000 }.merge(extra.transform_keys(&:to_s))
    File.write(File.join(dir, "#{pid}.json"), text || JSON.generate(data))
  end

  def agents(map) = File.write(File.join(@dir, "pulse_agents.json"), map.is_a?(String) ? map : JSON.generate(map))

  def agent(minute, in_flight: false) = { "last_tool_at" => t(minute).iso8601, "in_flight" => [], "tool_in_flight" => in_flight }

  # The last tool result lands just after the hook's stamp, as in a real run.
  def transcript(minute, id: "a1", text: "PRIVATE TEXT")
    path = File.join(@home, ".claude", "projects", "-work-demo", @session, "subagents", "agent-#{id}.jsonl")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "#{JSON.generate("type" => "user", "timestamp" => (t(minute) + 2).iso8601(3), "message" => { "content" => text })}\n")
  end

  # As launchd runs it: the scan before was five minutes ago, or `gap` minutes.
  def scan(minute, gap: 5, **)
    lock = File.join(SupervisorAlerts.root, "scan.lock")
    File.utime(t(minute - gap), t(minute - gap), lock) if File.exist?(lock)
    notify = ->(entry, **) { @mails << entry.slice("session", "kind", "subject") && "sent" }
    SupervisorScan.new(now: t(minute), notify: @notify || notify, alive: ->(pid) { @live.include?(pid) }, started_at: ->(_) { @started }, goal_sync: @goal_sync || -> { }, goals_max: 30, **).run
  end

  def stall(at: 0)
    agents("a1" => agent(at))
    transcript(at)
  end

  def lines = File.file?(SupervisorAlerts.alert_file(@session)) ? File.readlines(SupervisorAlerts.alert_file(@session)).map { |l| JSON.parse(l) } : []
  def entries = JSON.parse(File.read(File.join(SupervisorAlerts.root, "alerts.json")))
  def ack(minute) = SupervisorAlerts.new(now: t(minute)).ack(lines.last["key"], first_seen: lines.last["first_seen"])

  def with_waiter
    path = SupervisorAlerts.waiter_lock(@session)
    FileUtils.mkdir_p(File.dirname(path))
    File.open(path, File::RDWR | File::CREAT) do |lock|
      lock.flock(File::LOCK_EX)
      yield
    end
  end

  def test_a_quiet_scan_sends_nothing_and_is_logged
    agents("a1" => agent(0))
    row = scan(14)
    assert_equal [ 1, 0, [], [] ], row.values_at("sessions", "problems", "sent", "notify")
    assert_equal row, JSON.parse(File.readlines(File.join(SupervisorAlerts.root, "scan.log.jsonl")).last)
    assert_empty lines
  end

  # --- the pinned goals ---

  def repo(name)
    path = File.join(@home, name)
    assert system("git", "init", "-q", path)
    path
  end

  # Three sessions: one in each goal's repo, one in none.
  def goals(first: "ship app", folder: "app")
    app, api = repo(folder), repo("api")
    QueueGoal.set("ship app", [ app ])
    # Pinned by a toolkit that took any name.
    QueueGoal.edit { QueueGoal.save(QueueGoal.all.each { |goal| goal.name = first }) }
    QueueGoal.add("later", [ api ])
    @live = [ PID, 2, 3 ]
    session_file(cwd: app)
    session_file(pid: 2, session: "session-two", cwd: api)
    session_file(pid: 3, session: "session-three", cwd: @home)
  end

  def fake_git(script)
    dir = File.join(@home, "bin")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "git"), "#!/bin/sh\n#{script}\n", perm: 0o755)
    path = ENV.fetch("PATH")
    ENV["PATH"] = "#{dir}:#{path}"
    yield
  ensure
    ENV["PATH"] = path
  end

  def goal_code_raising(error)
    entries = QueueGoal.method(:entries)
    QueueGoal.define_singleton_method(:entries) { raise error }
    yield
  ensure
    QueueGoal.define_singleton_method(:entries, entries)
  end

  def test_the_row_names_the_sessions_on_each_goal_in_rank_order
    goals
    same = "same repo as the goal"
    assert_equal({ "ranked" => [ { "name" => "ship app", "on" => [ { "session" => "s1", "project" => "app", "why" => same } ] },
                                 { "name" => "later", "on" => [ { "session" => "session-", "project" => "api", "why" => same } ] } ], "no_repo" => 1 }, scan(1)["goals"])
    GoalLinks.link("session-three", "ship app")
    GoalLinks.unlink("session-two")
    first, later = scan(6)["goals"]["ranked"]
    assert_equal %w[app] + [ File.basename(@home) ], first["on"].map { |session| session["project"] }
    assert_match(/linked by hand at/, first["on"].find { |session| session["project"] != "app" }["why"])
    assert_empty later["on"]
    QueueGoal.clear
    refute scan(11).key?("goals")
  end

  def test_the_order_of_the_session_files_does_not_matter
    goals
    GoalLinks.link("session-three", "ship app")
    GoalLinks.link("session-two", "ship app")
    children = Dir.method(:children)
    orders = [ :sort, :reverse, :shuffle ].product([ 19, 25, 4000 ]).map do |order, pid|
      FileUtils.rm_f(Dir.glob(File.join(@home, ".claude", "sessions", "*.json")))
      pids = { "s1" => pid, "session-two" => 2, "session-three" => 3 }
      pids.each { |id, number| session_file(session: id, pid: number, cwd: File.join(@home, "app")) }
      @live = pids.values
      Dir.define_singleton_method(:children) { |*args| children.call(*args).sort.public_send(order) }
      scan(1)["goals"]["ranked"].first["on"].map { |session| [ session["session"], session["why"][/same|linked/] ] }
    end
    assert_equal [ [ %w[s1 same], %w[session- linked], %w[session- linked] ] ], orders.uniq
  ensure
    Dir.define_singleton_method(:children, children) if children
  end

  # What the goals cost when they cannot be read: only their own key.
  def test_whatever_goes_wrong_with_the_goals_changes_nothing_else
    goals
    outcome = lambda do |**options|
      FileUtils.rm_rf([ SupervisorAlerts.root, SupervisorAlerts.alert_file(@session) ])
      @mails = []
      stall
      row = scan(16, **options)
      [ row.except("goals"), lines, @mails, row["goals"] ]
    end
    *expected, seen = outcome.call
    assert_equal [ true, 1 ], expected.first.values_at("ok", "problems")
    assert_equal 1, expected.last.size
    assert_equal 2, seen["ranked"].size

    broken = {
      "no time left" => -> { outcome.call(goals_latest: 0) },
      "took too long" => -> { fake_git("sleep 5 &") { outcome.call(goals_max: 0.3) } },
      "git fails" => -> { fake_git("exit 1") { outcome.call } },
      "no code" => -> { goal_code_raising(LoadError) { outcome.call } },
      "no memory" => -> { goal_code_raising(NoMemoryError) { outcome.call } },
      "too deep" => -> { goal_code_raising(SystemStackError) { outcome.call } },
      "huge links" => -> { File.write(GoalLinks.path, "") && File.truncate(GoalLinks.path, 2**40) && outcome.call },
      "damaged" => -> { File.write(QueueGoal.path, "{") && File.write(GoalLinks.path, "{") && outcome.call }
    }
    found = broken.to_h do |name, run|
      *same, goals = run.call
      assert_equal expected, same, name
      [ name, goals ]
    end
    assert_equal({ "error" => "no time left" }, found["no time left"])
    assert_equal({ "error" => "took too long" }, found["took too long"])
    assert_equal(%w[LoadError NoMemoryError SystemStackError], found.values_at("no code", "no memory", "too deep").map { |goals| goals["error"] })
    assert_equal({ "error" => "a file is too large" }, found["huge links"])
    assert_equal [ [], [], 3 ], found["git fails"].then { |goals| [ *goals["ranked"].map { |goal| goal["on"] }, goals["no_repo"] ] }
    assert_equal({ "ranked" => [], "unread" => [ "some goals", "the corrections" ], "no_repo" => 1 }, found["damaged"])
  end

  # launchd starts the job without a locale.
  def test_a_goal_with_an_accent_is_logged_without_a_locale
    goals(first: "caf\u00E9 \"x\"\e[31m#{'y' * 80}", folder: "caf\u00E9")
    session_file(cwd: File.join(@home, "caf\u00E9"), pid: Process.pid, startedAt: Time.now.to_i * 1000)
    out, status = Open3.capture2e({ "LC_ALL" => "C", "LANG" => nil }, RbConfig.ruby, File.expand_path("../scripts/supervisor_scan.rb", __dir__))
    assert status.success?, out
    assert_empty out
    row = JSON.parse(File.readlines(SupervisorAlerts.scan_log, encoding: "UTF-8").last)
    assert_equal true, row["ok"]
    name = row.dig("goals", "ranked", 0, "name")
    assert name.start_with?("caf\u00E9 xyyy"), name
    assert_equal 60, name.size
    assert_equal [ "caf\u00E9" ], row.dig("goals", "ranked", 0, "on").map { |session| session["project"] }
  end

  # Through the real hook, in a session with no Workflow, one agent at most and
  # no away mode, so pulse never engages.
  def hook(name, minute, **extra)
    @record ||= CfState.new(host: "claude", project: @home, session_id: @session, root: CfState.root(home: @home), home: @home).update({ "mode" => "merge-ready" })
    event = { "hook_event_name" => name, "session_id" => @session, "cwd" => @home }.merge(extra.transform_keys(&:to_s))
    PulseStamp.new(event, home: @home, now: t(minute), activated: true, bin: @home).call
  end

  def test_an_ordinary_session_has_its_hung_main_call_reported
    hook("UserPromptSubmit", 0, prompt: "go")
    hook("PreToolUse", 0, tool_name: "Bash", tool_use_id: "b1", tool_input: { "command" => "x" })
    assert_equal 0, scan(40)["problems"]
    assert_equal 1, scan(61)["problems"]
    assert_equal [ %w[stall main] ], @mails.map { |mail| mail.values_at("kind", "subject") }
  end

  def test_an_ordinary_session_has_its_only_stalled_agent_reported
    hook("SubagentStart", 0, agent_id: "a1", agent_type: "Explore")
    transcript(0)
    assert_equal 1, scan(16)["problems"]
    assert_equal [ %w[stall a1] ], @mails.map { |mail| mail.values_at("kind", "subject") }
  end

  # Esc fires no hook: the interrupt shows only as the transcript's last message.
  INTERRUPTS = [ "[Request interrupted by user]", "[Request interrupted by user for tool use]" ].freeze

  def main_transcript(*texts)
    path = File.join(@home, ".claude", "projects", "-work-demo", "#{@session}.jsonl")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, texts.map { |text| "#{JSON.generate("type" => "user", "timestamp" => t(1).iso8601(3), "message" => { "content" => [ { "type" => "text", "text" => text } ] })}\n" }.join)
  end

  def test_state_that_stays_unreadable_is_mailed_once_until_it_clears
    agents("{bad")
    (0..200).step(5) { |minute| scan(minute) }
    assert_equal 1, @mails.size
    agents({})
    scan(205)
    agents("{bad")
    scan(210)
    assert_equal 2, @mails.size
  end

  def test_an_interrupted_agent_left_alone_sends_no_mail
    INTERRUPTS.each do |text|
      agents("a1" => agent(0))
      transcript(0, text: [ { "type" => "text", "text" => text } ])
      assert_equal 0, scan(20)["problems"], text
    end
    assert_empty @mails
  end

  def test_an_interrupted_main_call_left_alone_sends_no_mail
    agents("main" => agent(0, in_flight: true))
    INTERRUPTS.each do |text|
      main_transcript(text)
      assert_equal 0, scan(61)["problems"], text
    end
    main_transcript(INTERRUPTS.first, "carry on")
    assert_equal 1, scan(66)["problems"]
  end

  def test_an_interrupted_agent_does_not_hide_a_hung_main_call
    agents("main" => agent(1, in_flight: true), "a1" => agent(0))
    transcript(0, text: INTERRUPTS.first)
    scan(61)
    assert_equal [ %w[stall main] ], @mails.map { |mail| mail.values_at("kind", "subject") }
  end

  def test_an_agent_that_only_quotes_the_interrupt_text_is_still_reported
    agents("a1" => agent(0))
    transcript(0, text: "It printed #{INTERRUPTS.first} and went on")
    assert_equal 1, scan(20)["problems"]
  end

  def test_a_stalled_agent_no_waiter_speaks_for_is_mailed_once
    stall
    (16..400).step(5) { |minute| scan(minute) }
    assert_equal 1, @mails.size
    assert_operator lines.size, :>, 1, "a waiter that comes later still hears of it"
    stall(at: 401)
    scan(420)
    assert_equal 2, @mails.size, "a new stall is a new mail"
  end

  def test_an_ordinary_session_that_finished_its_call_or_did_nothing_is_quiet
    hook("SubagentStop", 0, agent_id: "", agent_type: "")
    assert_equal 0, scan(1)["problems"]
    hook("PreToolUse", 2, tool_name: "Bash", tool_use_id: "b1", tool_input: { "command" => "x" })
    hook("PostToolUse", 3, tool_name: "Bash", tool_use_id: "b1", tool_input: { "command" => "x" })
    hook("Stop", 4, background_tasks: [], session_crons: [])
    assert_equal 0, scan(70)["problems"]
    assert_empty @mails
  end

  def test_a_stall_writes_one_alert_line
    stall
    scan(16)
    line = lines.fetch(0)
    assert_equal SupervisorCore.alert_key("s1", "stall", "a1"), line["key"]
    assert_equal [ "stall", "a1", t(0).iso8601, "demo", t(16).iso8601, 0, "confirmed" ],
                 line.values_at("kind", "subject", "since", "project", "first_seen", "step", "confirmation")
    assert_equal "[cf] supervisor: demo agent a1 has made no progress for 15 minutes (confirmed)", line["line"]
  end

  def test_a_call_in_flight_stalls_at_45_minutes
    agents("a1" => agent(0, in_flight: true))
    transcript(0)
    assert_equal [ 0, 1 ], [ scan(44), scan(46) ].map { |row| row["problems"] }
  end

  def test_the_main_agent_counts_only_for_its_own_hung_call
    agents("main" => agent(0))
    assert_equal 0, scan(60)["problems"]
    agents("main" => agent(0, in_flight: true), "a1" => agent(59))
    assert_equal 0, scan(60)["problems"]
    agents("main" => agent(0, in_flight: true))
    assert_equal 1, scan(60)["problems"]
  end

  # Each scan is a new process, so this is also the restart test.
  def test_repeats_follow_the_backoff_across_scans
    stall
    minutes = (16..120).step(5).select { |minute| scan(minute)["sent"].any? }
    assert_equal [ 16, 21, 31, 51, 91 ], minutes
    assert_equal [ 0, 1, 2, 3, 4 ], lines.map { |line| line["step"] }
    assert_equal 1, lines.map { |line| line["first_seen"] }.uniq.size
  end

  def test_an_acked_alert_does_not_repeat_or_mail
    stall
    with_waiter { scan(16) }
    assert ack(17)
    (21..200).step(5) { |minute| scan(minute) }
    assert_equal 1, lines.size
    assert_empty @mails
  end

  def test_a_cleared_condition_resolves_and_a_recurrence_is_new
    stall
    scan(16)
    ack(17)
    agents("a1" => agent(18))
    assert_equal 1, scan(21)["resolved"].size
    assert_equal t(21).iso8601, entries.values.first["resolved_at"]
    transcript(18)
    scan(36)
    assert_equal [ t(16), t(36) ].map(&:iso8601), lines.map { |line| line["first_seen"] }
  end

  def test_an_agent_that_moved_and_stalled_again_between_scans_is_a_new_alert
    stall
    scan(16)
    ack(17)
    stall(at: 18)
    row = scan(40)
    assert_equal [ 1, 1 ], [ row["resolved"].size, row["sent"].size ]
    assert_equal [ t(40).iso8601, nil ], entries.values.first.values_at("first_seen", "acked_at")
    assert_equal 2, lines.size
  end

  def test_a_late_ack_does_not_silence_a_newer_alert
    stall
    scan(16)
    old = lines.last
    stall(at: 18)
    scan(40)
    refute SupervisorAlerts.new(now: t(41)).ack(old["key"], first_seen: old["first_seen"])
    assert_nil entries.values.first["acked_at"]
  end

  def test_transcript_activity_is_logged_and_not_alerted
    agents("a1" => agent(0))
    transcript(10)
    row = scan(16)
    assert_equal [ 0, "active" ], [ row["problems"], row["decisions"].first["outcome"] ]
    assert_empty lines
  end

  def test_an_unreadable_transcript_alerts_as_cannot_confirm
    agents("a1" => agent(0))
    scan(16)
    assert_equal "cannot confirm", lines.first["confirmation"]
  end

  def test_no_transcript_text_reaches_any_file_or_mail
    stall
    scan(16)
    written = Dir.glob(File.join(@home, ".claude", "cf", "**", "*")).select { |f| File.file?(f) }.map { |f| File.read(f) }.join
    refute_includes written + @mails.inspect, "PRIVATE"
  end

  def test_unreadable_agent_state_is_reported_and_resolves_nothing
    stall
    scan(16)
    [ "{bad", "[]", '{"a1":3}', '{"a1":{"last_tool_at":"soon"}}' ].each_with_index do |text, index|
      agents(text)
      row = scan(21 + index)
      assert_equal "unreadable", row["decisions"].first["kind"], text
      assert_nil entries[SupervisorCore.alert_key("s1", "stall", "a1")]["resolved_at"], text
    end
    assert_includes lines.map { |line| line["line"] }, "[cf] supervisor: demo unhealthy: unreadable (pulse_agents)"
  end

  def test_an_unreadable_session_file_mails_and_keeps_that_pid_open
    stall
    scan(16)
    @mails.clear
    session_file('{"id":1}')
    scan(17)
    assert_includes @mails, { "session" => "pid-#{PID}", "kind" => "unreadable", "subject" => "session" }
    assert_nil entries[SupervisorCore.alert_key("s1", "stall", "a1")]["resolved_at"]
  end

  def test_a_missing_sessions_directory_is_a_problem
    stall
    scan(16)
    @mails.clear
    FileUtils.rm_r(File.join(@home, ".claude", "sessions"))
    assert_equal 1, scan(21)["problems"]
    assert_includes @mails.map { |mail| mail["session"] }, "scanner"
    assert_nil entries[SupervisorCore.alert_key("s1", "stall", "a1")]["resolved_at"]
  end

  def test_a_dead_or_reused_pid_is_skipped_and_its_alert_resolves
    stall
    scan(16)
    @started = t(5)
    assert_equal [ 0, 1 ], scan(21).then { |row| [ row["sessions"], row["resolved"].size ] }
    @started = nil
    assert_equal 1, scan(22)["sessions"]
    @live = []
    assert_equal 0, scan(23)["sessions"]
  end

  def test_mail_goes_out_only_when_no_waiter_holds_the_lock
    stall
    with_waiter { assert_empty scan(16)["notify"] }
    assert_equal [ { "session" => "s1", "kind" => "stall", "result" => "sent" } ], scan(17)["notify"]
    assert_equal 1, lines.size
  end

  def test_the_judge_sees_only_a_confirmed_stall_that_is_due
    asked = []
    reviewed = Struct.new(:action, :mark).new(:send, "confirmed")
    judge = ->(stall, **) { asked << [ stall.session, stall.agent_id, stall.transcript.excerpt ] && reviewed }
    agents("a1" => agent(0), "a2" => agent(0))
    transcript(0)
    row = scan(16, judge: judge)
    scan(17, judge: judge)
    assert_equal [ [ "s1", "a1", "user: PRIVATE TEXT" ] ], asked
    assert_equal [ "send: confirmed", nil ], row["decisions"].map { |decision| decision["judge"] }
  end

  def test_a_second_scan_at_the_same_time_does_nothing
    FileUtils.mkdir_p(SupervisorAlerts.root)
    File.open(File.join(SupervisorAlerts.root, "scan.lock"), File::RDWR | File::CREAT) do |lock|
      lock.flock(File::LOCK_EX)
      assert_nil scan(16)
    end
  end

  def test_a_corrupt_alert_store_is_set_aside_and_alerts_are_sent_again
    stall
    scan(16)
    File.write(File.join(SupervisorAlerts.root, "alerts.json"), "{bad")
    assert_equal 1, scan(17)["sent"].size
    assert File.file?(File.join(SupervisorAlerts.root, "alerts.json.corrupt"))
  end

  def test_real_process_probes
    assert SupervisorScan.alive?(Process.pid)
    assert_operator SupervisorScan.started_at(Process.pid), :<=, Time.now
  end

  def judge(*reviews, asked: [])
    lambda do |stall, held:, **|
      asked << [ stall.agent_id, stall.cwd, held ]
      action, mark = reviews.size > 1 ? reviews.shift : reviews.first
      raise mark if action == :raise

      Struct.new(:action, :mark).new(action, mark)
    end
  end

  def test_a_judge_no_holds_the_alert_for_one_scan_only
    asked = []
    stall
    no = judge([ :hold, nil ], asked: asked)
    assert_empty scan(16, judge: no)["sent"]
    assert_empty lines
    assert_empty @mails
    assert_equal 1, scan(21, judge: judge([ :send, "judge said no" ], asked: asked))["sent"].size
    assert_equal [ [ "a1", "/work/demo", false ], [ "a1", "/work/demo", true ] ], asked
    assert_includes lines.fetch(0)["line"], "(confirmed); judge: said no"
  end

  def test_a_judge_that_keeps_holding_cannot_hold_twice
    stall
    no = judge([ :hold, nil ])
    scan(16, judge: no)
    assert_equal 1, scan(21, judge: no)["sent"].size
  end

  def test_a_judge_yes_or_failure_sends_now
    [ [ [ :send, "confirmed" ], "judge: confirmed" ], [ [ :send, "unconfirmed (timeout)" ], "judge: unconfirmed (timeout)" ],
      [ [ :raise, "boom" ], "(confirmed)" ] ].each_with_index do |(review, text), index|
      stall(at: index * 100)
      assert_equal 1, scan((index * 100) + 16, judge: judge(review))["sent"].size, text
      assert lines.last["line"].end_with?(text), lines.last["line"]
    end
  end

  def test_the_judge_is_asked_once_per_stall_and_not_on_repeats
    asked = []
    stall
    yes = judge([ :send, "confirmed" ], asked: asked)
    (16..120).step(5) { |minute| scan(minute, judge: yes) }
    assert_equal 1, asked.size
    assert_equal 5, lines.size
  end

  def test_a_hold_ends_when_the_agent_moves
    stall
    scan(16, judge: judge([ :hold, nil ]))
    stall(at: 18)
    asked = []
    assert_empty scan(40, judge: judge([ :hold, nil ], asked: asked))["sent"]
    assert_equal [ false ], asked.map(&:last)
  end

  def test_unreadable_state_keeps_a_hold
    stall
    scan(16, judge: judge([ :hold, nil ]))
    agents("{bad")
    scan(21)
    stall
    asked = []
    scan(26, judge: judge([ :send, "judge said no" ], asked: asked))
    assert_equal [ true ], asked.map(&:last)
  end

  def test_the_typesafe_judge_sends_unasked_before_its_eval_passes
    stall
    assert_equal 1, scan(16, judge: SupervisorScan::TYPESAFE_JUDGE)["sent"].size
    assert lines.fetch(0)["line"].end_with?("(confirmed)")
  end

  def test_mail_goes_out_when_the_waiter_may_not_speak
    stall
    with_waiter do
      waiting = SupervisorWaiting.new(@session, clock: -> { t(16) })
      waiting.stamp("hook_event_name" => "PreToolUse", "tool_name" => "AskUserQuestion")
      assert_equal 1, scan(16)["notify"].size, "a question is open"
      waiting.stamp("hook_event_name" => "Stop")
      assert_empty scan(17)["notify"]
      SupervisorWait::Wakes::CAP.times { SupervisorWait::Wakes.new(@session).record(t(17)) }
      stall(at: 1)
      assert_equal 1, scan(18)["notify"].size, "the wake cap is reached"
    end
  end

  def test_a_hung_main_call_is_mailed_although_a_waiter_runs
    agents("main" => agent(0, in_flight: true))
    with_waiter do
      assert_equal 1, scan(46)["notify"].size
      (51..200).step(5) { |minute| assert_empty scan(minute)["notify"], "one mail for one call" }
      agents("main" => agent(201, in_flight: true))
      assert_equal 1, scan(250)["notify"].size
    end
  end

  def test_a_parent_with_a_working_nested_agent_is_not_stalled
    parent = agent(0, in_flight: true).merge("spawning" => true)
    agents("p" => parent, "a1" => agent(59))
    assert_equal 0, scan(60)["problems"]
    agents("p" => parent, "a1" => agent(40))
    transcript(59)
    assert_equal 0, scan(60)["problems"], "its transcript still grows"
    transcript(40)
    assert_equal 1, scan(60)["problems"]
    assert_equal %w[a1], lines.map { |line| line["subject"] }, "only the child is named"
  end

  # Agents slept with the machine, so their quiet time starts again at the wake.
  def test_quiet_time_counts_from_the_wake_after_a_sleep
    stall
    refute scan(5)["slept"]
    row = scan(300, gap: 295)
    assert_equal [ true, 0 ], row.values_at("slept", "problems")
    assert_equal([ 0, 0, 1 ], [ 305, 310, 315 ].map { |minute| scan(minute)["problems"] })
    assert_match(/no progress for 15 minutes/, lines.last["line"])
    [ scan(600, gap: 285), scan(605), scan(610) ].each { |row| assert_equal [ [], [] ], row.values_at("sent", "resolved"), "a known stall stays" }
    agents("a1" => agent(611))
    assert_equal 1, scan(612)["resolved"].size
  end

  def stalls(count)
    agents((1..count).to_h { |n| [ "a#{n}", agent(0) ] })
    (1..count).each { |n| transcript(0, id: "a#{n}") }
  end

  def test_an_outage_stops_the_judge_for_the_rest_of_the_scan
    %w[timeout unreachable http_503].each_with_index do |reason, index|
      @session = "s#{index}"
      FileUtils.mkdir_p(@dir = File.join(@home, ".claude", "cf", "sessions", @session))
      session_file
      stalls(3)
      asked = []
      row = scan(16, judge: judge([ :send, "unconfirmed (#{reason})" ], asked: asked))
      assert_equal [ 1, 3 ], [ asked.size, row["sent"].size ], reason
      assert_equal [ "send: unconfirmed (#{reason})", "not_asked", "not_asked" ], row["decisions"].map { |d| d["judge"] }
    end
  end

  def test_an_unsure_judge_is_asked_about_the_next_stall
    stalls(2)
    asked = []
    scan(16, judge: judge([ :send, "unconfirmed (abstain)" ], asked: asked))
    assert_equal 2, asked.size
  end

  def test_the_judge_has_30_seconds_for_a_whole_scan
    stalls(4)
    clock = 0
    given = []
    slow = lambda do |_stall, held:, wait_s:|
      given << [ held, wait_s ]
      clock += 14
      Struct.new(:action, :mark).new(:send, "confirmed")
    end
    assert_equal 4, scan(16, judge: slow, timer: -> { clock })["sent"].size
    assert_equal [ 30, 16, 2 ], given.map(&:last)
  end

  # --- the bounded run ---

  # The scan of a real process hangs in a mail whose command, in a process group
  # of its own, has started another.
  def test_the_watchdog_leaves_no_child_behind
    stall
    session_file(pid: Process.pid, startedAt: (Time.now.to_f * 1000).to_i)
    pids = File.join(@home, "pids")
    script = <<~RUBY
      require #{File.expand_path("../scripts/supervisor_scan", __dir__).dump}
      hang = "sleep 300 & echo $! $$ >> #{pids}; wait"
      notify = ->(_entry, **) { SnsPublisher.run({}, [ "sh", "-c", hang ], timeout: 300) }
      exit!(SupervisorScan.main(SupervisorScan.new(now: Time.utc(2026, 11, 22, 12, 16), notify: notify), limit: 3))
    RUBY
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    _, err, status = Open3.capture3({ "HOME" => @home }, RbConfig.ruby, "-e", script)
    assert_equal 124, status.exitstatus, err
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 20
    children = File.read(pids).split.map(&:to_i)
    assert_equal 2, children.size
    children.each { |pid| assert gone?(pid), "#{pid} survived" }
    assert_equal 1, lines.size, "the alert was written before the mail"
    assert_equal [ false, "timeout" ], log_rows.last.values_at("ok", "error")
  end

  # Killed and, on a host whose init is slow to reap, perhaps still a zombie.
  def gone?(pid)
    20.times do
      state, = Open3.capture2("ps", "-o", "stat=", "-p", pid.to_s)
      return true if state.strip.empty? || state.start_with?("Z")

      sleep 0.1
    end
    false
  end

  def log_rows = File.readlines(SupervisorAlerts.scan_log).map { |line| JSON.parse(line) }

  def test_main_returns_zero_and_lets_an_error_through
    fake = Struct.new(:result) { def run = result.call }
    assert_equal 0, SupervisorScan.main(fake.new(-> { 1 }), limit: 5)
    assert_raises(IOError) { SupervisorScan.main(fake.new(-> { raise IOError }), limit: 5) }
  end

  def test_a_judge_that_hangs_costs_its_budget_and_nothing_else
    stalls(3)
    started = Time.now
    hung = ->(_stall, held:, wait_s:) { sleep 60 }
    row = scan(16, judge: hung, judge_total: 0.2)
    assert_equal 3, row["sent"].size
    assert_operator Time.now - started, :<, 10
  end

  # Every session is read before the judge is asked about any.
  def test_alerts_of_several_sessions_go_out_unjudged_once_the_budget_is_gone
    four_sessions
    File.write(File.join(@dir, "pulse_agents.json"), "{bad")
    asked = 0
    slow = lambda do |_stall, **|
      asked += 1
      @clock += 40
      Struct.new(:action, :mark).new(:send, "confirmed")
    end
    row = scan(16, judge: slow, timer: -> { @clock })
    assert_equal [ 1, 4, 4, true ], [ asked, row["problems"], row["sent"].size, row["ok"] ]
    assert_equal [ "not_asked", "not_asked", "send: confirmed" ], row["decisions"].filter_map { |d| d["judge"] }.sort
    assert_equal %w[s4], row["decisions"].select { |d| d["kind"] == "unreadable" }.map { |d| d["session"] }
    %w[s1 s2 s3 s4].each { |id| assert_equal 1, File.readlines(SupervisorAlerts.alert_file(id)).size, id }
  end

  # --- the mail budget ---

  # Four sessions, each with one stalled agent, and an endpoint that takes all
  # the time it is given. Returns the sessions tried, scan by scan.
  def four_sessions
    @live = [ 1, 2, 3, 4 ]
    @live.each do |n|
      @session = "s#{n}"
      FileUtils.mkdir_p(@dir = File.join(@home, ".claude", "cf", "sessions", @session))
      session_file(pid: n)
      stall
    end
    @clock = 0
    @tried = []
    @notify = lambda do |entry, timeout_s:|
      @tried << entry["session"]
      @clock += [ timeout_s, 30 ].min
      "failed (timeout)"
    end
  end

  def test_an_endpoint_that_never_answers_starves_no_alert
    four_sessions
    scans = [ 16, 21, 26, 31 ].map do |minute|
      before = @clock
      row = scan(minute, timer: -> { @clock })
      assert_equal 45, @clock - before
      assert_equal 4, Dir.glob(File.join(@home, ".claude", "cf", "pulse", "*", "alerts.jsonl")).size, "every alert file comes first"
      assert_equal 2, row["notify"].count { |mail| mail["result"] == "deferred" }
      @tried.slice!(0..)
    end
    assert_equal %w[s1 s2 s3 s4], scans.first(2).flatten.sort
    assert_equal scans.first(2), scans.last(2), "then the one tried longest ago"
  end

  def test_a_killed_attempt_counts_as_an_attempt
    four_sessions
    @notify = ->(entry, **) { @tried << entry["session"] and raise SignalException, "KILL" }
    2.times { |n| assert_raises(SignalException) { scan(16 + n) } }
    assert_equal 2, @tried.uniq.size
  end

  def mail_of(session) = entries[SupervisorCore.alert_key(session, "stall", "a1")]["mail"]
  def failed = SupervisorAlerts.waiting_mail.select { |entry| entry["mail"]["failed_at"] }.map { |entry| entry["session"] }

  def test_a_failed_mail_is_cleared_only_by_its_own_alert
    four_sessions
    @notify = ->(entry, **) { entry["session"] == "s1" ? "failed (Throttling)" : "sent" }
    scan(16)
    assert_equal %w[s1], failed
    assert_equal [ t(16).iso8601, "failed (Throttling)" ], mail_of("s1").values_at("failed_at", "result")
    @notify = ->(_, **) { "unconfigured (no_credentials)" }
    scan(21)
    assert_equal %w[s1], failed, "not accepted, so not cleared"
    assert_equal t(16).iso8601, mail_of("s1")["failed_at"]
    @notify = ->(_, **) { "sent" }
    scan(26)
    assert_empty SupervisorAlerts.waiting_mail
  end

  def test_a_failed_mail_goes_with_its_stall_and_not_with_an_ack
    stall
    @notify = ->(_, **) { "failed (timeout)" }
    scan(16)
    ack(17)
    assert_equal %w[s1], failed
    scan(21)
    assert_equal t(21).iso8601, mail_of("s1")["attempted_at"], "still tried"
    agents("a1" => agent(22))
    scan(23)
    assert_empty failed
  end

  def test_a_rate_limited_alert_waits_and_goes_out_when_the_limit_ends
    agents("a1" => agent(0), "a2" => agent(0))
    results = %w[sent rate_limited]
    @notify = ->(entry, **) { @mails << entry["subject"] and results.shift || "sent" }
    scan(16)
    assert_equal 1, SupervisorAlerts.waiting_mail.size
    held = @mails.last
    @mails.clear
    scan(21)
    assert_equal [ held ], @mails
  end

  # --- what counts as a successful scan ---

  def test_a_scan_that_alerts_on_unreadable_state_is_successful
    agents("{bad")
    assert_equal true, scan(16)["ok"]
  end

  def test_a_scan_that_cannot_list_the_sessions_is_not
    FileUtils.rm_r(File.join(@home, ".claude", "sessions"))
    assert_equal false, scan(16)["ok"]
  end

  def test_a_notifier_that_raises_fails_its_alert_and_not_the_scan
    stall
    @notify = ->(_, **) { raise IOError }
    row = scan(16)
    assert_equal [ true, "failed (IOError)" ], [ row["ok"], row["notify"].first["result"] ]
  end

  # --- the goal sync ---

  def test_the_goals_are_synced_once_after_the_mails
    stall
    seen = []
    @goal_sync = -> { seen << [ @mails.size, lines.size ] }
    scan(16)
    assert_equal [ [ 1, 1 ] ], seen
  end

  def test_a_scan_that_took_long_leaves_the_goals_for_the_next_one
    seen = []
    @goal_sync = -> { seen << 1 }
    [ [ 74, 1 ], [ 75, 1 ] ].each do |taken, synced|
      clock = [ 0 ]
      assert scan(0, timer: -> { clock.shift || taken })["ok"]
      assert_equal synced, seen.size, "after #{taken} s"
    end
  end

  # The real child call, with a child that hangs or fails in place of ruby's.
  def test_a_goal_sync_that_hangs_or_fails_changes_no_alert
    stall
    plain = scan(16)
    [ -> { Triage::Command.run([ "sleep", "30" ], 0.2) }, -> { Triage::Command.run([ "false" ], 5) }, -> { raise IOError } ].each do |sync|
      FileUtils.rm_rf(SupervisorAlerts.root)
      @mails.clear
      @goal_sync = sync
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_equal plain, scan(16)
      assert_equal 1, @mails.size
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    end
  end

  def test_the_default_goal_sync_runs_the_check
    dir = File.join(@home, "queue")
    FileUtils.mkdir_p(dir)
    state = File.join(dir, "goal-sync.json")
    File.write(state, JSON.generate("profile" => "none"))
    before = ENV.fetch("CF_SUITE_LOCK_DIR", nil)
    ENV["CF_SUITE_LOCK_DIR"] = dir
    SupervisorScan::GOAL_SYNC.call
    assert_equal "ConfigMissing", JSON.parse(File.read(state))["error"], "this home has no inbox"
  ensure
    ENV["CF_SUITE_LOCK_DIR"] = before
  end
end
