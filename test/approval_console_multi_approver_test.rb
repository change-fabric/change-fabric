# frozen_string_literal: true

require_relative "test_helpers"
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
require_relative "support/phone_console"
require_relative "../scripts/approval_console"
require_relative "../scripts/change_gate_check"

# change_policy.approvers (0.41.0): a receipt from any listed approver enrolled
# here verifies against that approver alone, chosen by the console the request
# was sent to; the approver id is derived, never read back from a record.
class ApprovalConsoleMultiApproverTest < Minitest::Test
  include PhoneConsole

  OTHER = "other999.lambda-url.us-west-2.on.aws"
  SHA = "d" * 40
  REASON = "a reason of twenty-plus characters"

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    @root = Dir.mktmpdir
    start_phone_console
    @other_key = OpenSSL::PKey::EC.generate("prime256v1").public_to_pem
    @proof = phone_proof(attrs)
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
    FileUtils.remove_entry(@root)
  end

  def attrs = { "type" => "override", "repo" => CfProjectIdentity.for(@root).id, "sha" => SHA, "profile" => nil, "reason" => REASON }

  def enroll_other
    @store.pin!(base_url: "https://#{OTHER}/", rp_id: OTHER, credentials: { "c1" => "cose" },
                receipt_public_key: @other_key, receipt_key_id: "arn:aws:kms:test:key/other")
  end

  def other = approver("b", { "rp_id" => OTHER, "receipt_key_fingerprint" => ApprovalConsole::LocalStore.key_fingerprint(@other_key) })

  def mine = approver("a")

  def check(approvers, proof: @proof, level: "passkey")
    checker = ApprovalConsole::ProofCheck.new(level: level, store: @store, approvers: approvers, now: @now)
    [ checker.receipt_problem(proof, attrs), checker.approver_id ]
  end

  def test_the_approver_of_the_proofs_console_verifies_whichever_is_default_or_first
    enroll_other
    assert_equal OTHER, @store.default_console
    assert_equal [ nil, "a" ], check([ other, mine ])
    assert_equal [ nil, "a" ], check([ mine, other ])
  end

  def test_a_receipt_from_a_listed_but_unenrolled_or_an_unlisted_console_is_refused
    assert_equal [ nil, "a" ], check([ mine, other ])
    assert_match(/not a listed approver/, check([ other ]).first)
    FileUtils.rm_rf(@store.path("consoles/#{HOST}"))
    enroll_other
    problem, id = check([ mine, other ])
    assert_match(/not enrolled/, problem)
    assert_nil id
  end

  def test_a_proof_with_no_recorded_console_is_refused_under_passkey
    FileUtils.rm_f(Dir.glob(@store.path("requests/*.console")))
    problem, id = check([ mine, other ])
    assert_match(/no recorded console/, problem)
    assert_nil id
  end

  # A receipt saved before multi-console names no console. With one approver
  # there is one candidate, and its key still has to match.
  def test_a_sole_approver_stands_in_for_a_missing_console_and_its_key_still_decides
    enroll_other
    FileUtils.rm_f(Dir.glob(@store.path("requests/*.console")))
    legacy = ChangePolicy.new({ "require_approval_proof" => "passkey", "approval_pins" => authoritative_pins }, nil).approvers
    assert_equal [ nil, "default" ], check(legacy)
    assert_equal [ nil, "a" ], check([ mine ])
    refute_nil check([ other ]).first, "another console's key never verifies it"
    assert_match(/receipt key/, check([ mine.with(receipt_key_fingerprint: "sha256:#{'0' * 64}") ]).first)
  end

  def test_a_legacy_terminal_proof_survives_a_later_default_console
    body = ApprovalConsole::Remote.build_body(attrs, @store, now: @now)
    terminal = { "kind" => "totp-terminal", "body" => body, "totp_step" => 1 }
    enroll_other
    assert_equal OTHER, @store.default_console
    [ "local", nil ].each { |level| assert_nil check([ approver("default") ], proof: terminal, level: level).first, level.inspect }
    refute_nil check([ approver("default") ], proof: terminal).first, "never at the passkey level"
  end

  def test_a_wrong_fingerprint_and_an_empty_list_fail_closed
    wrong = mine.with(receipt_key_fingerprint: "sha256:#{'0' * 64}")
    assert_match(/receipt key/, check([ wrong ]).first)
    [ [], nil ].each { |none| assert_match(/no approval_pins or approvers/, check(none).first) }
  end

  def test_the_stored_label_is_ignored_and_the_derived_one_stands
    ChangeOverrideStore.new(SHA).record(reason: REASON, recorded_by: "t", approver: "mallory", proof: @proof)
    gate = ChangeGateCheck.new(sha: SHA, profile: nil, root: @root, proof_level: "passkey", proof_approvers: [ mine ])
    assert gate.overridden?
    gate.proof_check.override_problem(gate.override_store.read, repo: attrs["repo"], sha: SHA, profile: nil)
    assert_equal "a", gate.proof_check.approver_id
  end

  def test_status_marks_each_console_with_its_listed_id
    enroll_other
    out = StringIO.new
    ApprovalConsoleCli.consoles_report(@store, @store.status(now: @now), out, { HOST => "a", OTHER => "b" })
    assert_match(/approver a/, out.string)
    assert_match(/approver b/, out.string)
  end
end
