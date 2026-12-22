# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
require "json"
require_relative "support/totp_enrollment"
require_relative "support/prod_approvers"
require_relative "../scripts/approval_console"

# `export-prod-pins`: one approver entry for the prod runner's credentials
# file, from this machine's enrollment, run by a human only.
class ApprovalConsoleExportProdPinsTest < Minitest::Test
  include TotpEnrollment
  include ProdApprovers

  ALPHA = "alpha1234.lambda-url.us-east-1.on.aws"
  BETA = "beta5678.lambda-url.us-east-2.on.aws"
  REPO_ID = "repo:github.com/acme/app"
  Tty = Struct.new(:tty?)

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    @store = enroll_totp(@home)
    @a = Approver.make("a", rp_id: ALPHA, machine: @store.machine_id)
    @b = Approver.make("b", rp_id: BETA, machine: @store.machine_id)
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
  end

  def pin(approver, receipt: approver.signer.public_pem, credentials: approver.passkey.pinned)
    @store.pin!(base_url: "https://#{approver.rp_id}/", rp_id: approver.rp_id, credentials: credentials,
                receipt_public_key: receipt, receipt_key_id: "arn:aws:kms:test:key/r")
  end

  def export(*args, tty: true, env: {}, parents: [])
    out = StringIO.new
    err = StringIO.new
    status = ApprovalConsoleCli.run([ "export-prod-pins", *args ], stdin: Tty.new(tty), stdout: out, stderr: err, env: env,
                                                                   store: @store, tty_open: -> { }, parents: -> { parents })
    [ status, out.string, err.string ]
  end

  def assert_refused(pattern, *args, **opts)
    status, out, err = export(*args, **opts)
    assert_equal 2, status
    assert_empty out
    assert_match pattern, err
  end

  def test_prints_an_entry_the_gate_accepts_and_the_fingerprint_for_change_md
    pin(@a)
    status, out, err = export("--approver", "a")
    assert_equal 0, status, err
    entry = JSON.parse(out)
    assert_equal @a.pinned, entry
    pinned = ChangeProdGate.pinned(credentials_file(REPO_ID, entry), runner_config(@a))
    assert_equal "a", ChangeProdGate.approver_for(pinned, @store.machine_id).id
    assert_includes err, @a.listed["receipt_key_fingerprint"]
  end

  def test_several_consoles_need_an_rp_id
    pin(@a)
    pin(@b)
    assert_refused(/several consoles are enrolled here .*pass --rp-id/, "--approver", "a")
    _status, out, = export("--approver", "a", "--rp-id", ALPHA)
    assert_equal @a.pinned, JSON.parse(out)
  end

  def test_other_machines_in_the_local_pins_are_kept
    pin(@a)
    other = "99999999-8888-4777-8666-555555555555"
    path = File.join(@store.dir, "consoles", ALPHA, "credentials.json")
    File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("machine_ids" => [ other, @store.machine_id ])))
    assert_equal [ @store.machine_id, other ], JSON.parse(export("--approver", "a")[1])["machine_ids"]
    File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("machine_ids" => [ "nope" ])))
    assert_refused(/machine id is missing or malformed/, "--approver", "a")
  end

  def test_is_human_only
    pin(@a)
    assert_refused(/real terminal/, "--approver", "a", tty: false)
    ApprovalConsoleCli::AGENT_ENV.each { |name| assert_refused(/agent harness/, "--approver", "a", env: { name => "1" }) }
    assert_refused(/agent harness/, "--approver", "a", parents: %w[zsh claude])
  end

  def test_refuses_bad_arguments_and_an_unenrolled_console
    assert_refused(/no console is enrolled/, "--approver", "a")
    pin(@a)
    assert_refused(/lowercase slug/)
    assert_refused(/lowercase slug/, "--approver", "Not An Id")
    assert_refused(/not enrolled on this machine/, "--approver", "a", "--rp-id", BETA)
    assert_refused(/not enrolled on this machine/, "--approver", "a", "--rp-id", "../x")
    assert_refused(/unexpected argument/, "--approver", "a", "extra")
    assert_refused(/invalid option/, "--bogus")
  end

  def test_never_prints_a_private_key_and_refuses_unusable_pins
    pin(@a, receipt: @a.signer.key.to_pem)
    _status, out, = export("--approver", "a")
    refute_includes out, "PRIVATE"
    assert_equal @a.pinned, JSON.parse(out)
    pin(@a, receipt: "junk")
    assert_refused(/receipt key .* is unreadable/, "--approver", "a")
    pin(@a, credentials: {})
    assert_refused(/hold no passkey/, "--approver", "a")
  end
end
