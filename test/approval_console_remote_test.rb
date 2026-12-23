# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
require "uri"
require_relative "../approval_console/infra/lambda/console"
require_relative "support/soft_authenticator"
require_relative "support/console_fakes"
require_relative "support/totp_enrollment"
require_relative "support/pr_git_fixture"
require_relative "../scripts/approval_console"
require_relative "../scripts/approval_console/terminal_prompt"
require_relative "../scripts/change_gate_check"

# Phase 6 end to end: the CLI side (Client, Remote, TerminalPrompt, Sync,
# ProofCheck, enroll) against the real console app, in process, over the
# in-memory store and KMS fakes. Nothing touches the network or AWS.
class ApprovalConsoleRemoteTest < Minitest::Test
  include TotpEnrollment
  include PrGitFixture

  Canonical = ApprovalConsole::Canonical
  Totp = ApprovalConsole::Totp
  HOST = "abc123.lambda-url.us-east-1.on.aws"
  SHA = "b" * 40

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    @repo = File.join(@home, "repo")
    FileUtils.mkdir_p(@repo)
    @now = Time.utc(2026, 11, 19, 12, 0, 0)
    @store = enroll_totp(@home)
    @db = MemoryStore.new
    @signer = SoftReceiptSigner.new
    @kms = FakeKms.new(@signer)
    @app = ApprovalConsoleApp.new(store: @db, kms: @kms, dm: FakeDm.new, clock: -> { @now }, qr: ->(_uri) { "<svg/>" })
    @passkey = SoftAuthenticator.new
    @counter = 0
    @up = true
    register_machine
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
  end

  # ----- fixtures --------------------------------------------------------

  def mid = @store.machine_id

  def register_machine
    key = @store.ensure_machine_key!
    @db.seed("pk" => "M##{mid}", "sk" => "META", "label" => "test", "machine_key" => key.public_to_pem, "failures" => 0, "version" => 0)
    @db.seed("pk" => "M##{mid}", "sk" => "SEED", "ciphertext" => SoftAuthenticator.b64(@kms.encrypt(@store.seed, "machine_id" => mid)))
    @db.seed("pk" => "CRED", "sk" => @passkey.credential_id, "cose" => SoftAuthenticator.b64(@passkey.cose_public_key), "sign_count" => 0)
    @store.pin!(base_url: "https://#{HOST}/", rp_id: HOST, credentials: @passkey.pinned,
                receipt_public_key: @signer.public_pem, receipt_key_id: "arn:aws:kms:test:key/receipts")
  end

  def transport
    lambda do |method, url, headers, body|
      raise Errno::ECONNREFUSED, "console down" unless @up

      path = URI(url).path
      event = { "requestContext" => { "http" => { "method" => method, "path" => path }, "domainName" => HOST },
                "rawPath" => path, "headers" => headers, "body" => method == "GET" ? nil : body }
      response = @app.call(event)
      [ response[:statusCode], response[:body] ]
    end
  end

  def client = ApprovalConsole::Client.for(@store, transport: transport, clock: -> { @now })

  def code(offset = 0) = Totp.code(@store.seed, Totp.step_for(@now) + offset)

  def repo_id = CfProjectIdentity.for(@repo).id

  def override_attrs(reason: "hotfix") = { "type" => "override", "repo" => repo_id, "sha" => SHA, "profile" => nil, "reason" => reason }

  def step_attrs
    { "type" => "step", "repo" => repo_id, "sha" => SHA, "profile" => nil,
      "items" => [ { "step" => "boot.up", "fields" => { "run" => "echo hi" }, "base_fields" => nil } ] }
  end

  def phone_approve(body, totp: code)
    @counter += 1
    rid = Canonical.parse(body)["request_id"]
    fields = @passkey.assert(body, rp_id: HOST, counter: @counter)
    response = @app.call("requestContext" => { "http" => { "method" => "POST", "path" => "/m/#{mid}/r/#{rid}/approve" }, "domainName" => HOST },
                         "headers" => {}, "body" => JSON.generate(fields.merge("totp" => totp)))
    response[:statusCode]
  end

  # Waits through Remote.approve, approving on the "phone" at the first poll.
  def remote_approve(attrs, totp: code)
    out = StringIO.new
    status = nil
    sleeper = lambda do |_s|
      body = pending_request_body
      status ||= phone_approve(body, totp: totp)
      @now += 3
    end
    result = ApprovalConsole::Remote.approve(attrs, store: @store, client: client, out: out, sleeper: sleeper, clock: -> { @now })
    [ result, out.string, status ]
  end

  # Newest request first: a test that approves twice must answer the second.
  def pending_request_body = @db.items.values.reverse.find { |item| item["sk"].to_s.start_with?("REQ#") }["body"]

  def terminal(attrs, typed: code)
    stdin = StringIO.new("#{typed}\n")
    ApprovalConsole::TerminalPrompt.approve(attrs, stdin: stdin, stdout: StringIO.new, store: @store, now: @now, client: client)
  end

  def gate(level) = ChangeGateCheck.new(sha: SHA, profile: nil, root: @repo, proof_level: level, proof_store: @store)

  def record_override(proof, reason: "hotfix")
    ChangeOverrideStore.new(SHA).record(reason: reason, recorded_by: "t", proof: proof)
  end

  # ----- the phone path --------------------------------------------------

  def test_remote_approval_returns_a_verified_passkey_proof_with_a_receipt
    result, out, status = remote_approve(step_attrs)
    assert_equal 200, status
    assert_predicate result, :ok?, result.error
    assert_match %r{https://#{HOST}/m/#{mid}/r/}, out
    assert_equal "webauthn+totp", result.proof["kind"]
    assert result.proof["receipt"]
    assert_equal Totp.step_for(@now - 3), @store.status[:last_step], "the local fence mirrors the console's"
  end

  def test_a_bundled_proof_checks_against_the_child_body_the_machine_saved
    attrs = { "type" => "carve-out", "repo" => repo_id, "sha" => SHA, "profile" => nil, "summary" => "merge",
              "pr_url" => "https://github.com/a/b/pull/1", "pr_title" => "T", "base" => "main", "files" => [ "a.rb" ] }
    body = ApprovalConsole::Remote.build_body(attrs, @store, now: @now)
    parsed = Canonical.parse(body)
    kid = { "body_sha256" => Canonical.body_sha256(body), "request_id" => parsed["request_id"], "type" => "carve-out" }
    bundle = Canonical.build(attrs.except("files", "pr_url", "pr_title", "base").merge("type" => "bundle", "summary" => "x", "children" => [ kid ], "machine_id" => mid,
                                                                                    "request_id" => SecureRandom.uuid, "created_at" => @now.iso8601, "expires_at" => (@now + 600).iso8601))
    selection = Canonical.selection(bundle, [ kid["body_sha256"] ])
    proof = { "kind" => "webauthn+totp", "body" => body, "totp_step" => 5, "bundle" => { "body" => bundle, "selection" => selection } }.merge(@passkey.assert(selection, rp_id: HOST))
    assertion = Digest::SHA256.hexdigest(%w[authenticator_data client_data_json signature].map { |k| proof[k].tr("-_", "+/").then { |t| (t + "=" * ((4 - t.length % 4) % 4)).unpack1("m0") } }.join)
    proof["receipt"] = @signer.receipt({ "v" => 1, "kind" => "webauthn+totp", "machine_id" => mid, "request_id" => parsed["request_id"], "body_sha256" => kid["body_sha256"],
                                       "assertion_sha256" => assertion, "totp_step" => 5, "channel" => "console", "accepted_at" => @now.iso8601,
                                       "bundle_sha256" => Canonical.body_sha256(bundle), "selection_sha256" => Canonical.body_sha256(selection) })
    expected = ApprovalConsole::Remote.expected(attrs, mid)
    assert_nil ApprovalConsole::Remote.check(proof, body, expected, @store, kind: "webauthn+totp")
    other = Canonical.build(attrs.merge("request_id" => SecureRandom.uuid, "machine_id" => mid, "created_at" => @now.iso8601, "expires_at" => (@now + 600).iso8601, "files" => [ "z.rb" ]))
    assert_equal "the proof is for a different body", ApprovalConsole::Remote.check(proof, other, expected, @store, kind: "webauthn+totp")
  end

  def test_a_saved_request_is_marked_bundle_capable
    id = SecureRandom.uuid
    refute @store.bundle_capable?(id)
    @store.save_request(id, "{}")
    assert @store.bundle_capable?(id)
    refute @store.bundle_capable?("not-an-id")
    File.write(File.join(@store.dir, "requests", "#{id}.bundle"), "other")
    refute @store.bundle_capable?(id)
  end

  def test_remote_wait_reports_an_expired_request
    sleeper = ->(_s) { @now += 1000 }
    result = ApprovalConsole::Remote.approve(step_attrs, store: @store, client: client, out: StringIO.new, sleeper: sleeper, clock: -> { @now })
    refute_predicate result, :ok?
    assert_match(/expired|timed out/, result.error)
    assert_equal :expired, result.outcome
  end

  def test_a_proof_for_another_context_is_refused_by_the_verifier
    result, = remote_approve(step_attrs)
    other = ApprovalConsole::Remote.expected(step_attrs.merge("repo" => "github.com/else/where"), mid)
    problem = ApprovalConsole::Remote.check(result.proof, result.proof["body"], other, @store, kind: "webauthn+totp")
    assert_match(/repo does not match/, problem)
  end

  def test_remote_approve_reports_an_unreachable_console
    @up = false
    result = ApprovalConsole::Remote.approve(step_attrs, store: @store, client: client, out: StringIO.new, sleeper: ->(_) { }, clock: -> { @now })
    assert_match(/unreachable/, result.error)
  end

  # ----- the terminal path online and offline ----------------------------

  def test_terminal_approval_online_carries_a_console_receipt
    result = terminal(override_attrs)
    assert_predicate result, :ok?, result.error
    assert_equal "terminal", JSON.parse(result.proof["receipt"]["payload"])["channel"]
    assert_empty @store.pending, "an online approval queues nothing"
  end

  def test_phone_and_terminal_at_one_step_accept_exactly_once
    first = terminal(override_attrs)
    assert_predicate first, :ok?
    result, = remote_approve(step_attrs, totp: code)
    refute_predicate result, :ok?, "the phone cannot reuse the step the terminal spent"
  end

  def test_a_refusing_console_is_final_with_no_local_fallback
    result = terminal(override_attrs, typed: "000000")
    refute_predicate result, :ok?
    assert_match(/not valid/, result.error)
    assert_empty @store.pending
  end

  def test_offline_terminal_approval_queues_and_sync_attaches_the_receipt
    @up = false
    result = terminal(override_attrs)
    assert_predicate result, :ok?
    assert_nil result.proof["receipt"]
    record_override(result.proof)
    assert_equal 1, @store.unsynced.size
    refute gate("remote").overridden?, "no receipt yet, so remote refuses it"
    assert gate("local").overridden?

    @up = true
    @now += 60
    report = ApprovalConsole::Sync.run(store: @store, client: client)
    assert_equal [ 1, 0 ], [ report.synced, report.conflicts ]
    assert_empty @store.pending
    assert ChangeOverrideStore.new(SHA).read.dig("proof", "receipt")
    assert gate("remote").overridden?, "the synced terminal proof passes remote"
  end

  def test_the_local_mirror_refuses_an_offline_step_below_the_console_fence
    @up = false
    offline = terminal(override_attrs)
    record_override(offline.proof)
    @up = true
    @now += 30
    online = terminal(override_attrs(reason: "later"))
    assert_predicate online, :ok?
    assert_empty @store.unsynced

    @up = false
    @now -= 60
    stale = terminal(override_attrs(reason: "stale"))
    refute_predicate stale, :ok?, "the local mirror already sits above this step"
  end

  def test_sync_marks_a_rejected_entry_as_conflict_and_the_gate_refuses_it
    @up = false
    result = terminal(override_attrs)
    record_override(result.proof)
    @up = true
    step = result.proof["totp_step"]
    meta = @db.get("M##{mid}", "META")
    @db.seed(meta.merge("last_step" => step))
    report = ApprovalConsole::Sync.run(store: @store, client: client)
    assert_equal 1, report.conflicts
    assert_equal 1, @store.conflicts.size
    refute @store.conflicts.first.key?("code"), "a settled entry drops its spent code"
    assert ChangeOverrideStore.new(SHA).read.dig("proof", "conflict")
    refute gate(nil).overridden?, "a conflicted proof is refused even in the compatibility window"
  end

  def test_the_ten_entry_bound_refuses_new_offline_approvals
    @up = false
    10.times do |i|
      assert_predicate terminal(override_attrs(reason: "r#{i}")), :ok?, i
      @now += 30
    end
    refute_predicate terminal(override_attrs(reason: "eleventh")), :ok?
  end

  # ----- the gate --------------------------------------------------------

  def test_queued_offline_approvals_sync_before_a_phone_request
    @up = false
    offline = terminal(override_attrs)
    record_override(offline.proof)
    @up = true
    @now += 30
    result, = remote_approve(step_attrs)
    assert_predicate result, :ok?, result.error
    assert_empty @store.pending, "the queued approval synced, not conflicted"
    assert ChangeOverrideStore.new(SHA).read.dig("proof", "receipt")
  end

  def test_a_non_object_override_record_is_refused
    path = File.join(@home, ".claude", "cf", "change", "#{SHA}.override")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "[]")
    refute gate("remote").overridden?
    refute gate(nil).overridden?
  end

  def test_a_refused_step_approval_is_offered_again_and_renewal_replaces_it
    require_relative "../scripts/change_approve"
    digest = Canonical.step_digest("run" => "echo hi")
    store = ChangeApprovalStore.new(SHA)
    result, = remote_approve(step_attrs)
    store.record(steps: [ [ "boot.up", digest ] ], by: "t", proof: result.proof.merge("conflict" => "replay"))
    assert_empty ChangeApprove.standing_approvals(@repo, SHA), "a conflicted approval does not stand"

    store.record(steps: [ [ "boot.up", digest ] ], by: "t", proof: result.proof)
    assert_equal 1, store.entries.size, "the new proof replaced the refused entry"
    assert_equal [ [ "boot.up", digest ] ], ChangeApprove.standing_approvals(@repo, SHA)
  end

  def test_malformed_step_proofs_are_refused_not_skipped
    check = ApprovalConsole::ProofCheck.new(level: nil, approvers: [], store: @store)
    [ "not an object", { "kind" => "totp-terminal" } ].each do |proof|
      entries = [ { "step" => "boot.up", "digest" => "a" * 64, "proof" => proof } ]
      assert_match(/malformed/, check.approvals_problem(entries, repo: repo_id, sha: SHA), proof.inspect)
    end
    assert_nil check.approvals_problem([ { "step" => "boot.up", "digest" => "a" * 64 } ], repo: repo_id, sha: SHA)
  end

  def test_a_missing_proof_warns_unset_and_is_refused_under_local
    ChangeOverrideStore.new(SHA).record(reason: "hotfix", recorded_by: "t")
    check = gate(nil)
    assert check.overridden?
    assert_match(/unproven/, check.proof_warnings.join)
    refute gate("local").overridden?
    assert_match(/no approval proof/, gate("local").trust_clause)
  end

  def test_a_hand_fabricated_terminal_proof_passes_local_only
    body = ApprovalConsole::Remote.build_body(override_attrs, @store, now: @now)
    record_override({ "kind" => "totp-terminal", "body" => body, "totp_step" => 1, "receipt" => nil })
    assert gate("local").overridden?, "local accepts a terminal proof the CLI could have written"
    refute gate("remote").overridden?
  end

  def test_a_forged_receipt_or_tampered_body_is_refused_at_every_level
    result = terminal(override_attrs)
    forged = result.proof.merge("receipt" => result.proof["receipt"].merge("sig" => SoftAuthenticator.b64("x" * 64)))
    record_override(forged)
    [ nil, "local", "remote" ].each { |level| refute gate(level).overridden?, level.inspect }

    record_override(result.proof.merge("body" => result.proof["body"].sub("hotfix", "hotfiX")))
    refute gate(nil).overridden?
  end

  def test_an_override_proof_for_another_reason_is_refused
    result = terminal(override_attrs(reason: "something else"))
    record_override(result.proof, reason: "hotfix")
    refute gate(nil).overridden?, "the proof signs another reason than the record states"
  end

  def test_step_approvals_are_verified_as_a_group
    result, = remote_approve(step_attrs)
    digest = Canonical.step_digest("run" => "echo hi")
    ChangeApprovalStore.new(SHA).record(steps: [ [ "boot.up", digest ] ], by: "t", proof: result.proof)
    check = ApprovalConsole::ProofCheck.new(level: "remote", approvers: [], store: @store)
    assert_nil check.approvals_problem(ChangeApprovalStore.new(SHA).entries, repo: repo_id, sha: SHA)

    ChangeApprovalStore.new(SHA).record(steps: [ [ "boot.down", "f" * 64 ] ], by: "t", proof: result.proof)
    problem = check.approvals_problem(ChangeApprovalStore.new(SHA).entries, repo: repo_id, sha: SHA)
    assert_match(/items do not match/, problem, "an entry riding on another approval's proof is refused")
  end

  # ----- the passkey level (0.26.0) -------------------------------------

  LONG_REASON = "hotfix for a broken release gate"

  def authoritative_pins(rp_id: HOST, fingerprint: ApprovalConsole::LocalStore.key_fingerprint(@signer.public_pem))
    { "receipt_key_fingerprint" => fingerprint, "rp_id" => rp_id }
  end

  def approvers_for(pins)
    pins ? [ ChangePolicy::Approver.new(id: "default", **pins.transform_keys(&:to_sym)) ] : []
  end

  def passkey_check(pins: authoritative_pins, at: @now + 60)
    ApprovalConsole::ProofCheck.new(level: "passkey", store: @store, approvers: approvers_for(pins), now: at)
  end

  def phone_override(reason: LONG_REASON)
    result, = remote_approve(override_attrs(reason: reason))
    assert_predicate result, :ok?, result.error
    { "reason" => reason, "proof" => result.proof }
  end

  def override_problem(record, check = passkey_check)
    check.override_problem(record, repo: repo_id, sha: SHA, profile: nil)
  end

  def test_passkey_accepts_a_phone_override
    assert_nil override_problem(phone_override)
  end

  def test_passkey_accepts_a_phone_step_approval
    result, = remote_approve(step_attrs)
    ChangeApprovalStore.new(SHA).record(steps: [ [ "boot.up", Canonical.step_digest("run" => "echo hi") ] ], by: "t", proof: result.proof)
    assert_nil passkey_check.approvals_problem(ChangeApprovalStore.new(SHA).entries, repo: repo_id, sha: SHA)
  end

  def test_passkey_refuses_a_terminal_minted_receipt
    result = terminal(override_attrs(reason: LONG_REASON))
    refute_nil result.proof["receipt"], "the console accepted the terminal code live"
    assert_match(/not a phone passkey approval/, override_problem("reason" => LONG_REASON, "proof" => result.proof))
  end

  def test_passkey_refuses_proofless_overrides_and_step_approvals
    assert_match(/no approval proof.*passkey/, override_problem("reason" => LONG_REASON))
    entries = [ { "step" => "boot.up", "digest" => "a" * 64 } ]
    assert_match(/no approval proof.*passkey/, passkey_check.approvals_problem(entries, repo: repo_id, sha: SHA))
  end

  def test_passkey_refuses_a_short_override_reason
    assert_match(/under 20 characters/, override_problem(phone_override(reason: "hotfix")))
  end

  def test_passkey_refuses_an_override_24h_old_or_dated_in_the_future_at_use
    record = phone_override
    assert_nil override_problem(record, passkey_check(at: @now + 86_000))
    assert_match(/24h old/, override_problem(record, passkey_check(at: @now + 86_400 + 10)))
    assert_match(/24h old/, override_problem(record, passkey_check(at: @now - 600)))
  end

  def test_step_approvals_never_expire
    result, = remote_approve(step_attrs)
    ChangeApprovalStore.new(SHA).record(steps: [ [ "boot.up", Canonical.step_digest("run" => "echo hi") ] ], by: "t", proof: result.proof)
    check = passkey_check(at: @now + (30 * 86_400))
    assert_nil check.approvals_problem(ChangeApprovalStore.new(SHA).entries, repo: repo_id, sha: SHA)
  end

  def test_passkey_refuses_local_pins_that_differ_from_the_authoritative_pins
    record = phone_override
    assert_match(/rpId pin/, override_problem(record, passkey_check(pins: authoritative_pins(rp_id: "evil.example.com"))))
    assert_match(/receipt key/, override_problem(record, passkey_check(pins: authoritative_pins(fingerprint: "sha256:#{'0' * 64}"))))
    assert_match(/no approval_pins/, override_problem(record, passkey_check(pins: nil)))
  end

  def test_a_local_store_pin_mismatch_raises
    assert_raises(ApprovalConsole::LocalStore::PinMismatch) { @store.pins(expect: authoritative_pins(rp_id: "x.example.com")) }
    assert_equal HOST, @store.pins(expect: authoritative_pins)["rp_id"]
  end

  def test_the_gate_check_passes_pins_to_the_passkey_level
    record = phone_override
    ChangeOverrideStore.new(SHA).record(reason: record["reason"], recorded_by: "t", proof: record["proof"])
    wrong = ChangeGateCheck.new(sha: SHA, profile: nil, root: @repo, proof_level: "passkey", proof_store: @store,
                                proof_approvers: approvers_for(authoritative_pins(rp_id: "evil.example.com")))
    refute wrong.overridden?
    assert_match(/rpId pin/, wrong.trust_clause)
  end

  # The gate builds its own ProofCheck on the wall clock, so pin Time.now to
  # the test clock (just after the receipt) or a fixed-date receipt ages out
  # as real days pass. Verdicts are computed inside the pinned window.
  def scoped_gate(scope, profile: nil, at: @now + 60)
    original = Time.method(:now)
    Time.define_singleton_method(:now) { |*| at }
    gate = ChangeGateCheck.new(sha: SHA, profile: profile, root: @repo, proof_level: "passkey", proof_store: @store,
                               proof_approvers: approvers_for(authoritative_pins), scope: scope)
    gate.overridden?
    gate
  ensure
    Time.define_singleton_method(:now, original)
  end

  def test_a_merge_scoped_phone_override_unlocks_the_merge_gate_only
    result, = remote_approve(override_attrs(reason: LONG_REASON).merge("scope" => "merge"))
    ChangeOverrideStore.new(SHA, scope: "merge").record(reason: LONG_REASON, recorded_by: "t", proof: result.proof)
    assert scoped_gate("merge").overridden?
    refute scoped_gate("tag").overridden?
    refute scoped_gate(nil).overridden?
  end

  def test_an_expired_scoped_override_does_not_shadow_a_valid_unscoped_one
    old, = remote_approve(override_attrs(reason: LONG_REASON).merge("scope" => "merge"))
    ChangeOverrideStore.new(SHA, scope: "merge").record(reason: LONG_REASON, recorded_by: "t", proof: old.proof)
    @now += 90_000
    fresh, = remote_approve(override_attrs(reason: LONG_REASON))
    ChangeOverrideStore.new(SHA).record(reason: LONG_REASON, recorded_by: "t", proof: fresh.proof)
    assert scoped_gate("merge").overridden?
  end

  def test_a_phone_override_is_judged_on_the_pinned_clock_not_the_wall_clock
    result, = remote_approve(override_attrs(reason: LONG_REASON))
    ChangeOverrideStore.new(SHA).record(reason: LONG_REASON, recorded_by: "t", proof: result.proof)
    assert scoped_gate("merge", at: @now + 60).overridden?
    refute scoped_gate("merge", at: @now + 90_000).overridden?, "a receipt past 24h no longer unlocks the gate"
  end

  def test_an_unscoped_phone_override_unlocks_both_gates
    result, = remote_approve(override_attrs(reason: LONG_REASON))
    ChangeOverrideStore.new(SHA).record(reason: LONG_REASON, recorded_by: "t", proof: result.proof)
    assert scoped_gate("merge").overridden?
    assert scoped_gate("tag").overridden?
  end

  def test_a_scope_in_the_record_that_the_receipt_does_not_sign_is_refused
    result, = remote_approve(override_attrs(reason: LONG_REASON))
    ChangeOverrideStore.new(SHA, scope: "tag").record(reason: LONG_REASON, recorded_by: "t", proof: result.proof)
    refute scoped_gate("tag").overridden?
    assert_match(/scope does not match/, scoped_gate("tag").trust_clause)
  end

  def test_a_receipt_signed_for_another_profile_does_not_unlock_the_profile_gate
    result, = remote_approve(override_attrs(reason: LONG_REASON))
    ChangeOverrideStore.new(SHA, profile: "prod").record(reason: LONG_REASON, recorded_by: "t", proof: result.proof)
    gate = scoped_gate(nil, profile: "prod")
    refute gate.overridden?
    assert_match(/profile does not match/, gate.trust_clause)
  end

  FakeStdin = Struct.new(:tty?)

  # ----- CLI verbs -------------------------------------------------------

  def cli(argv, tty: true, env: {}, io: {}, reveal: StringIO.new)
    out = StringIO.new
    err = StringIO.new
    stdin = FakeStdin.new(tty)
    status = ApprovalConsoleCli.run(argv, stdin: stdin, stdout: out, stderr: err, env: env, store: @store, tty_open: -> { reveal },
                                          parents: -> { [] }, io: { client: client, clock: -> { @now }, ready_bar: ->(*, **) { [] } }.merge(io))
    [ status, out.string, err.string ]
  end

  PR = "https://github.com/a/b/pull/1"

  # A stand-in for `gh`: pr view, and the API's ref for the base branch. The
  # changed files are never asked of gh: the request computes them for the head
  # in a scratch repository (see fixture_pr).
  def fake_gh(head: SHA, tip: nil)
    lambda do |*args|
      next "#{tip}\n" if args.first == "api" && tip

      raise ChangePrFacts::Unreadable, "unexpected gh call #{args.first(2)}" unless args.first(2) == %w[pr view]

      JSON.generate("headRefOid" => head, "baseRefName" => "main", "title" => "Add a thing")
    end
  end

  # A fixture PR (https://github.com/a/b/pull/1): main, and a head adding
  # scripts/z.rb and a.md. The request fetches from the fixture through the
  # fetch_url seam.
  def fixture_pr
    dir = File.join(@home, "fx")
    FileUtils.mkdir_p(dir)
    build_pr_fixture(dir, pr_files: { "scripts/z.rb" => "z\n", "a.md" => "a\n" })
  end

  def request_io(fx, **extra) = { gh: fake_gh(head: fx[:head_sha], tip: fx[:base_sha]), fetch_url: fx[:origin] }.merge(extra)

  def approving_sleeper(seen = [])
    lambda do |_s|
      body = pending_request_body
      seen << body
      phone_approve(body)
      @now += 3
    end
  end

  def test_request_for_a_carve_out_waits_and_prints_the_verified_proof
    fx = fixture_pr
    seen = []
    status, out, err = cli(%W[request --type carve-out --summary merge --pr-url #{PR} --sha #{fx[:head_sha]} --repo #{@repo}],
                           io: request_io(fx, sleeper: approving_sleeper(seen)))
    assert_equal 0, status, err
    assert_equal "webauthn+totp", JSON.parse(out)["kind"]
    assert_match(/approve on your phone/, err)
    body = Canonical.parse(seen.first)
    assert_equal "repo:github.com/a/b", body["repo"], "the repo comes from the PR URL, not the local origin"
    assert_equal fx[:head_sha], body["sha"]
    assert_equal "main", body["base"]
    assert_equal "Add a thing", body["pr_title"]
    assert_equal [ "a.md", "scripts/z.rb" ], body["files"], "the signed list is the local diff of the head, from a scratch repository"
  end

  def test_request_for_a_carve_out_binds_the_pr_head_and_refuses_another_sha
    fx = fixture_pr
    other = "c" * 40
    status, _, err = cli(%W[request --type carve-out --summary merge --pr-url #{PR} --sha #{other} --repo #{@repo}], io: request_io(fx))
    assert_equal 2, status
    assert_match(/not the PR head #{fx[:head_sha]}/, err)
    seen = []
    status, = cli(%W[request --type carve-out --summary merge --pr-url #{PR} --repo #{@repo}], io: request_io(fx, sleeper: approving_sleeper(seen)))
    assert_equal 0, status
    assert_equal fx[:head_sha], Canonical.parse(seen.first)["sha"], "no --sha: the PR head, never the working tree HEAD"
  end

  def test_request_for_a_carve_out_refuses_when_the_head_moves_while_the_files_are_read
    fx = fixture_pr
    heads = [ fx[:head_sha], "c" * 40 ]
    inner = fake_gh(head: fx[:head_sha], tip: fx[:base_sha])
    moving = lambda do |*args|
      next fake_gh(head: heads.shift || "c" * 40).call(*args) if args.first(2) == %w[pr view]

      inner.call(*args)
    end
    status, _, err = cli(%W[request --type carve-out --summary merge --pr-url #{PR} --repo #{@repo}], io: request_io(fx, gh: moving))
    assert_equal 2, status
    assert_match(/head moved/, err)
  end

  def test_request_for_a_carve_out_refuses_when_the_pr_files_cannot_be_computed
    fx = fixture_pr
    status, _, err = cli(%W[request --type carve-out --summary merge --pr-url #{PR} --repo #{@repo}],
                         io: request_io(fx, fetch_url: File.join(@home, "gone")))
    assert_equal 2, status
    assert_match(/files could not be computed from its repository/, err)
    status, _, err = cli(%W[request --type carve-out --summary merge --pr-url #{PR} --repo #{@repo}],
                         io: request_io(fx, gh: fake_gh(head: fx[:head_sha], tip: "9" * 40)))
    assert_equal 2, status
    assert_match(/is not the API's/, err)
  end

  def test_the_client_refuses_a_request_over_the_shared_limit_before_sending
    error = assert_raises(ApprovalConsole::Client::Refused) { client.terminal_approve("x" * ApprovalConsole::Canonical::MAX_REQUEST_BYTES, "123456") }
    assert_equal 413, error.status
  end

  def test_a_refusal_prints_the_servers_detail_without_secrets
    refusing = ->(*) { [ 400, JSON.generate("error" => "invalid_body", "detail" => "missing fields: gates\nx") ] }
    refused = ApprovalConsole::Client.for(@store, transport: refusing, clock: -> { @now })
    error = assert_raises(ApprovalConsole::Client::Refused) { refused.proof("abc") }
    assert_equal "console refused (400): invalid_body - missing fields: gates x", error.message
    refute_match(/signature|timestamp/i, error.message)
  end

  def test_the_client_validates_the_body_locally_before_posting
    sent = false
    spy = ->(*) { sent = true; [ 200, "{}" ] }
    local = ApprovalConsole::Client.for(@store, transport: spy, clock: -> { @now })
    error = assert_raises(ApprovalConsole::Canonical::Invalid) { local.create_request('{"type":"nope"}') }
    assert_match(/invalid request body/, error.message)
    refute sent
  end

  def test_request_for_a_carve_out_fails_closed_when_gh_cannot_read_the_pr
    gh = ->(*) { raise ChangePrFacts::Unreadable, "gh down" }
    status, _, err = cli(%W[request --type carve-out --summary merge --pr-url #{PR} --repo #{@repo}], io: { gh: gh })
    assert_equal 2, status
    assert_match(/refusing request/, err)
  end

  def test_request_for_a_release_signs_the_tag_and_the_commit
    seen = []
    status, _, err = cli(%W[request --type release --tag skills/v9.9.9 --sha #{SHA} --repo #{@repo}], io: { sleeper: approving_sleeper(seen) })
    assert_equal 0, status, err
    body = Canonical.parse(seen.first)
    assert_equal [ "release", "skills/v9.9.9", SHA, SHA ], body.values_at("type", "tag", "commit", "sha")
    status, _, err = cli(%W[request --type release --sha #{SHA} --repo #{@repo}])
    assert_equal 2, status
    assert_match(/needs --tag/, err)
  end

  def test_request_for_an_override_signs_the_reason_and_scope
    reason = "the CI runner is down and the fix is reviewed"
    seen = []
    status, _, err = cli(%W[request --type override --reason #{reason} --scope tag --sha #{SHA} --repo #{@repo}], io: { sleeper: approving_sleeper(seen) })
    assert_equal 0, status, err
    body = Canonical.parse(seen.first)
    assert_equal [ "override", reason, "tag" ], body.values_at("type", "reason", "scope")
    status, _, err = cli(%W[request --type override --reason short --sha #{SHA} --repo #{@repo}])
    assert_equal 2, status
    assert_match(/at least 20 characters/, err)
    status, = cli(%W[request --type override --reason #{reason} --scope deploy --sha #{SHA} --repo #{@repo}])
    assert_equal 1, status, "an unknown scope is a usage error"
  end

  def test_request_refuses_a_type_with_no_recorder_and_names_the_run_script_command
    %w[prod-op money].each do |type|
      status, out, err = cli(%W[request --type #{type} --summary deploy --sha #{SHA} --repo #{@repo} -- echo hi])
      assert_equal 2, status, type
      assert_empty out
      assert_match(/#{type} has no recorder, so a tap would approve nothing/, err)
      assert_match(/request --type run-script --script PATH --title TEXT/, err)
    end
    status, _, err = cli(%W[request --type money --summary x --sha #{SHA} -- echo], io: { client: nil })
    assert_equal 2, status
    assert_match(/no console/, err)
  end

  def test_a_body_for_a_type_with_no_recorder_still_builds_for_the_other_callers
    %w[prod-op money].each do |type|
      assert_includes Canonical::TYPES, type
      attrs = { "type" => type, "repo" => repo_id, "sha" => SHA, "profile" => nil, "summary" => "x", "argv" => %w[echo] }
      assert_equal type, Canonical.parse(ApprovalConsole::Remote.build_body(attrs, @store, now: @now))["type"]
    end
  end

  def test_the_recorder_table_is_the_one_list_of_recordable_types
    recordable = %w[step override carve-out release run-script grant autopilot]
    recordable.each { |type| assert ApprovalConsole::Recorder.recordable?(type), type }
    %w[prod-op money bogus].each { |type| refute ApprovalConsole::Recorder.recordable?(type), type }
    assert_empty recordable - Canonical::TYPES
  end

  def test_request_refuses_script_title_and_account_on_a_type_that_is_not_run_script
    script = File.join(@home, "s.sh")
    File.write(script, "echo\n")
    base = %W[request --type override --reason #{"the CI runner is down and the fix is reviewed"} --sha #{SHA} --repo #{@repo}]
    [ [ "--script", script ], [ "--title", "t" ], [ "--account", "123456789012" ] ].each do |extra|
      status, out, err = cli(base + extra)
      assert_equal 2, status, extra.inspect
      assert_empty out
      assert_match(/--script, --title and --account belong to --type run-script; this request is --type override/, err)
    end
    status, = cli(base + %w[--no-wait])
    assert_equal 0, status, "the same request without those flags is still allowed"
  end

  def test_request_signs_a_one_hour_window_by_default_and_prints_it
    status, out, err = cli(%W[request --type override --reason #{"the CI runner is down and the fix is reviewed"} --sha #{SHA} --repo #{@repo} --no-wait])
    assert_equal 0, status, err
    body = Canonical.parse(@store.saved_request(JSON.parse(out)["request_id"]))
    assert_equal 3600, Canonical.parse_time(body["expires_at"]) - Canonical.parse_time(body["created_at"])
    assert_includes err, "[approval_console] tap window: #{body["created_at"]} to #{body["expires_at"]} (3600 s)"
    assert_includes err, "run `approval_console.rb record <id>` again"
    assert_includes err, "recordable for 24 hours"
  end

  def test_ttl_inside_the_range_is_honoured_and_outside_it_is_refused_not_clamped
    reason = "the CI runner is down and the fix is reviewed"
    status, out, err = cli(%W[request --type override --reason #{reason} --sha #{SHA} --repo #{@repo} --ttl 2400 --no-wait])
    assert_equal 0, status, err
    body = Canonical.parse(@store.saved_request(JSON.parse(out)["request_id"]))
    assert_equal 2400, Canonical.parse_time(body["expires_at"]) - Canonical.parse_time(body["created_at"])
    assert_includes err, "(2400 s)"
    [ 7200, 3601, 59 ].each do |ttl|
      status, out, err = cli(%W[request --type override --reason #{reason} --sha #{SHA} --repo #{@repo} --ttl #{ttl} --no-wait])
      assert_equal 2, status, ttl
      assert_empty out
      assert_match(/--ttl #{ttl} is outside 60 to 3600 seconds for --type override; nothing was requested/, err)
    end
  end

  def test_a_watcher_is_told_how_to_resume_if_it_is_ended_early
    status, out, = cli(%W[request --type override --reason #{"the CI runner is down and the fix is reviewed"} --sha #{SHA} --repo #{@repo} --no-wait])
    assert_equal 0, status
    rid = JSON.parse(out)["request_id"]
    body = Canonical.parse(@store.saved_request(rid))
    assert_equal 200, phone_approve(@store.saved_request(rid))
    [ %W[wait #{rid}], %W[record #{rid}] ].each do |argv|
      _, _, err = cli(argv)
      assert_includes err, "the tap window ends #{body["expires_at"]}", argv.first
      assert_includes err, "run `approval_console.rb record #{rid}` again while the window is open", argv.first
    end
  end

  def test_request_no_wait_then_wait
    reason = "the CI runner is down and the fix is reviewed"
    status, out, = cli(%W[request --type override --reason #{reason} --sha #{SHA} --repo #{@repo} --no-wait])
    assert_equal 0, status
    rid = JSON.parse(out)["request_id"]
    body = @store.saved_request(rid)
    assert_equal 200, phone_approve(body)
    status, out, err = cli(%W[wait #{rid}])
    assert_equal 0, status, err
    assert_equal reason, Canonical.parse(JSON.parse(out)["body"])["reason"]
  end

  def test_verify_reports_each_level
    @up = false
    record_override(terminal(override_attrs).proof)
    @up = true
    Dir.chdir(@repo) do
      status, out, = cli(%W[verify #{SHA}])
      assert_equal 0, status
      assert_match(/remote: override proof is refused: a console receipt is required/, out)
      assert_match(/local: pass/, out)
    end
  end

  def test_verify_fails_on_a_malformed_override_record
    path = File.join(@home, ".claude", "cf", "change", "#{SHA}.override")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "[]")
    Dir.chdir(@repo) do
      status, out, = cli(%W[verify #{SHA}])
      assert_equal 1, status
      assert_match(/local: override record is malformed/, out)
    end
  end

  # ----- enroll ----------------------------------------------------------

  class FakeOperator
    attr_reader :puts_made

    def initialize(receipt_pem:, creds: {}, url: "https://#{HOST}/")
      @receipt_pem = receipt_pem
      @creds = creds
      @url = url
      @puts_made = []
      @calls = 0
    end

    def function_url(_name) = @url
    def function_env(_name) = { "TABLE_NAME" => "t", "SEED_KEY_ID" => "seed", "RECEIPT_KEY_ID" => "receipt" }
    def encrypt_seed(_key, _seed, _mid, dir:) = "cipher"
    def receipt_public_pem(_key) = @receipt_pem

    def item(_table, pk, sk) = @puts_made.find { |row| row.values_at("pk", "sk") == [ pk, sk ] }

    def put_new(_table, item)
      @puts_made << item
      :created
    end

    def credentials(_table)
      @calls += 1
      @calls > 1 ? @creds.merge("new-cred" => "cose") : @creds
    end
  end

  def test_enroll_seeds_rows_shows_the_token_on_the_tty_only_and_pins
    operator = FakeOperator.new(receipt_pem: @signer.public_pem)
    reveal = StringIO.new
    status, out, err = cli(%W[enroll --url https://#{HOST}/ --profile personal], reveal: reveal,
                                                                                io: { operator: ->(**) { operator }, sleeper: ->(_) { } })
    assert_equal 0, status, err
    boot = operator.puts_made.find { |item| item["pk"].start_with?("BOOT#") }
    token = reveal.string[/token \(valid 15 minutes\): (\S+)/, 1]
    assert_equal "BOOT##{Digest::SHA256.hexdigest(token)}", boot["pk"]
    refute_includes out + err, token
    assert_equal %w[META SEED BOOT], operator.puts_made.map { |item| item["sk"] }
    assert_includes @store.pins["credentials"].keys, "new-cred"
  end

  def test_enroll_skips_the_token_when_a_passkey_exists_and_refuses_agents_and_bad_urls
    operator = FakeOperator.new(receipt_pem: @signer.public_pem, creds: @passkey.pinned)
    status, = cli(%W[enroll --url https://#{HOST}/ --profile personal], io: { operator: ->(**) { operator } })
    assert_equal 0, status
    assert_equal %w[META SEED], operator.puts_made.map { |item| item["sk"] }

    status, _, err = cli(%W[enroll --url https://#{HOST}/ --profile personal], env: { "CLAUDECODE" => "1" })
    assert_equal 2, status
    assert_match(/agent harness/, err)
    status, = cli(%w[enroll --url https://example.com/ --profile personal])
    assert_equal 1, status
  end

  def test_enroll_refuses_when_the_function_answers_on_another_url
    operator = FakeOperator.new(receipt_pem: @signer.public_pem, url: "https://other.lambda-url.us-east-1.on.aws/")
    status, _, err = cli(%W[enroll --url https://#{HOST}/ --profile personal], io: { operator: ->(**) { operator } })
    assert_equal 2, status
    assert_match(/answers on/, err)
    assert_empty operator.puts_made
  end

  # --- autopilot renewal and the guardrail sentence ---

  WINDOW = "d" * 64
  ENDS = Time.utc(2026, 11, 19, 17, 0, 0)

  FakeRenewals = Struct.new(:entries, :marked, :leads) do
    def renewals(lead: nil)
      (self.leads ||= []) << lead
      entries
    end
    def mark_renewal!(id, request_id:, expires_at:) = (self.marked = [ id, request_id, expires_at ])
  end

  def window(**over)
    ChangeAutopilot::Renewal.new({ id: WINDOW, gates: %w[release review], narrowing: {}, ends_at: ENDS, ends_within_lead: true,
                                   covered: false, pending: false, backoff_until: nil, renewable: true }.merge(over))
  end

  def renew(entry, extra = [], **io)
    fake = FakeRenewals.new([ entry ], nil)
    result = cli(%W[request --type autopilot --renew #{WINDOW} --repo #{@repo} --sha #{SHA} --no-wait] + extra, io: { autopilot: fake }.merge(io))
    [ fake, *result ]
  end

  def last_body = Canonical.parse(pending_request_body)

  def test_renew_copies_the_window_gates_writes_its_own_summary_and_marks_the_window
    fake, status, out, err = renew(window)
    assert_equal 0, status, err
    body = last_body
    assert_equal %w[release review], body["scope_list"]
    assert_equal "renew autopilot: release, review; replaces #{WINDOW[0, 12]} ending 2026-11-19T17:00:00Z; " \
                 "new window 72h, ends #{(@now + 72 * 3600).iso8601}", body["summary"]
    assert_equal (@now + 72 * 3600).iso8601, body["autopilot_expires_at"]
    assert_equal [ WINDOW, JSON.parse(out)["request_id"], Canonical.parse_time(body["expires_at"]) ], fake.marked
  end

  def test_a_failure_reading_the_windows_is_a_refusal_with_the_error_class_not_a_stack_trace
    broken = Object.new
    def broken.renewals(**) = raise(ArgumentError, "bad receipt store")
    _, status, out, err = renew(window, [], autopilot: broken)
    assert_equal 2, status
    assert_empty out
    assert_includes err, "could not read the active autopilots: ArgumentError: bad receipt store"
  end

  def test_renew_refuses_scope_or_summary_and_requests_nothing
    [ %w[--scope review,release], %w[--summary x] ].each do |extra|
      fake, status, out, err = renew(window, extra)
      assert_equal 2, status, extra.inspect
      assert_empty out
      assert_match(/cannot be combined with --scope or --summary/, err)
      assert_nil fake.marked
    end
    assert_empty @db.items.values.select { |item| item["sk"].to_s.start_with?("REQ#") }
  end

  def test_renew_refuses_a_window_that_is_pending_covered_not_due_in_backoff_or_not_renewable
    cases = { pending: [ true, /already has a renewal pending/ ], covered: [ true, /is covered by another active window/ ],
              ends_within_lead: [ false, /is not due: it ends/ ], backoff_until: [ @now + 3600, /renewed recently/ ],
              renewable: [ false, /not renewable/ ] }
    cases.each do |field, (value, message)|
      fake, status, out, err = renew(window(field => value))
      assert_equal 2, status, field.to_s
      assert_empty out
      assert_match(message, err)
      assert_nil fake.marked
    end
  end

  def test_renew_refuses_an_unknown_window_and_a_non_autopilot_type
    _, status, _, err = renew(window, [], autopilot: FakeRenewals.new([], nil))
    assert_equal 2, status
    assert_match(/no active autopilot matches/, err)
    status, _, err = cli(%W[request --type grant --renew #{WINDOW} --summary x --scope a --expires 2h --repo #{@repo} --no-wait])
    assert_equal 2, status
    assert_match(/--renew belongs to --type autopilot/, err)
  end

  def test_an_unique_prefix_of_twelve_characters_finds_the_window
    fake = FakeRenewals.new([ window ], nil)
    status, = cli(%W[request --type autopilot --renew #{WINDOW[0, 12]} --repo #{@repo} --sha #{SHA} --no-wait], io: { autopilot: fake })
    assert_equal 0, status
    status, _, err = cli(%W[request --type autopilot --renew #{WINDOW[0, 6]} --repo #{@repo} --sha #{SHA} --no-wait], io: { autopilot: fake })
    assert_equal 2, status
    assert_match(/no active autopilot matches/, err)
  end

  def autopilot_request(*extra)
    cli(%W[request --type autopilot --summary pilot --repo #{@repo} --sha #{SHA} --no-wait] + extra)
  end

  def test_renew_with_an_unparseable_expiry_is_a_refusal_not_a_crash
    fake, status, out, err = renew(window, %w[--expires soon])
    assert_equal 2, status
    assert_empty out
    assert_match(/autopilot needs --expires/, err)
    refute_match(/NoMethodError/, err)
    assert_nil fake.marked
    assert_empty @db.items.values.select { |item| item["sk"].to_s.start_with?("REQ#") }
  end

  def test_release_tags_are_signed_sorted_and_only_with_the_release_scope
    status, = autopilot_request("--scope", "release,review", "--expires", "2h", "--release-tags", "spec, skills,spec")
    assert_equal 0, status
    assert_equal %w[skills spec], last_body["release_tags"]
    status, = autopilot_request("--scope", "release", "--expires", "2h")
    assert_equal 0, status
    refute last_body.key?("release_tags")
  end

  def test_release_tags_are_refused_before_anything_is_posted_when_they_cannot_be_signed
    { %w[--scope review --release-tags skills] => /needs --scope to include release/,
      %w[--scope release --release-tags image] => /never includes image/,
      %w[--scope release --release-tags Skills] => /1 to 8 tag family names/,
      %w[--scope release --release-tags skills/v1] => /1 to 8 tag family names/,
      %w[--scope release --release-tags a,b,c,d,e,f,g,h,i] => /1 to 8 tag family names/,
      %w[--scope release --release-tags ,] => /1 to 8 tag family names/ }.each do |extra, message|
      status, out, err = autopilot_request(*extra, "--expires", "2h")
      assert_equal 2, status, extra.inspect
      assert_empty out
      assert_match(message, err)
    end
    status, _, err = cli(%W[request --type release --tag skills/v1 --release-tags skills --repo #{@repo} --sha #{SHA} --no-wait])
    assert_equal 2, status
    assert_match(/--release-tags belongs to --type autopilot/, err)
    assert_empty @db.items.values.select { |item| item["sk"].to_s.start_with?("REQ#") }
  end

  def test_the_locked_carve_out_gate_is_refused_unless_alone_and_within_24_hours
    status, _, err = autopilot_request("--scope", "carve_out,carve_out_locked", "--expires", "2h")
    assert_equal 2, status
    assert_match(/carve_out_locked must be requested on its own/, err)
    status, _, err = autopilot_request("--scope", "carve_out_locked", "--expires", "25h")
    assert_equal 2, status
    assert_match(/carve_out_locked lasts at most 24 hours/, err)
    assert_empty @db.items.values.select { |item| item["sk"].to_s.start_with?("REQ#") }
    status, = autopilot_request("--scope", "carve_out_locked", "--expires", "24h")
    assert_equal 0, status
    assert_equal %w[carve_out_locked], last_body["scope_list"]
    refute_includes last_body["summary"], ApprovalConsoleCli::GUARDRAIL_SENTENCE
  end

  def test_renew_copies_the_release_tags_into_the_body_and_the_summary_and_refuses_new_ones
    _, status, _, err = renew(window(gates: %w[release], narrowing: { "release_tags" => %w[skills] }))
    assert_equal 0, status, err
    assert_equal %w[skills], last_body["release_tags"]
    assert_includes last_body["summary"], "(release tags: skills)"
    _, status, _, err = renew(window, %w[--release-tags spec])
    assert_equal 2, status
    assert_match(/cannot be combined with --release-tags/, err)
  end

  def test_a_carve_out_autopilot_summary_carries_the_guardrail_sentence_with_or_without_renewal
    sentence = ApprovalConsoleCli::GUARDRAIL_SENTENCE
    assert_equal "carve_out also covers guardrail (locked) paths: the guards, CHANGE.md, the autopilot and the console code.", sentence
    status, = cli(%W[request --type autopilot --scope carve_out,review --expires 2h --summary pilot --repo #{@repo} --sha #{SHA} --no-wait])
    assert_equal 0, status
    assert_equal "pilot #{sentence}", last_body["summary"]
    renew(window(gates: %w[carve_out review]))
    assert_equal "renew autopilot: carve_out, review; replaces #{WINDOW[0, 12]} ending 2026-11-19T17:00:00Z; new window 72h, ends #{(@now + 72 * 3600).iso8601} #{sentence}", last_body["summary"]
    cli(%W[request --type autopilot --scope review --expires 2h --summary pilot --repo #{@repo} --sha #{SHA} --no-wait])
    assert_equal "pilot", last_body["summary"]
  end
end
