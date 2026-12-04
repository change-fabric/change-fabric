# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require_relative "git_fixture"
require_relative "support/pr_git_fixture"
require_relative "../scripts/approval_console"

# `request --type carve-out --bind-patch` signs the patch fingerprint computed
# from the same local change as the file list; without the flag the body is the
# head-bound file list alone (git fixture repo, no network).
class ApprovalConsoleBindPatchTest < Minitest::Test
  include PrGitFixture

  def setup
    @dir = File.realpath(Dir.mktmpdir)
    @home = ENV["HOME"]
    ENV["HOME"] = File.join(@dir, "home").tap { |h| FileUtils.mkdir_p(h) }
    @fx = build_pr_fixture(@dir, base: { "lib.txt" => (1..9).map { |n| "l#{n}\n" }.join }, pr_files: { "lib.txt" => (1..9).map { |n| n == 5 ? "five\n" : "l#{n}\n" }.join })
  end

  def teardown
    ENV["HOME"] = @home
    FileUtils.remove_entry(@dir)
  end

  # gh answering the PR view and the API's base ref; `views` counts the reads.
  def gh
    api = fake_api(@fx)
    lambda do |*args|
      next api.call(*args) if args.first == "api"

      JSON.generate("headRefOid" => @fx[:head_sha], "baseRefName" => "main", "title" => "Edit lib")
    end
  end

  def attrs(**opts)
    ApprovalConsoleCli.carve_out_attrs({ pr_url: PrGitFixture::PR_URL, summary: "s", profile: nil, **opts }, gh, @fx[:origin])
  end

  def test_the_flag_adds_the_fingerprint_computed_from_the_same_local_change
    body = attrs(bind_patch: true)
    assert_match(/\A\h{64}\z/, body["patch_sha256"])
    assert_equal [ "lib.txt" ], body["files"]
    change = ChangePrFacts.local_change(url: PrGitFixture::PR_URL, head_sha: @fx[:head_sha], base_branch: "main", remote_url: @fx[:origin],
                                        gh: fake_api(@fx), patch: true)
    assert_equal ChangePrFacts.patch_sha256(change), body["patch_sha256"]
  end

  def test_without_the_flag_the_body_has_no_fingerprint
    refute attrs.key?("patch_sha256")
  end

  def test_a_diff_with_no_fingerprint_leaves_the_field_out
    git!(@fx[:origin], "checkout", "-q", "pr")
    File.binwrite(File.join(@fx[:origin], "blob.bin"), "a\0b\1")
    git!(@fx[:origin], "add", "-A")
    git!(@fx[:origin], "commit", "-q", "-m", "bin")
    @fx[:head_sha] = git!(@fx[:origin], "rev-parse", "HEAD")
    git!(@fx[:origin], "checkout", "-q", "main")
    refute attrs(bind_patch: true).key?("patch_sha256")
  end

  def test_the_flag_belongs_to_the_carve_out_type
    refusal = ApprovalConsoleCli.shared_refusal({ type: "release", tag: "skills/v1", ttl: 3600, bind_patch: true })
    assert_match(/--bind-patch belongs to --type carve-out/, refusal)
  end
end
