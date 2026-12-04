# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require_relative "../scripts/change_carve_out_store"

# ChangeCarveOutStore keeps one verified receipt per exact key, and lookup
# returns it only for that key.
class ChangeCarveOutStoreTest < Minitest::Test
  REPO = "repo:github.com/acme/widgets"
  SHA = "b" * 40

  def setup
    @home = Dir.mktmpdir
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
  end

  def store = ChangeCarveOutStore.new

  def write(proof: { "kind" => "webauthn+totp" }) = store.record(repo: REPO, pr: "612", sha: SHA, proof: proof, policy_sha: "c" * 40, recorded_by: "t")

  def test_records_and_looks_up_the_exact_key
    write
    record = store.lookup(repo: REPO, pr: "612", sha: SHA)
    assert_equal [ "webauthn+totp", "c" * 40, "t" ], [ record.dig("proof", "kind"), record["policy_sha"], record["recorded_by"] ]
    assert store.path(repo: REPO, pr: "612", sha: SHA).start_with?(File.join(@home, ".claude", "cf", "change", "carve_outs"))
  end

  def test_the_patch_key_is_a_second_shape_that_never_answers_the_exact_key
    patch = "e" * 64
    store.record_patch(repo: REPO, pr: "612", patch_sha256: patch, proof: { "kind" => "k" }, policy_sha: "c" * 40, recorded_by: "t")
    assert_equal "k", store.lookup_patch(repo: REPO, pr: "612", patch_sha256: patch).dig("proof", "kind")
    assert_nil store.lookup_patch(repo: REPO, pr: "613", patch_sha256: patch)
    assert_nil store.lookup_patch(repo: "repo:github.com/acme/other", pr: "612", patch_sha256: patch)
    assert_nil store.lookup_patch(repo: REPO, pr: "612", patch_sha256: "f" * 64)
    assert_nil store.lookup(repo: REPO, pr: "612", sha: SHA)
    write
    assert_nil store.lookup_patch(repo: REPO, pr: "612", patch_sha256: SHA)
  end

  def test_another_sha_repo_or_pr_finds_nothing
    write
    assert_nil store.lookup(repo: REPO, pr: "612", sha: "d" * 40)
    assert_nil store.lookup(repo: "repo:github.com/acme/other", pr: "612", sha: SHA)
    assert_nil store.lookup(repo: REPO, pr: "613", sha: SHA)
  end

  def test_a_copied_file_does_not_satisfy_another_key
    write
    FileUtils.cp(store.path(repo: REPO, pr: "612", sha: SHA), store.path(repo: REPO, pr: "612", sha: "d" * 40))
    assert_nil store.lookup(repo: REPO, pr: "612", sha: "d" * 40)
  end

  def test_a_malformed_file_finds_nothing
    path = store.path(repo: REPO, pr: "612", sha: SHA)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "[not json")
    assert_nil store.lookup(repo: REPO, pr: "612", sha: SHA)
  end

  def test_a_new_receipt_replaces_the_old
    write
    write(proof: { "kind" => "webauthn+totp", "n" => 2 })
    assert_equal 2, store.lookup(repo: REPO, pr: "612", sha: SHA).dig("proof", "n")
  end
end
