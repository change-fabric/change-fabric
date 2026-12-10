# frozen_string_literal: true

require "minitest/autorun"
require "timeout"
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

  # Each top-level field, changed in its own type after signing, breaks the
  # signature. v and key_id are exempt: a changed v is refused before the
  # signature check (test_unknown_version_fails), and a changed key_id selects
  # no pin (test_unknown_key_id_fails).
  TAMPERS = {
    "obligation" => "full-suite ", "repo" => "change-fabric/other", "sha" => "f" * 40, "tree" => "0" * 40,
    "base_sha" => "1" * 40, "policy_digest" => "sha256:#{'2' * 64}", "runner" => "ec2", "run_ref" => "i-0",
    "image_digest" => "sha256:#{'3' * 64}", "result" => "PASS ", "started_at" => "2026-12-10T10:00:01Z",
    "ended_at" => "2026-12-10T11:00:01Z",
    "env" => { "os" => "linux", "arch" => "arm64", "ruby" => "3.4", "node" => "22", "gemfile_lock" => "f", "package_lock" => "g" },
    "shards" => [ { "spec" => "1/1", "files_loaded" => 117, "runs" => 3000, "skips" => [], "outcome" => "PASS" } ]
  }.freeze

  def test_tampers_cover_every_signed_field_but_v_and_key_id
    assert_equal body.keys.sort - %w[v key_id], TAMPERS.keys.sort
  end

  TAMPERS.each do |field, value|
    define_method("test_tampered_#{field}_fails_the_signature") do
      assert_includes check(sign(body).merge(field => value)), "signature does not verify"
    end
  end

  def test_tampered_nested_shard_value_fails_the_signature
    receipt = sign(body)
    receipt["shards"][0]["runs"] = 9999
    assert_includes check(receipt), "signature does not verify"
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

  ENDED = Time.utc(2026, 12, 10, 11)

  def test_receipt_exactly_one_day_old_passes
    assert_empty check(sign(body), now: ENDED + 86_400)
  end

  def test_receipt_one_second_over_a_day_old_fails
    assert_fails sign(body), /expired/, now: ENDED + 86_401
  end

  def test_receipt_from_the_future_fails
    assert_fails sign(body.merge("ended_at" => "2026-12-10T13:00:00Z")), /future/
  end

  def test_malformed_timestamp_fails
    assert_fails sign(body.merge("ended_at" => "yesterday")), /ISO 8601/
  end

  def test_malformed_tree_fails
    assert_fails sign(body.merge("tree" => "xyz")), /tree is not 40 hex/
  end

  def test_malformed_sha_fails
    assert_fails sign(body.merge("sha" => "A" * 40)), /^sha is not 40 hex/, sha: "A" * 40
  end

  def test_malformed_base_sha_fails
    assert_fails sign(body.merge("base_sha" => "d" * 39)), /base_sha is not 40 hex/
  end

  def test_unknown_runner_fails
    assert_fails sign(body.merge("runner" => "laptop")), /runner "laptop" unknown/
  end

  def test_malformed_image_digest_fails
    assert_fails sign(body.merge("image_digest" => "sha256:abc")), /image_digest is malformed/
  end

  def test_ended_before_started_fails
    assert_fails sign(body.merge("started_at" => "2026-12-10T11:30:00Z")), /before started_at/
  end

  def test_non_hash_shard_fails
    assert_fails sign(body.merge("shards" => [ "1/1" ])), /a shard is not an object/
  end

  def test_runs_missing_fails
    b = body
    b["shards"][0].delete("runs")
    assert_fails sign(b), /ran nil/
  end

  def test_runs_not_an_integer_fails
    b = body
    b["shards"][0]["runs"] = "1500"
    assert_fails sign(b), /ran "1500"/
  end

  def test_files_loaded_missing_fails
    b = body
    b["shards"][0].delete("files_loaded")
    assert_fails sign(b), /files_loaded nil is not an integer/
  end

  def test_files_loaded_not_numeric_fails
    b = body
    b["shards"][0]["files_loaded"] = "60"
    assert_fails sign(b), /files_loaded "60" is not an integer/
  end

  # Hand-written bytes: keys sorted at every depth, no whitespace, '/' left
  # unescaped, non-ASCII kept as raw UTF-8.
  def test_canonical_bytes_of_a_full_receipt
    receipt = body.merge("repo" => "équipe/dépôt", "sig" => "ignored")
    receipt["shards"] = [ shard("1/1", 117) ]
    expected = '{"base_sha":"' + ("d" * 40) + '","ended_at":"2026-12-10T11:00:00Z",' \
               '"env":{"arch":"x86_64","gemfile_lock":"f","node":"22","os":"linux","package_lock":"g","ruby":"3.4"},' \
               '"image_digest":"sha256:' + ("e" * 64) + '","key_id":"arn:aws:kms:us-east-1:000000000000:key/test",' \
               '"obligation":"full-suite","policy_digest":"sha256:' + ("b" * 64) + '","repo":"équipe/dépôt",' \
               '"result":"PASS","run_ref":"arn:aws:codebuild:build/1","runner":"codebuild",' \
               '"sha":"' + ("a" * 40) + '","shards":[{"files_loaded":117,"outcome":"PASS","runs":1500,"skips":[],"spec":"1/1"}],' \
               '"started_at":"2026-12-10T10:00:00Z","tree":"' + ("c" * 40) + '","v":1}'
    assert_equal expected.b, R.canonical(receipt).b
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

  def with_shards(*shards) = sign(body.merge("shards" => shards))

  def test_total_runs_under_the_suite_floor_fail
    receipt = with_shards({ "spec" => "1/1", "files_loaded" => 117, "runs" => 1_000, "skips" => [], "outcome" => "PASS" })
    assert_fails receipt, /shards ran 1000, floor 2450/
  end

  def test_duplicate_shard_with_one_missing_fails
    assert_fails with_shards(shard("1/2", 60), shard("1/2", 57)), %r{do not cover 1\.\.2 once each}
  end

  def test_missing_shard_fails
    assert_fails with_shards(shard("1/3", 60), shard("2/3", 57)), %r{do not cover 1\.\.3 once each}
  end

  def test_mixed_totals_fail
    assert_fails with_shards(shard("1/2", 60), shard("2/3", 57)), /disagree on the total/
  end

  def test_malformed_spec_fails
    assert_fails with_shards(shard("1/2", 60), shard("two", 57)), /specs malformed/
  end

  def test_shard_zero_fails
    assert_fails with_shards(shard("0/2", 60), shard("2/2", 57)), /do not cover/
  end

  def test_shard_past_the_total_fails
    assert_fails with_shards(shard("1/2", 60), shard("3/2", 57)), /do not cover/
  end

  def test_huge_shard_total_is_refused_quickly
    receipt = with_shards(shard("1/1000000000", 117))
    problems = Timeout.timeout(2) { check(receipt) }
    assert problems.any? { |p| p.include?("over the cap of 64") }, problems.inspect
  end

  def test_sixty_five_shards_are_refused
    shards = (1..65).map { |i| { "spec" => "#{i}/65", "files_loaded" => i == 1 ? 53 : 1, "runs" => 1000, "skips" => [], "outcome" => "PASS" } }
    assert_fails with_shards(*shards), /shard total 65 is over the cap of 64/
  end

  def test_sixty_four_shards_are_accepted
    shards = (1..64).map { |i| { "spec" => "#{i}/64", "files_loaded" => i == 1 ? 54 : 1, "runs" => 1000, "skips" => [], "outcome" => "PASS" } }
    assert_empty check(with_shards(*shards))
  end

  def test_bad_signature_stops_before_the_field_checks
    assert_equal [ "signature does not verify" ], check(sign(body, OTHER).merge("sha" => "zz"))
  end
end
