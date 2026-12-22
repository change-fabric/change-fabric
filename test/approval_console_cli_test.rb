# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
require "json"
require_relative "support/totp_enrollment"
require_relative "../scripts/approval_console"
require_relative "../scripts/approval_console/terminal_prompt"

class ApprovalConsoleCliTest < Minitest::Test
  include TotpEnrollment

  Totp = ApprovalConsole::Totp
  FakeTty = Struct.new(:tty_value, :answer) do
    def tty? = tty_value
    def gets = answer
  end

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    @store = ApprovalConsole::LocalStore.new
    @t0 = Time.at(1_800_000_000)
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
  end

  def cli(argv, tty: true, env: {}, parents: [], reveal: StringIO.new, now: @t0)
    out = StringIO.new
    err = StringIO.new
    status = ApprovalConsoleCli.run(argv, stdin: FakeTty.new(tty, "\n"), stdout: out, stderr: err, env: env,
                                          store: @store, tty_open: -> { reveal }, parents: -> { parents }, now: now)
    [ status, out.string, err.string ]
  end

  def code(step_offset = 0, time: @t0) = Totp.code(@store.seed, Totp.step_for(time) + step_offset)

  def consume(value, time: @t0, entry: nil) = @store.consume(value, now: time, entry: entry)

  # --- enroll ---

  def test_enroll_writes_a_0600_seed_and_shows_it_only_on_the_tty
    reveal = StringIO.new
    status, out, err = cli(%w[totp-enroll], reveal: reveal)
    assert_equal 0, status
    assert @store.enrolled?
    secret = ApprovalConsole::Base32.encode(@store.seed)
    assert_includes reveal.string, secret
    assert_includes reveal.string, "\e[?1049h"
    assert_includes reveal.string, "\e[?1049l"
    refute_includes out, secret
    refute_includes err, secret
    assert_equal 0o600, File.stat(@store.path("totp_seed")).mode & 0o777
    assert_equal 0o700, File.stat(@store.dir).mode & 0o777
    assert_match(/\A[0-9a-f-]{36}\z/, @store.machine_id)
  end

  def test_enroll_refuses_without_a_tty_on_stdin
    status, _out, err = cli(%w[totp-enroll], tty: false)
    assert_equal 2, status
    assert_match(/real terminal/, err)
    refute @store.enrolled?
  end

  def test_enroll_refuses_inside_an_agent_harness
    %w[CLAUDECODE CLAUDE_CODE_ENTRYPOINT CODEX_SANDBOX OPENCODE PI_AGENT].each do |name|
      status, _out, err = cli(%w[totp-enroll], env: { name => "1" })
      assert_equal 2, status, name
      assert_match(/agent harness/, err)
    end
    refute @store.enrolled?
  end

  def test_enroll_refuses_under_an_agent_parent_process
    status, = cli(%w[totp-enroll], parents: %w[zsh claude login])
    assert_equal 2, status
    refute @store.enrolled?
  end

  def test_enroll_refuses_when_dev_tty_cannot_be_opened
    out = StringIO.new
    err = StringIO.new
    status = ApprovalConsoleCli.run(%w[totp-enroll], stdin: FakeTty.new(true, ""), stdout: out, stderr: err, env: {},
                                                     store: @store, tty_open: -> { }, parents: -> { [] })
    assert_equal 2, status
    assert_match(%r{/dev/tty}, err.string)
    refute @store.enrolled?
  end

  def test_enroll_never_overwrites_an_existing_seed
    enroll_totp(@home)
    before = @store.seed
    status, _out, err = cli(%w[totp-enroll])
    assert_equal 2, status
    assert_match(/already enrolled/, err)
    assert_equal before, @store.seed
  end

  def test_a_failed_reveal_discards_the_seed
    broken = Object.new
    def broken.print(*) = raise(Errno::EIO)
    def broken.puts(*) = raise(Errno::EIO)
    status, _out, err = cli(%w[totp-enroll], reveal: broken)
    assert_equal 1, status
    assert_match(/nothing was enrolled/, err)
    refute @store.enrolled?
  end

  def test_an_interrupted_reveal_discards_the_seed
    interrupted = Object.new
    def interrupted.print(*) = true
    def interrupted.puts(*) = true
    def interrupted.flush = true
    def interrupted.gets = raise(Interrupt)
    assert_raises(Interrupt) { cli(%w[totp-enroll], reveal: interrupted) }
    refute @store.enrolled?
    assert_equal 0, cli(%w[totp-enroll]).first, "a later enroll can show a fresh secret"
  end

  # --- status and unlock ---

  def test_status_prints_state_and_never_the_seed
    enroll_totp(@home)
    consume(code)
    _status, out, err = cli(%w[status])
    assert_match(/enrolled: yes/, out)
    assert_match(/last accepted step: #{Totp.step_for(@t0)}/, out)
    assert_match(/host: ok/, out)
    secret = ApprovalConsole::Base32.encode(@store.seed)
    refute_includes out + err, secret
    refute_includes out + err, @store.seed.unpack1("H*")
  end

  def test_status_works_without_a_tty_and_reports_unenrolled
    status, out, = cli(%w[status], tty: false)
    assert_equal 0, status
    assert_match(/enrolled: no/, out)
  end

  def test_status_reports_a_degraded_host
    enroll_totp(@home)
    File.chmod(0o755, @store.dir)
    _status, out, = cli(%w[status])
    assert_match(/degraded/, out)
    assert_match(/not 700/, out)
  end

  def test_unlock_refuses_on_a_terminal_only_install
    enroll_totp(@home)
    status, _out, err = cli(%w[unlock])
    assert_equal 2, status
    assert_match(/no manual unlock/, err)
  end

  def test_unlock_refuses_without_a_tty_and_in_an_agent_harness
    assert_equal 2, cli(%w[unlock], tty: false).first
    assert_equal 2, cli(%w[unlock], env: { "CLAUDECODE" => "1" }).first
  end

  def test_unlock_does_not_clear_a_lockout
    enroll_totp(@home)
    5.times { consume("000000") }
    cli(%w[unlock])
    assert_equal :locked, consume(code(0, time: @t0 + 1), time: @t0 + 1).reason
  end

  def test_unknown_verb_prints_usage
    status, _out, err = cli(%w[frobnicate])
    assert_equal 1, status
    assert_match(/usage/, err)
  end

  # --- store: fencing, lockout, replay ---

  def test_a_code_is_accepted_once_and_the_replay_is_rejected
    enroll_totp(@home)
    assert_predicate consume(code), :ok?
    assert_equal :replay, consume(code).reason
  end

  def test_an_older_in_window_step_is_rejected_after_a_newer_one
    enroll_totp(@home)
    assert_predicate consume(code(1)), :ok?
    assert_equal :replay, consume(code(0)).reason
    assert_equal :replay, consume(code(-1)).reason
  end

  def test_the_next_step_is_accepted
    enroll_totp(@home)
    assert_predicate consume(code), :ok?
    later = @t0 + 30
    assert_predicate consume(code(0, time: later), time: later), :ok?
  end

  def test_malformed_and_wrong_codes_are_rejected_and_counted
    enroll_totp(@home)
    assert_equal :malformed, consume("12ab56").reason
    assert_equal :malformed, consume("").reason
    assert_equal :invalid, consume(code == "000000" ? "000001" : "000000").reason
    assert_equal 3, @store.status(now: @t0)[:failures]
  end

  def test_five_failures_lock_for_15_minutes_then_double
    enroll_totp(@home)
    5.times { consume("000000") }
    outcome = consume(code)
    assert_equal :locked, outcome.reason
    assert_equal @t0.utc + 900, outcome.locked_until
    later = @t0 + 901
    5.times { consume("000000", time: later) }
    assert_equal later.utc + 1800, consume(code(0, time: later), time: later).locked_until
  end

  def test_a_lockout_is_capped_at_24_hours
    enroll_totp(@home)
    state = JSON.parse(File.read(@store.path("totp_state.json")))
    state["lockouts"] = 20
    File.write(@store.path("totp_state.json"), JSON.generate(state))
    5.times { consume("000000") }
    assert_equal @t0.utc + 86_400, consume(code).locked_until
  end

  def test_a_success_resets_the_failure_count
    enroll_totp(@home)
    4.times { consume("000000") }
    assert_predicate consume(code), :ok?
    assert_equal 0, @store.status(now: @t0)[:failures]
  end

  def test_consume_raises_when_not_enrolled
    assert_raises(ApprovalConsole::LocalStore::NotEnrolled) { consume("123456") }
  end

  def test_a_corrupt_or_missing_state_file_fails_closed
    enroll_totp(@home)
    assert_predicate consume(code), :ok?
    File.write(@store.path("totp_state.json"), "{not json")
    assert_equal :error, consume(code(0, time: @t0 + 30), time: @t0 + 30).reason
    File.delete(@store.path("totp_state.json"))
    assert_equal :error, consume(code(0, time: @t0 + 60), time: @t0 + 60).reason
  end

  def test_parallel_processes_accept_one_code_at_most_once
    enroll_totp(@home)
    value = code
    script = <<~RUBY
      require "#{File.expand_path("../scripts/approval_console/local_store", __dir__)}"
      store = ApprovalConsole::LocalStore.new
      outcome = store.consume(ARGV[0], now: Time.at(#{@t0.to_i}))
      puts(outcome.ok? ? "ok" : outcome.reason)
    RUBY
    results = Array.new(6) { IO.popen({ "HOME" => @home }, [ RbConfig.ruby, "-e", script, value ], &:read).strip }
    assert_equal 1, results.count("ok"), results.inspect
    assert_equal 5, results.count("replay"), results.inspect
  end

  def test_parallel_failures_do_not_lose_an_increment
    enroll_totp(@home)
    script = <<~RUBY
      require "#{File.expand_path("../scripts/approval_console/local_store", __dir__)}"
      ApprovalConsole::LocalStore.new.consume("000000", now: Time.at(#{@t0.to_i}))
    RUBY
    4.times.map { Thread.new { system({ "HOME" => @home }, RbConfig.ruby, "-e", script) } }.each(&:join)
    assert_equal 4, @store.status(now: @t0)[:failures]
  end

  def test_the_sync_queue_is_written_only_once_a_console_is_configured
    enroll_totp(@home)
    consume(code, entry: { "type" => "step" })
    assert_equal 0, @store.pending.size
    config = JSON.parse(File.read(@store.path("console.json"))).merge("base_url" => "https://console.invalid")
    File.write(@store.path("console.json"), JSON.generate(config))
    later = @t0 + 30
    consume(code(0, time: later), time: later, entry: { "type" => "step" })
    assert_equal 1, @store.pending.size
    assert_equal Totp.step_for(later), @store.pending.first["step"]
  end

  def test_offline_bounds_refuse_new_approvals
    enroll_totp(@home)
    config = JSON.parse(File.read(@store.path("console.json"))).merge("base_url" => "https://console.invalid")
    File.write(@store.path("console.json"), JSON.generate(config))
    10.times do |i|
      time = @t0 + (30 * i)
      assert_predicate consume(code(0, time: time), time: time, entry: { "type" => "step" }), :ok?, i
    end
    time = @t0 + 300
    assert_equal :offline_limit, consume(code(0, time: time), time: time).reason
  end

  def test_offline_grace_expires_after_24_hours_without_a_sync
    enroll_totp(@home)
    config = JSON.parse(File.read(@store.path("console.json"))).merge("base_url" => "https://console.invalid")
    File.write(@store.path("console.json"), JSON.generate(config))
    assert_predicate consume(code, entry: { "type" => "step" }), :ok?
    later = @t0 + 86_401
    assert_equal :offline_limit, consume(code(0, time: later), time: later).reason
  end

  # --- host health and the terminal prompt ---

  def test_a_missing_store_is_degraded_and_refuses_high_risk_types
    report = ApprovalConsole::HostHealth.check(store: @store, home: @home)
    assert_predicate report, :degraded?
    %w[prod-op carve-out money release override].each do |type|
      assert_match(/degraded host/, ApprovalConsole::HostHealth.refusal(type, report))
    end
    assert_nil ApprovalConsole::HostHealth.refusal("step", report)
  end

  def test_a_wrong_mode_or_missing_guard_is_degraded
    enroll_totp(@home)
    assert_empty ApprovalConsole::HostHealth.check(store: @store, home: @home).reasons
    File.chmod(0o644, @store.path("totp_seed"))
    assert_match(/seed has mode 644/, ApprovalConsole::HostHealth.check(store: @store, home: @home).reasons.join)
    File.chmod(0o600, @store.path("totp_seed"))
    File.delete(File.join(@home, ApprovalConsole::HostHealth::GUARD))
    assert_match(/read guard is not installed/, ApprovalConsole::HostHealth.check(store: @store, home: @home).reasons.join)
  end

  def test_preflight_names_the_enroll_snippet_and_refuses_high_risk_on_a_degraded_host
    assert_match(/totp-enroll/, ApprovalConsole::TerminalPrompt.preflight("step", store: @store, home: @home))
    enroll_totp(@home)
    assert_nil ApprovalConsole::TerminalPrompt.preflight("step", store: @store, home: @home)
    File.chmod(0o755, @store.dir)
    assert_match(/degraded host/, ApprovalConsole::TerminalPrompt.preflight("money", store: @store, home: @home))
    assert_nil ApprovalConsole::TerminalPrompt.preflight("step", store: @store, home: @home)
  end

  def test_prompt_returns_a_terminal_proof_with_a_null_receipt
    enroll_totp(@home)
    attrs = { "type" => "override", "repo" => "repo:x/y", "sha" => "a" * 40, "profile" => nil, "reason" => "why" }
    result = ApprovalConsole::TerminalPrompt.approve(attrs, stdin: StringIO.new("#{code}\n"), stdout: StringIO.new,
                                                            store: @store, now: @t0)
    assert_predicate result, :ok?
    assert_equal "totp-terminal", result.proof["kind"]
    assert_nil result.proof["receipt"]
    assert_equal Totp.step_for(@t0), result.proof["totp_step"]
    assert_equal "why", ApprovalConsole::Canonical.parse(result.proof["body"])["reason"]
  end

  def test_prompt_samples_the_clock_after_the_code_is_typed
    enroll_totp(@home)
    attrs = { "type" => "override", "repo" => "repo:x/y", "sha" => "a" * 40, "profile" => nil, "reason" => "why" }
    slow = Object.new
    code_text = code(0, time: Time.now)
    slow.define_singleton_method(:gets) { sleep 0.01; "#{code_text}\n" }
    result = ApprovalConsole::TerminalPrompt.approve(attrs, stdin: slow, stdout: StringIO.new, store: @store)
    assert_predicate result, :ok?
    assert_operator result.proof["totp_step"], :>=, Totp.step_for(Time.now) - 1
  end

  def test_prompt_rejects_a_wrong_replayed_and_missing_code
    enroll_totp(@home)
    attrs = { "type" => "override", "repo" => "repo:x/y", "sha" => "a" * 40, "profile" => nil, "reason" => "why" }
    try = ->(text) { ApprovalConsole::TerminalPrompt.approve(attrs, stdin: StringIO.new(text), stdout: StringIO.new, store: @store, now: @t0) }
    assert_match(/not valid/, try.call("000000\n").error) unless code == "000000"
    assert_match(/6 digits/, try.call("\n").error)
    assert_match(/6 digits/, try.call("").error)
    assert_predicate try.call("#{code}\n"), :ok?
    assert_match(/already used/, try.call("#{code}\n").error)
  end

  def test_prompt_without_a_seed_returns_the_enroll_snippet
    attrs = { "type" => "override", "repo" => "repo:x/y", "sha" => "a" * 40, "profile" => nil, "reason" => "why" }
    result = ApprovalConsole::TerminalPrompt.approve(attrs, stdin: StringIO.new("123456\n"), stdout: StringIO.new, store: @store)
    assert_match(/totp-enroll/, result.error)
  end
end

require_relative "support/phone_console"
require_relative "support/pr_git_fixture"
require_relative "../scripts/pulse_grants"

# `record <request_id>`: the agent-runnable resume verb. It waits for a
# request this machine made, then hands the receipt to the Recorder, which
# writes the store for the signed type.
class ApprovalConsoleRecordVerbTest < Minitest::Test
  include PhoneConsole
  include PrGitFixture

  SHA = "b" * 40
  REPO = "repo:github.com/acme/widgets"
  NoTty = Struct.new(:tty?)

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    start_phone_console
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
  end

  def cli(argv, auth: authority, io: {})
    out = StringIO.new
    err = StringIO.new
    status = ApprovalConsoleCli.run(argv, stdin: NoTty.new(false), stdout: out, stderr: err, env: { "CLAUDECODE" => "1" }, store: @store,
                                          tty_open: -> { }, parents: -> { [ "claude" ] },
                                          io: remote_io.merge(client: client, authority: auth).merge(io))
    [ status, out.string, err.string ]
  end

  # Starts a request the way a dead --remote process would have, and returns its id.
  def submit(attrs)
    body, = ApprovalConsole::Remote.submit(attrs, store: @store, client: client, now: @now)
    ApprovalConsole::Canonical.parse(body)["request_id"]
  end

  def override_attrs = { "type" => "override", "repo" => REPO, "sha" => SHA, "profile" => nil, "reason" => "a reason of twenty-plus characters" }

  def test_record_dispatches_an_override_to_the_override_store
    status, out, err = cli([ "record", submit(override_attrs) ])
    assert_equal 0, status, err
    assert_match(/recorded override for #{SHA[0, 12]}/, out)
    assert_equal POLICY_SHA, ChangeOverrideStore.new(SHA).read["policy_sha"]
  end

  def test_record_dispatches_a_carve_out_to_the_carve_out_store
    attrs = { "type" => "carve-out", "repo" => REPO, "sha" => SHA, "profile" => nil, "summary" => "merge", "pr_url" => "https://github.com/acme/widgets/pull/7",
              "pr_title" => "Add a thing", "base" => "main", "files" => [ "scripts/a.rb" ] }
    status, out, err = cli([ "record", submit(attrs) ])
    assert_equal 0, status, err
    assert_match(/carve-out for PR #7/, out)
    refute_nil ChangeCarveOutStore.new.lookup(repo: REPO, pr: "7", sha: SHA)
  end

  def test_record_dispatches_step_approvals_to_the_approval_store
    attrs = { "type" => "step", "repo" => REPO, "sha" => SHA, "profile" => nil,
              "items" => [ { "step" => "boot.up", "fields" => { "run" => "echo hi" }, "base_fields" => nil } ] }
    status, _out, err = cli([ "record", submit(attrs) ])
    assert_equal 0, status, err
    assert_equal [ [ "boot.up", ApprovalConsole::Canonical.step_digest("run" => "echo hi") ] ], ChangeApprovalStore.new(SHA).approvals
  end

  def test_record_refuses_an_unknown_request_and_a_prod_op
    status, _out, err = cli([ "record", "00000000-0000-0000-0000-000000000000" ])
    assert_equal 2, status
    assert_match(/no request with that id/, err)
    rid = submit("type" => "prod-op", "repo" => REPO, "sha" => SHA, "profile" => nil, "summary" => "x", "argv" => %w[echo])
    status, _out, err = cli([ "record", rid ])
    assert_equal 2, status
    assert_match(/not a recordable approval type/, err)
  end

  def test_record_exits_4_when_the_request_expires_unanswered
    rid = submit(override_attrs)
    out = StringIO.new
    err = StringIO.new
    io = remote_io.merge(client: client, authority: authority, sleeper: ->(_s) { @now += 1000 })
    status = ApprovalConsoleCli.run([ "record", rid ], stdin: NoTty.new(false), stdout: out, stderr: err, env: { "CLAUDECODE" => "1" },
                                                      store: @store, tty_open: -> { }, parents: -> { [ "claude" ] }, io: io)
    assert_equal 4, status
    assert_match(/expired|timed out/, err.string)
    assert_nil ChangeOverrideStore.new(SHA).read
  end

  def test_record_exits_3_when_the_phone_denies_the_request
    rid = submit(override_attrs)
    denied = Object.new
    denied.define_singleton_method(:proof) { |_id| { "status" => "denied" } }
    out = StringIO.new
    err = StringIO.new
    status = ApprovalConsoleCli.run([ "record", rid ], stdin: NoTty.new(false), stdout: out, stderr: err, env: { "CLAUDECODE" => "1" },
                                                      store: @store, tty_open: -> { }, parents: -> { [ "claude" ] },
                                                      io: remote_io.merge(client: denied, authority: authority))
    assert_equal 3, status
    assert_match(/the request is denied/, err.string)
  end

  def test_record_refuses_when_the_authoritative_pins_differ
    status, _out, err = cli([ "record", submit(override_attrs) ], auth: authority(pins: authoritative_pins.merge("rp_id" => "x.example.com")))
    assert_equal 2, status
    assert_match(/rpId pin/, err)
    assert_nil ChangeOverrideStore.new(SHA).read
  end

  def tap_rows = TapLedger.new(repo_id: REPO).rows

  def test_record_writes_an_approved_ledger_row_dated_by_the_signed_approval_time
    rid = submit(override_attrs)
    status, = cli([ "record", rid ])
    assert_equal 0, status
    row = tap_rows.find { |r| r["event"] == "approved" }
    assert_equal [ "override", rid, "acme/widgets", SHA ], row.values_at("type", "request_id", "repo", "sha")
    assert_match(/\A\d{4}-\d\d-\d\dT/, row["approved_at"])
  end

  def test_repeated_record_calls_leave_one_approval_in_the_report
    rid = submit(override_attrs)
    2.times { assert_equal 0, cli([ "record", rid ]).first }
    approved = tap_rows.select { |r| r["event"] == "approved" && r["request_id"] == rid }
    assert_operator approved.size, :>=, 1
    assert_equal 1, approved.map { |r| r["request_id"] }.uniq.size
  end

  def test_a_failed_ledger_write_never_changes_the_exit_code
    rid = submit(override_attrs)
    FileUtils.mkdir_p(File.join(@home, ".claude", "cf", "change"))
    File.write(File.join(@home, ".claude", "cf", "change", "taps"), "in the way")
    status, _out, err = cli([ "record", rid ])
    assert_equal 0, status, err
    assert_match(/tap ledger not written/, err)
    assert_equal ChangeOverrideStore.new(SHA).read["policy_sha"], POLICY_SHA
  end

  def test_denied_and_expired_records_write_their_rows
    rid = submit(override_attrs)
    denied = Object.new
    denied.define_singleton_method(:proof) { |_id| { "status" => "denied" } }
    status = ApprovalConsoleCli.run([ "record", rid ], stdin: NoTty.new(false), stdout: StringIO.new, stderr: StringIO.new,
                                                      env: { "CLAUDECODE" => "1" }, store: @store, tty_open: -> { }, parents: -> { [ "claude" ] },
                                                      io: remote_io.merge(client: denied, authority: authority))
    assert_equal 3, status
    assert_equal "denied", tap_rows.last["event"]
    rid2 = submit(override_attrs)
    io = remote_io.merge(client: client, authority: authority, sleeper: ->(_s) { @now += 1000 })
    status = ApprovalConsoleCli.run([ "record", rid2 ], stdin: NoTty.new(false), stdout: StringIO.new, stderr: StringIO.new,
                                                       env: { "CLAUDECODE" => "1" }, store: @store, tty_open: -> { }, parents: -> { [ "claude" ] }, io: io)
    assert_equal 4, status
    assert_equal [ "expired", rid2 ], tap_rows.last.values_at("event", "request_id")
  end

  def test_a_request_writes_a_requested_row_and_a_refusal_writes_a_refused_row
    checkout = grant_checkout
    healthy_host do
      script = File.join(@home, "x.sh")
      File.write(script, "echo\n")
      base = [ "request", "--type", "run-script", "--script", script, "--title", "t", "--repo", checkout, "--no-wait" ]
      status, out, err = cli(base)
      assert_equal 0, status, err
      rid = JSON.parse(out)["request_id"]
      assert_equal [ "requested", "run-script", rid ], tap_rows.last.values_at("event", "type", "request_id")
      assert_equal 2, cli(base + %w[--ttl 3600]).first
      assert_equal [ "refused", "run-script", nil ], tap_rows.last.values_at("event", "type", "request_id")
      assert_match(/outside 60 to 900/, tap_rows.last["detail"])
    end
  end

  # The host-health preflight wants the read guard installed.
  def healthy_host
    guard = File.join(@home, ApprovalConsole::HostHealth::GUARD)
    FileUtils.mkdir_p(File.dirname(guard))
    File.write(guard, "")
    yield
  end

  def test_a_run_script_request_signs_the_exact_bytes_then_record_stores_it
    checkout = File.join(@home, "widgets")
    FileUtils.mkdir_p(checkout)
    script = File.join(@home, "0001-hi.sh")
    File.write(script, "echo hi\n")
    [ [ "init", "-q", "-b", "main" ], [ "remote", "add", "origin", "https://github.com/acme/widgets.git" ],
      [ "-c", "user.email=t@t.test", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "c" ] ].each { |args| system("git", "-C", checkout, *args, exception: true) }
    head = `git -C #{checkout} rev-parse HEAD`.strip
    argv = [ "request", "--type", "run-script", "--script", script, "--title", "say hi", "--repo", checkout, "--no-wait" ]
    healthy_host do
      status, out, err = cli(argv)
      assert_equal 0, status, err
      rid = JSON.parse(out)["request_id"]
      assert_includes err, "run `approval_console.rb record #{rid}` as a background task"
      body = ApprovalConsole::Canonical.parse(@store.saved_request(rid))
      assert_equal [ "run-script", head, "echo hi\n", Digest::SHA256.hexdigest("echo hi\n"), script, nil ],
                   body.values_at("type", "sha", "script_text", "script_sha256", "script_path", "account")
      status, out, err = cli([ "record", rid, "--repo", checkout ])
      assert_equal 0, status, err
      assert_match(/recorded run-script 0001-hi.sh/, out)
    end
  end

  def test_a_run_script_request_refuses_a_missing_script_a_missing_title_and_a_bad_account
    script = File.join(@home, "x.sh")
    File.write(script, "echo\n")
    healthy_host do
      [ [ [ "--script", File.join(@home, "nope.sh"), "--title", "t" ], /needs --script PATH/ ],
        [ [ "--script", script ], /needs a --title/ ],
        [ [ "--script", script, "--title", "t", "--account", "12" ], /12-digit/ ] ].each do |extra, pattern|
        status, _out, err = cli([ "request", "--type", "run-script", "--no-wait" ] + extra)
        assert_equal 2, status
        assert_match(pattern, err)
      end
    end
  end

  def test_a_run_script_request_keeps_a_fifteen_minute_window_and_refuses_a_longer_ttl
    script = File.join(@home, "w.sh")
    File.write(script, "echo\n")
    base = [ "request", "--type", "run-script", "--script", script, "--title", "t", "--no-wait" ]
    healthy_host do
      status, out, err = cli(base)
      assert_equal 0, status, err
      body = ApprovalConsole::Canonical.parse(@store.saved_request(JSON.parse(out)["request_id"]))
      assert_equal 900, ApprovalConsole::Canonical.parse_time(body["expires_at"]) - ApprovalConsole::Canonical.parse_time(body["created_at"])
      assert_includes err, "(900 s)"
      status, out, err = cli(base + %w[--ttl 3600])
      assert_equal 2, status
      assert_empty out
      assert_match(/--ttl 3600 is outside 60 to 900 seconds for --type run-script; nothing was requested/, err)
    end
  end

  def grant_checkout
    checkout = File.join(@home, "widgets")
    FileUtils.mkdir_p(checkout)
    [ [ "init", "-q", "-b", "main" ], [ "remote", "add", "origin", "https://github.com/acme/widgets.git" ],
      [ "-c", "user.email=t@t.test", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "c" ] ].each { |args| system("git", "-C", checkout, *args, exception: true) }
    checkout
  end

  def test_a_grant_request_signs_scope_and_expiry_then_only_record_after_the_tap_makes_it
    checkout = grant_checkout
    healthy_host do
      status, out, err = cli([ "request", "--type", "grant", "--scope", "stop_runaway, nudge_worker", "--expires", "8h", "--summary", "overnight",
                               "--repo", checkout, "--no-wait" ])
      assert_equal 0, status, err
      rid = JSON.parse(out)["request_id"]
      body = ApprovalConsole::Canonical.parse(@store.saved_request(rid))
      assert_equal [ "grant", %w[nudge_worker stop_runaway], (@now + 8 * 3600).utc.iso8601 ], body.values_at("type", "scope_list", "grant_expires_at")
      assert_empty Dir.glob(File.join(@home, ".claude", "cf", "change", "grants", "*"))
      assert_equal 0, cli([ "record", rid, "--repo", checkout ]).first
      grants = PulseGrants.new(project: checkout, store: @store, now: @now, approvers: approvers_for(authoritative_pins))
      assert grants.allows?("nudge_worker")
      refute grants.allows?("reorder_phase")
    end
  end

  def test_a_grant_request_refuses_a_missing_scope_a_bad_expiry_and_an_overlong_one
    healthy_host do
      [ [ [ "--expires", "1h" ], /needs --scope/ ], [ [ "--scope", "Bad Name", "--expires", "1h" ], /entries must match/ ],
        [ [ "--scope", "nudge_worker" ], /needs --expires/ ], [ [ "--scope", "nudge_worker", "--expires", "10m" ], /later than the request window/ ],
        [ [ "--scope", "nudge_worker", "--expires", "4d" ], /hours away/ ] ].each do |extra, pattern|
        status, _out, err = cli([ "request", "--type", "grant", "--summary", "x", "--sha", SHA, "--no-wait" ] + extra)
        assert_equal 2, status, extra.inspect
        assert_match(pattern, err)
      end
    end
  end

  # --- ready-bar precondition and moved-head stop ---

  PR = "https://github.com/acme/widgets/pull/7"

  def ready_stub(unmet, seen)
    lambda do |root, **args|
      seen << args.merge(root: root)
      unmet
    end
  end

  def test_a_carve_out_short_of_the_ready_bar_is_refused_with_each_unmet_item_and_logged
    seen = []
    healthy_host do
      status, out, err = cli([ "request", "--type", "carve-out", "--summary", "merge", "--pr-url", PR, "--repo", grant_checkout, "--no-wait" ],
                             io: { gh: ->(*_args) { head_json(SHA) }, ready_bar: ready_stub([ "merge state is not CLEAN", "2 unresolved review thread(s)" ], seen) })
      assert_equal 2, status
      assert_empty out
      assert_includes err, "not at the ready bar: merge state is not CLEAN; 2 unresolved review thread(s). Fix them and request again, " \
                           "or pass --no-ready-check --reason TEXT."
      assert_equal [ "carve-out", PR, SHA ], seen.first.values_at(:type, :pr_url, :sha)
      assert_equal [ "refused", "carve-out" ], tap_rows.last.values_at("event", "type")
    end
  end

  def test_a_carve_out_never_signs_a_head_the_ready_check_did_not_see
    seen = []
    heads = [ SHA, "c" * 40 ]
    gh = ->(*_args) { head_json(heads.size > 1 ? heads.shift : heads.first) }
    healthy_host do
      status, out, err = cli([ "request", "--type", "carve-out", "--summary", "merge", "--pr-url", PR, "--repo", grant_checkout, "--no-wait" ],
                             io: { gh: gh, ready_bar: ready_stub([], seen) })
      assert_equal 2, status
      assert_empty out
      assert_equal SHA, seen.first[:sha]
      assert_includes err, "the PR head moved from #{SHA} to #{'c' * 40} after the ready check; request again"
    end
  end

  def test_a_release_ready_check_is_asked_about_the_sha_the_request_signs
    seen = []
    healthy_host do
      cli([ "request", "--type", "release", "--tag", "skills/v1.0.0", "--sha", SHA, "--repo", grant_checkout, "--no-wait" ],
          io: { ready_bar: ready_stub([], seen) })
      assert_equal [ "release", "skills/v1.0.0", SHA ], seen.first.values_at(:type, :tag, :sha)
    end
  end

  def test_no_ready_check_without_a_reason_is_refused_and_nothing_is_requested
    seen = []
    healthy_host do
      status, out, err = cli([ "request", "--type", "release", "--tag", "skills/v1.0.0", "--sha", SHA, "--repo", grant_checkout,
                               "--no-ready-check", "--no-wait" ], io: { ready_bar: ready_stub([ "never asked" ], seen) })
      assert_equal 2, status
      assert_empty out
      assert_match(/--no-ready-check needs --reason TEXT/, err)
      assert_empty seen
    end
  end

  def test_no_ready_check_with_a_reason_posts_and_logs_the_reason
    seen = []
    healthy_host do
      status, out, err = cli([ "request", "--type", "release", "--tag", "skills/v1.0.0", "--sha", SHA, "--repo", grant_checkout,
                               "--no-ready-check", "--reason", "github outage", "--no-wait" ], io: { ready_bar: ready_stub([ "CI is unknown" ], seen) })
      assert_equal 0, status, err
      assert_empty seen
      assert_includes err, "ready check skipped: github outage"
      skipped = tap_rows.find { |row| row["event"] == "ready_check_skipped" }
      assert_equal [ "release", SHA, "github outage" ], skipped.values_at("type", "sha", "detail")
      assert_equal [ "requested", JSON.parse(out)["request_id"] ], tap_rows.last.values_at("event", "request_id")
    end
  end

  def test_no_ready_check_on_a_type_that_has_no_ready_bar_is_refused
    healthy_host do
      status, _out, err = cli([ "request", "--type", "override", "--reason", "a reason of twenty-plus characters", "--sha", SHA,
                                "--no-ready-check", "--no-wait" ])
      assert_equal 2, status
      assert_match(/--no-ready-check belongs to --type carve-out or release/, err)
    end
  end

  def test_an_override_request_is_never_ready_checked
    seen = []
    healthy_host do
      status, _out, err = cli([ "request", "--type", "override", "--reason", "a reason of twenty-plus characters", "--sha", SHA,
                                "--repo", grant_checkout, "--no-wait" ], io: { ready_bar: ready_stub([ "never" ], seen) })
      assert_equal 0, status, err
      assert_empty seen
    end
  end

  def carve_out_attrs = { "type" => "carve-out", "repo" => REPO, "sha" => SHA, "profile" => nil, "summary" => "merge", "pr_url" => PR,
                          "pr_title" => "Add a thing", "base" => "main", "files" => [ "scripts/a.rb" ] }

  def head_json(sha) = JSON.generate("headRefOid" => sha, "baseRefName" => "main", "title" => "Add a thing")

  def test_record_exits_5_and_logs_obsolete_when_the_pr_head_moves_during_the_wait
    rid = submit(carve_out_attrs)
    heads = [ SHA, "c" * 40 ]
    gh = ->(*_args) { head_json(heads.size > 1 ? heads.shift : heads.first) }
    status, _out, err = cli([ "record", rid ], io: { gh: gh, sleeper: ->(_s) { @now += 3 } })
    assert_equal 5, status
    assert_includes err, "obsolete: PR head moved from bbbbbbb to ccccccc; tapping now would approve nothing. Request again for the new head."
    assert_equal [ "obsolete", rid ], tap_rows.last.values_at("event", "request_id")
    assert_nil ChangeCarveOutStore.new.lookup(repo: REPO, pr: "7", sha: SHA)
  end

  # Approves on the phone only after the head read has failed twice, so the
  # wait must survive repeated gh errors and warn only once.
  def record_through_failing_gh(error)
    rid = submit(carve_out_attrs)
    failures = 0
    gh = lambda do |*_args|
      failures += 1
      raise error
    end
    sleeper = lambda do |_s|
      phone_approve(pending_request_body) if failures == 2
      @now += 3
    end
    cli([ "record", rid ], io: { gh: gh, sleeper: sleeper })
  end

  def test_record_keeps_waiting_through_a_gh_failure_and_warns_once
    status, _out, err = record_through_failing_gh(ChangePrFacts::Unreadable.new("gh is down"))
    assert_equal 0, status, err
    assert_equal 1, err.scan("could not read the current head (gh is down); still waiting").size
    refute_nil ChangeCarveOutStore.new.lookup(repo: REPO, pr: "7", sha: SHA)
  end

  def test_record_keeps_waiting_through_a_gh_system_call_error_and_warns_once
    status, _out, err = record_through_failing_gh(Errno::ENOENT.new("gh"))
    assert_equal 0, status, err
    assert_equal 1, err.scan("could not read the current head (No such file or directory - gh); still waiting").size
    refute_nil ChangeCarveOutStore.new.lookup(repo: REPO, pr: "7", sha: SHA)
  end

  # --- record --rerequest-once and the link block ---

  def script_checkout
    checkout = grant_checkout
    script = File.join(@home, "0001-hi.sh")
    File.write(script, "echo hi\n")
    [ checkout, script ]
  end

  def checkout_head(checkout) = `git -C #{checkout} rev-parse HEAD`.strip

  def run_script_attrs(checkout, script)
    text = File.read(script)
    { "type" => "run-script", "repo" => REPO, "sha" => checkout_head(checkout), "profile" => nil, "script_sha256" => Digest::SHA256.hexdigest(text),
      "script_path" => script, "script_text" => text, "title" => "say hi", "account" => nil }
  end

  def requests_posted = @db.items.values.count { |item| item["sk"].to_s.start_with?("REQ#") }

  def events = tap_rows.map { |row| row.values_at("event", "request_id") }

  # Lets the request `first_id` expire, then approves any other pending one.
  def expire_then_approve(first_id)
    lambda do |_s|
      fresh = @db.items.values.find do |item|
        item["sk"].to_s.start_with?("REQ#") && item["status"] == "pending" && ApprovalConsole::Canonical.parse(item["body"])["request_id"] != first_id
      end
      fresh ? phone_approve(fresh["body"]) : @now += 1000
      @now += 3
    end
  end

  def always_expire = ->(_s) { @now += 1000 }

  def test_an_expired_run_script_is_re_requested_once_and_the_new_request_records_with_both_ledger_rows
    checkout, script = script_checkout
    rid = submit(run_script_attrs(checkout, script))
    healthy_host do
      status, out, err = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: expire_then_approve(rid) })
      assert_equal 0, status, err
      new_id = @store.rerequested(rid)
      refute_equal rid, new_id
      assert_equal [ [ "expired", rid ], [ "requested", new_id ], [ "approved", new_id ] ], events
      assert_match(/recorded run-script 0001-hi.sh/, out)
    end
  end

  def test_the_re_request_link_block_puts_the_newest_link_first_then_the_expired_id
    checkout, script = script_checkout
    rid = submit(run_script_attrs(checkout, script))
    healthy_host do
      _status, out, = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: expire_then_approve(rid) })
      new_id = @store.rerequested(rid)
      expires = ApprovalConsole::Canonical.parse(@store.saved_request(new_id))["expires_at"]
      expired_at = tap_rows.first["at"]
      lines = out.lines.grep(/newest link|expired:/).map(&:chomp)
      assert_equal 2, lines.size
      assert_match(%r{\A\[approval_console\] newest link: https://\S+ \(request #{new_id[0, 12]}, tap window until #{expires}\)\z}, lines[0])
      assert_equal "[approval_console] expired: #{rid[0, 12]} at #{expired_at}", lines[1]
    end
  end

  def test_a_script_edited_while_waiting_exits_5_at_the_re_request_and_posts_nothing
    checkout, script = script_checkout
    rid = submit(run_script_attrs(checkout, script))
    sleeper = lambda do |_s|
      File.write(script, "echo bye\n")
      @now += 1000
    end
    status, _out, err = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: sleeper })
    assert_equal 5, status
    assert_includes err, "obsolete: the script changed since it was signed; nothing was re-requested"
    assert_equal 1, requests_posted
    assert_nil @store.rerequested(rid)
    assert_equal [ [ "obsolete", rid ] ], events
  end

  def test_a_head_moved_while_a_run_script_waited_exits_5_at_the_re_request_and_posts_nothing
    checkout, script = script_checkout
    attrs = run_script_attrs(checkout, script)
    rid = submit(attrs)
    sleeper = lambda do |_s|
      system("git", "-C", checkout, "-c", "user.email=t@t.test", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "d", exception: true)
      @now += 1000
    end
    status, _out, err = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: sleeper })
    assert_equal 5, status
    assert_includes err, "obsolete: HEAD moved from #{attrs['sha'][0, 7]} to #{checkout_head(checkout)[0, 7]}; nothing was re-requested"
    assert_equal 1, requests_posted
  end

  def test_a_pr_head_moved_at_the_re_request_exits_5_and_posts_nothing
    rid = submit(carve_out_attrs)
    status, _out, err = cli([ "record", rid, "--rerequest-once" ], io: { gh: ->(*_args) { head_json("c" * 40) }, sleeper: always_expire })
    assert_equal 5, status
    assert_includes err, "obsolete: PR head moved from bbbbbbb to ccccccc; nothing was re-requested"
    assert_equal 1, requests_posted
    assert_equal [ [ "obsolete", rid ] ], events
  end

  def test_a_tag_moved_to_another_commit_exits_5_at_the_re_request_and_posts_nothing
    checkout = grant_checkout
    system("git", "-C", checkout, "tag", "skills/v1.0.0", exception: true)
    rid = submit("type" => "release", "repo" => REPO, "sha" => SHA, "profile" => nil, "tag" => "skills/v1.0.0", "commit" => SHA)
    status, _out, err = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: always_expire })
    assert_equal 5, status
    assert_includes err, "obsolete: tag commit moved from bbbbbbb to #{checkout_head(checkout)[0, 7]}; nothing was re-requested"
    assert_equal 1, requests_posted
  end

  def re_request_through_failing_gh(error)
    rid = submit(carve_out_attrs)
    healthy_host do
      cli([ "record", rid, "--repo", grant_checkout, "--rerequest-once" ],
          io: { gh: ->(*_args) { raise error }, sleeper: expire_then_approve(rid), ready_bar: ->(*_args, **_kw) { [] } })
    end
  end

  # A request cannot be built without the PR's facts, so nothing stale is
  # posted; the agent is told to request again.
  def test_an_unreadable_pr_at_the_re_request_exits_4_without_posting_the_stale_body
    status, _out, err = re_request_through_failing_gh(ChangePrFacts::Unreadable.new("gh is down"))
    assert_equal 4, status
    assert_includes err, "the re-request could not be built (gh is down); nothing was re-requested. Request again"
    assert_equal 1, requests_posted
  end

  def test_a_missing_gh_at_the_re_request_exits_4_without_posting_the_stale_body
    status, _out, err = re_request_through_failing_gh(Errno::ENOENT.new("gh"))
    assert_equal 4, status
    assert_includes err, "the re-request could not be built (No such file or directory - gh); nothing was re-requested. Request again"
    assert_equal 1, requests_posted
  end

  def test_a_carve_out_re_request_runs_the_ready_bar_and_its_refusal_exits_4
    rid = submit(carve_out_attrs)
    seen = []
    healthy_host do
      status, _out, err = cli([ "record", rid, "--repo", grant_checkout, "--rerequest-once" ],
                              io: { gh: ->(*_args) { head_json(SHA) }, sleeper: always_expire, ready_bar: ready_stub([ "merge state is not CLEAN" ], seen) })
      assert_equal 4, status
      assert_includes err, "re-request refused: not at the ready bar: merge state is not CLEAN"
      assert_equal [ "carve-out", PR, SHA ], seen.first.values_at(:type, :pr_url, :sha)
      assert_equal 1, requests_posted
      assert_equal [ [ "refused", nil ], [ "expired", rid ] ], events
    end
  end

  def test_a_deleted_script_at_the_re_request_is_refused_by_the_request_chain_and_exits_4
    checkout, script = script_checkout
    rid = submit(run_script_attrs(checkout, script))
    sleeper = lambda do |_s|
      FileUtils.rm_f(script)
      @now += 1000
    end
    healthy_host do
      status, _out, err = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: sleeper })
      assert_equal 4, status
      assert_includes err, "re-request refused: run-script needs --script PATH to an existing file"
      assert_equal 1, requests_posted
    end
  end

  def test_a_second_expiry_after_the_re_request_exits_4_with_one_re_request
    checkout, script = script_checkout
    rid = submit(run_script_attrs(checkout, script))
    healthy_host do
      status, = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: always_expire })
      assert_equal 4, status
      new_id = @store.rerequested(rid)
      assert_equal 2, requests_posted
      assert_equal [ [ "expired", rid ], [ "requested", new_id ], [ "expired", new_id ] ], events
    end
  end

  def test_a_marker_from_an_earlier_process_blocks_a_second_re_request_of_the_expired_id
    checkout, script = script_checkout
    rid = submit(run_script_attrs(checkout, script))
    healthy_host do
      cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: always_expire })
      new_id = @store.rerequested(rid)
      assert_equal new_id, File.read(@store.path("requests/#{rid}.rerequested"))
      @store = ApprovalConsole::LocalStore.new # a later process reads only what is on disk
      status, _out, err = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: always_expire })
      assert_equal 4, status
      assert_includes err, "no second re-request: it was re-requested as #{new_id[0, 12]}; run `approval_console.rb record #{new_id}`"
      assert_equal 2, requests_posted
    end
  end

  def test_a_marker_blocks_re_requesting_the_re_request_itself
    checkout, script = script_checkout
    rid = submit(run_script_attrs(checkout, script))
    healthy_host do
      cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: always_expire })
      new_id = @store.rerequested(rid)
      status, _out, err = cli([ "record", new_id, "--repo", checkout, "--rerequest-once" ], io: { sleeper: always_expire })
      assert_equal 4, status
      assert_includes err, "no second re-request: this is already a re-request"
      assert_equal 2, requests_posted
    end
  end

  def failing_client(error)
    real = client
    wrapper = Object.new
    wrapper.define_singleton_method(:proof) { |id| real.proof(id) }
    wrapper.define_singleton_method(:create_request) { |_body| raise error }
    wrapper
  end

  def re_request_with_client(error)
    checkout, script = script_checkout
    rid = submit(run_script_attrs(checkout, script))
    healthy_host do
      status, _out, err = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { client: failing_client(error), sleeper: always_expire })
      assert_nil @store.rerequested(rid)
      assert_equal [ [ "expired", rid ] ], events
      [ status, err ]
    end
  end

  def test_a_rate_limited_re_request_ends_the_wait_with_exit_4_and_says_so
    status, err = re_request_with_client(ApprovalConsole::Client::Refused.new(429, "error" => "rate_limited"))
    assert_equal 4, status
    assert_includes err, "the console's rate limit (20 requests an hour per machine) refused the re-request; nothing was re-requested"
  end

  def test_another_console_refusal_of_the_re_request_exits_4_with_its_reason
    status, err = re_request_with_client(ApprovalConsole::Client::Refused.new(400, "error" => "bad_body"))
    assert_equal 4, status
    assert_includes err, "console refused (400): bad_body; nothing was re-requested"
  end

  def test_an_unreachable_console_at_the_re_request_exits_4
    status, err = re_request_with_client(ApprovalConsole::Client::Unreachable.new("connection refused"))
    assert_equal 4, status
    assert_includes err, "the re-request failed (connection refused); nothing was re-requested"
  end

  def test_an_invalid_re_request_body_exits_4
    status, err = re_request_with_client(ApprovalConsole::Canonical::Invalid.new("body too large"))
    assert_equal 4, status
    assert_includes err, "the re-request failed (body too large); nothing was re-requested"
  end

  def test_an_override_is_never_re_requested
    rid = submit(override_attrs)
    status, _out, err = cli([ "record", rid, "--rerequest-once" ], io: { sleeper: always_expire })
    assert_equal 4, status
    assert_includes err, "--rerequest-once does not re-request a override"
    assert_equal 1, requests_posted
    assert_equal [ [ "expired", rid ] ], events
  end

  def test_a_request_with_earlier_expired_ids_for_its_binding_prints_the_link_block_newest_first
    checkout, script = script_checkout
    head = checkout_head(checkout)
    key = Digest::SHA256.hexdigest("echo hi\n")
    TapLedger.append(repo_id: REPO, event: "expired", type: "run-script", request_id: "1" * 36, sha: head, binding: key, now: @now - 7200)
    TapLedger.append(repo_id: REPO, event: "expired", type: "run-script", request_id: "2" * 36, sha: head, binding: key, now: @now - 3600)
    TapLedger.append(repo_id: REPO, event: "expired", type: "run-script", request_id: "3" * 36, sha: "d" * 40, binding: key, now: @now - 60)
    healthy_host do
      status, out, err = cli([ "request", "--type", "run-script", "--script", script, "--title", "say hi", "--repo", checkout, "--no-wait" ])
      assert_equal 0, status, err
      rid = JSON.parse(out)["request_id"]
      lines = err.lines.grep(/newest link|expired:/).map(&:chomp)
      assert_match(/newest link: \S+ \(request #{rid[0, 12]}, /, lines[0])
      assert_equal [ "[approval_console] expired: #{'2' * 12} at #{(@now - 3600).utc.iso8601}",
                     "[approval_console] expired: #{'1' * 12} at #{(@now - 7200).utc.iso8601}" ], lines.drop(1)
    end
  end

  def test_a_request_with_no_expired_ids_prints_no_link_block
    checkout, script = script_checkout
    healthy_host do
      status, _out, err = cli([ "request", "--type", "run-script", "--script", script, "--title", "say hi", "--repo", checkout, "--no-wait" ])
      assert_equal 0, status, err
      refute_match(/newest link|expired:/, err)
    end
  end

  def test_a_second_claim_on_the_same_expired_id_loses_across_store_objects
    rid = submit(override_attrs)
    assert ApprovalConsole::LocalStore.new.claim_rerequest(rid)
    refute ApprovalConsole::LocalStore.new.claim_rerequest(rid)
  end

  def test_a_record_that_loses_the_claim_exits_4_and_posts_nothing
    checkout, script = script_checkout
    rid = submit(run_script_attrs(checkout, script))
    ApprovalConsole::LocalStore.new.claim_rerequest(rid)
    healthy_host do
      status, _out, err = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: always_expire })
      assert_equal 4, status
      assert_includes err, "no second re-request: another process holds the re-request claim, or stopped between claiming and posting"
      assert_equal 1, requests_posted
    end
  end

  def test_a_failed_re_request_releases_its_claim_so_a_retry_posts
    checkout, script = script_checkout
    rid = submit(run_script_attrs(checkout, script))
    healthy_host do
      failed, = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ],
                    io: { client: failing_client(ApprovalConsole::Client::Unreachable.new("down")), sleeper: always_expire })
      assert_equal 4, failed
      status, _out, err = cli([ "record", rid, "--repo", checkout, "--rerequest-once" ], io: { sleeper: expire_then_approve(rid) })
      assert_equal 0, status, err
      refute_nil @store.rerequested(rid)
    end
  end

  def expired_listed(signed, other)
    first = ApprovalConsole::Remote.build_body(other, @store, now: @now)
    ledger = ApprovalConsoleCli.ledger_body(Struct.new(:clock, :stderr).new(-> { @now }, StringIO.new), first, "expired")
    refute_nil ledger
    ApprovalConsoleCli.expired_ids(ApprovalConsole::Remote.build_body(signed, @store, now: @now)).map(&:first)
  end

  def test_an_expired_run_script_of_another_script_at_the_same_head_is_not_listed
    checkout, script = script_checkout
    attrs = run_script_attrs(checkout, script)
    other = attrs.merge("script_text" => "echo bye\n", "script_sha256" => Digest::SHA256.hexdigest("echo bye\n"))
    assert_empty expired_listed(attrs, other)
  end

  def test_an_expired_carve_out_of_another_pr_at_the_same_sha_is_not_listed
    assert_empty expired_listed(carve_out_attrs, carve_out_attrs.merge("pr_url" => "https://github.com/acme/widgets/pull/8"))
  end

  def test_an_expired_release_of_another_tag_at_the_same_sha_is_not_listed
    release = { "type" => "release", "repo" => REPO, "sha" => SHA, "profile" => nil, "tag" => "skills/v1.0.0", "commit" => SHA }
    assert_empty expired_listed(release, release.merge("tag" => "spec/v1.0.0"))
  end

  def test_an_expired_release_of_the_same_tag_and_sha_is_listed
    release = { "type" => "release", "repo" => REPO, "sha" => SHA, "profile" => nil, "tag" => "skills/v1.0.0", "commit" => SHA }
    assert_equal 1, expired_listed(release, release).size
  end

  # --- the re-request is rebuilt from current facts ---

  # A fixture PR whose base the test can retarget to `release` (same tree as
  # main) without moving its head.
  def retargetable_pr
    fx = build_pr_fixture(File.join(@home, "fx"), pr_files: { "scripts/z.rb" => "z\n" })
    git!(fx[:origin], "branch", "release", "main")
    base = { name: "main" }
    gh = lambda do |*args|
      next "#{git!(fx[:origin], 'rev-parse', base[:name])}\n" if args.first == "api"

      JSON.generate("headRefOid" => fx[:head_sha], "baseRefName" => base[:name], "title" => "Add z")
    end
    [ fx, base, { gh: gh, fetch_url: fx[:origin], ready_bar: ->(*_args, **_kw) { [] } } ]
  end

  def request_carve_out(io)
    status, out, err = cli([ "request", "--type", "carve-out", "--summary", "merge", "--pr-url", PrGitFixture::PR_URL,
                             "--repo", grant_checkout, "--no-wait" ], io: io)
    assert_equal 0, status, err
    JSON.parse(out)["request_id"]
  end

  def test_a_pr_retargeted_with_the_same_head_is_not_re_requested_with_the_old_base
    _fx, base, io = retargetable_pr
    healthy_host do
      rid = request_carve_out(io)
      base[:name] = "release"
      status, _out, err = cli([ "record", rid, "--repo", File.join(@home, "widgets"), "--rerequest-once" ], io: io.merge(sleeper: always_expire))
      assert_equal 5, status
      assert_includes err, "obsolete: base changed since the expired request was signed; nothing was re-requested. Request again"
      assert_equal 1, requests_posted
    end
  end

  def test_an_unchanged_pr_is_re_requested_with_its_freshly_read_base_and_files
    _fx, _base, io = retargetable_pr
    healthy_host do
      rid = request_carve_out(io)
      status, _out, err = cli([ "record", rid, "--repo", File.join(@home, "widgets"), "--rerequest-once" ],
                              io: io.merge(sleeper: expire_then_approve(rid)))
      assert_equal 0, status, err
      fresh = ApprovalConsole::Canonical.parse(@store.saved_request(@store.rerequested(rid)))
      assert_equal [ "main", [ "scripts/z.rb" ] ], fresh.values_at("base", "files")
    end
  end

  # Records the order of writes, flushes and waits on one stdout.
  class OrderedOut < StringIO
    attr_reader :log

    def initialize(log)
      super()
      @log = log
    end

    def puts(*lines)
      @log << :link if lines.join.include?("newest link")
      super
    end

    def flush
      @log << :flush
      super
    end
  end

  def test_the_re_request_link_is_flushed_before_the_new_wait_begins
    checkout, script = script_checkout
    rid = submit(run_script_attrs(checkout, script))
    log = []
    approve = expire_then_approve(rid)
    sleeper = lambda do |s|
      log << :wait
      approve.call(s)
    end
    healthy_host do
      status = ApprovalConsoleCli.run([ "record", rid, "--repo", checkout, "--rerequest-once" ], stdin: NoTty.new(false), stdout: OrderedOut.new(log),
                                                                                             stderr: StringIO.new, env: { "CLAUDECODE" => "1" }, store: @store, tty_open: -> { },
                                                                                             parents: -> { [ "claude" ] },
                                                                                             io: remote_io.merge(client: client, authority: authority, sleeper: sleeper))
      assert_equal 0, status
      after_link = log.drop(log.index(:link) + 1)
      assert_equal :flush, after_link.find { |event| event != :link }
    end
  end

  # --- console profile, preflight and the version line ---

  OTHER_RP = "other999.lambda-url.us-west-2.on.aws"
  NO_TAG_RULES = "release scope covers nothing: this repo's CHANGE.md has no tag rules"

  # The routed console's enrolled record names another rpId than the repo pin.
  def misname_console_record
    path = File.join(@store.dir, "consoles", HOST, "console.json")
    File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("rp_id" => OTHER_RP)))
  end

  def policy_authority(promotion)
    ChangePolicy::Authority.new(policy: ChangePolicy.new({ "approval_pins" => authoritative_pins, "promotion" => promotion }, nil),
                                policy_sha: POLICY_SHA, ref: "origin/main")
  end

  TAG_RULES = { "tag:skills/v*" => { "profile" => "release" } }.freeze

  def preflight(scope, auth: policy_authority(TAG_RULES))
    cli([ "preflight", "--type", "autopilot", "--scope", scope, "--repo", @home ], auth: auth)
  end

  def test_a_request_is_refused_when_the_routed_console_record_names_another_rp_id
    misname_console_record
    healthy_host do
      status, out, err = cli([ "request", "--type", "release", "--tag", "skills/v1.0.0", "--sha", SHA, "--repo", grant_checkout, "--no-wait" ],
                             io: { ready_bar: ->(*_args, **_kw) { [] } })
      assert_equal [ 2, "" ], [ status, out ]
      assert_includes err, "this machine routes to #{OTHER_RP}, the repo lists #{HOST}; enroll or route the repo's console first"
      assert_equal 0, requests_posted
    end
  end

  def test_status_prints_a_matching_console_profile_and_the_offline_install_line
    status, out, = cli([ "status", "--repo", @home ], io: { ls_remote: -> { } })
    assert_equal 0, status
    assert_includes out.lines, "console profile: #{HOST} (repo pin #{HOST}) match\n"
    assert_includes out.lines, "install: unknown (latest unknown, offline)\n"
  end

  def test_status_prints_mismatch_when_the_routed_console_names_another_rp_id
    misname_console_record
    _status, out, = cli([ "status", "--repo", @home ], io: { ls_remote: -> { } })
    assert_includes out.lines, "console profile: #{OTHER_RP} (repo pin #{HOST}) MISMATCH\n"
  end

  def test_preflight_passes_each_check_for_known_gates_with_tag_rules
    status, out, = preflight("release,review")
    assert_equal 0, status
    assert_equal [ "scope: ok\n", "release: ok\n", "console profile: ok\n" ], out.lines
  end

  def test_preflight_refuses_a_scope_outside_the_autopilot_gates
    status, out, = preflight("review,deploy")
    assert_equal 2, status
    assert_equal "scope: refused: autopilot --scope entries must be among #{ApprovalConsole::Canonical::AUTOPILOT_GATES.join(', ')}\n", out.lines.first
  end

  def test_preflight_refuses_a_release_scope_on_a_repo_without_tag_rules
    status, out, = preflight("release", auth: policy_authority({ "main" => { "profile" => "x" } }))
    assert_equal 2, status
    assert_includes out.lines, "release: refused: #{NO_TAG_RULES}\n"
  end

  def test_preflight_does_not_refuse_release_when_the_policy_is_unreadable
    status, out, = preflight("release", auth: nil)
    assert_equal 0, status
    assert_includes out.lines, "release: ok\n"
  end

  def test_preflight_refuses_a_console_profile_mismatch
    misname_console_record
    status, out, = preflight("review")
    assert_equal 2, status
    assert_includes out.lines, "console profile: refused: this machine routes to #{OTHER_RP}, the repo lists #{HOST}; enroll or route the repo's console first\n"
  end

  def test_preflight_refuses_when_the_pinned_console_is_not_enrolled
    FileUtils.rm_rf(File.join(@store.dir, "consoles", HOST))
    status, out, = preflight("review")
    assert_equal 2, status
    assert_match(/\Aconsole profile: refused: no listed approver console is enrolled on this machine. Listed: #{Regexp.escape(HOST)}/, out.lines.last)
  end

  def test_preflight_names_only_the_autopilot_type
    status, out, err = cli([ "preflight", "--type", "release", "--scope", "release" ])
    assert_equal [ 1, "" ], [ status, out ]
    assert_match(/usage: .*preflight --type autopilot/, err)
  end

  def test_an_autopilot_request_with_release_scope_and_no_tag_rules_posts_nothing
    status, out, err = cli([ "request", "--type", "autopilot", "--scope", "release", "--expires", "2h", "--summary", "pilot",
                             "--sha", SHA, "--repo", @home, "--no-wait" ], auth: policy_authority({}))
    assert_equal [ 2, "" ], [ status, out ]
    assert_includes err, "refusing request: #{NO_TAG_RULES}."
    assert_equal 0, requests_posted
  end

  def test_an_autopilot_request_with_release_scope_and_tag_rules_is_posted
    status, = cli([ "request", "--type", "autopilot", "--scope", "release", "--expires", "2h", "--summary", "pilot",
                    "--sha", SHA, "--repo", @home, "--no-wait" ], auth: policy_authority(TAG_RULES))
    assert_equal 0, status
    assert_equal 1, requests_posted
  end
end
