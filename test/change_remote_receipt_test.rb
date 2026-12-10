# frozen_string_literal: true

require "minitest/autorun"
require_relative "../scripts/change_remote_receipt"

class ChangeRemoteReceiptTest < Minitest::Test
  R = ChangeRemoteReceipt
  KEY = OpenSSL::PKey::EC.generate("prime256v1")
  OTHER = OpenSSL::PKey::EC.generate("prime256v1")
  KEY_ID = "arn:aws:kms:us-east-1:000000000000:key/test"
  HEAD = "a" * 40
  POLICY = "sha256:#{'b' * 64}"
  NOW = Time.utc(2026, 12, 10, 12)
  ALLOW = [ [ "test/x_test.rb", "test_skip_me" ] ].freeze
  PINS = [ { "key_id" => KEY_ID, "public_key_pem" => KEY.public_to_pem } ].freeze

  def shard(spec, files) = { "spec" => spec, "files_loaded" => files, "runs" => 1500, "skips" => [], "outcome" => "PASS" }

  def body
    {
      "v" => 1, "obligation" => "full-suite", "repo" => "change-fabric/change-fabric",
      "sha" => HEAD, "tree" => "c" * 40, "base_sha" => "d" * 40, "policy_digest" => POLICY,
      "runner" => "codebuild", "run_ref" => "arn:aws:codebuild:build/1", "image_digest" => "sha256:#{'e' * 64}",
      "env" => { "os" => "linux", "arch" => "x86_64", "ruby" => "3.4", "node" => "22", "gemfile_lock" => "f", "package_lock" => "g" },
      "shards" => [ shard("1/2", 60), shard("2/2", 57) ], "result" => "PASS",
      "started_at" => "2026-12-10T10:00:00Z", "ended_at" => "2026-12-10T11:00:00Z", "key_id" => KEY_ID
    }
  end

  def sign(receipt, key = KEY)
    receipt.merge("sig" => Base64.strict_encode64(key.sign("SHA256", R.canonical(receipt))))
  end

  def check(receipt, **opts)
    R.verify(receipt, pins: PINS, sha: HEAD, policy_digest: POLICY, file_count: 117, allowlist: ALLOW, now: NOW, **opts)
  end

  def assert_fails(receipt, pattern, **opts)
    problems = check(receipt, **opts)
    assert problems.any? { |p| p.match?(pattern) }, "expected #{pattern.inspect} in #{problems.inspect}"
  end

  def test_good_receipt_verifies_and_round_trips_through_parse
    assert_empty check(R.parse(JSON.pretty_generate(sign(body))))
  end

  def test_canonical_sorts_keys_at_every_depth_and_drops_sig
    assert_equal '{"a":{"b":2,"c":1},"z":[{"x":1,"y":2}]}',
                 R.canonical({ "z" => [ { "y" => 2, "x" => 1 } ], "sig" => "s", "a" => { "c" => 1, "b" => 2 } })
  end

  def test_every_tampered_field_fails_the_signature
    good = sign(body)
    good.each_key do |k|
      next if %w[sig v key_id].include?(k)

      tampered = good.merge(k => "#{good[k]}x")
      assert_includes check(tampered), "signature does not verify", "tampering #{k}"
    end
    nested = Marshal.load(Marshal.dump(good))
    nested["shards"][0]["runs"] = 9999
    assert_includes check(nested), "signature does not verify"
  end

  def test_wrong_key_fails
    assert_includes check(sign(body, OTHER)), "signature does not verify"
  end

  def test_garbage_signature_fails
    assert_includes check(sign(body).merge("sig" => "not base64!")), "signature does not verify"
  end

  def test_unknown_key_id_fails
    assert_fails sign(body.merge("key_id" => "arn:other")), /key_id not pinned/
  end

  def test_no_pins_fails
    assert_fails sign(body), /key_id not pinned/, pins: []
  end

  def test_unknown_version_fails
    assert_fails sign(body.merge("v" => 2)), /unsupported receipt version/
  end

  def test_sha_mismatch_fails
    assert_fails sign(body.merge("sha" => "f" * 40)), /is not the head/
  end

  def test_wrong_obligation_fails
    assert_fails sign(body.merge("obligation" => "changed-tests")), /obligation/
  end

  def test_policy_digest_mismatch_fails
    assert_fails sign(body.merge("policy_digest" => "sha256:#{'0' * 64}")), /policy digest/
  end

  def test_failed_result_fails
    assert_fails sign(body.merge("result" => "FAIL")), /result is/
  end

  def test_skip_off_the_allowlist_fails
    b = body
    b["shards"][0]["skips"] = [ "test/x_test.rb#test_other" ]
    assert_fails sign(b), /skip not on the allowlist/
  end

  def test_allowlisted_skip_passes
    b = body
    b["shards"][0]["skips"] = [ "test/x_test.rb#test_skip_me" ]
    assert_empty check(sign(b))
  end

  def test_incomplete_shard_fails
    b = body
    b["shards"][1]["outcome"] = "INCOMPLETE"
    assert_fails sign(b), /outcome "INCOMPLETE"/
  end

  def test_files_loaded_short_by_one_fails
    b = body
    b["shards"][1]["files_loaded"] = 56
    assert_fails sign(b), /loaded 116 files, manifest has 117/
  end

  def test_shard_under_the_run_floor_fails
    b = body
    b["shards"][0]["runs"] = 999
    assert_fails sign(b), /floor 1000/
  end

  def test_expired_receipt_fails
    assert_fails sign(body), /expired/, now: NOW + R::MAX_AGE_S
  end

  def test_receipt_from_the_future_fails
    assert_fails sign(body.merge("ended_at" => "2026-12-10T13:00:00Z")), /future/
  end

  def test_malformed_timestamp_fails
    assert_fails sign(body.merge("ended_at" => "yesterday")), /ISO 8601/
  end

  def test_malformed_hex_and_runner_fail
    assert_fails sign(body.merge("tree" => "xyz")), /tree is not 40 hex/
    assert_fails sign(body.merge("runner" => "laptop")), /runner/
  end

  def test_empty_shards_fail
    assert_fails sign(body.merge("shards" => [])), /shards is empty/
  end

  def test_parse_rejects_malformed_input
    assert_raises(R::Error) { R.parse("not json") }
    assert_raises(R::Error) { R.parse("[1]") }
    error = assert_raises(R::Error) { R.parse(JSON.generate(sign(body).except("sha"))) }
    assert_match(/missing sha/, error.message)
  end

  def test_verify_rejects_a_non_object
    assert_equal [ "receipt is not an object" ], check([])
  end
end
