# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../scripts/ready_bar"

# ReadyBar.check: the unmet items that keep a carve-out or release request
# from reaching the phone. Every fact comes from a stub source, so each test
# names the one fact that is off and the one line it must produce.
class ReadyBarTest < Minitest::Test
  HEAD = "a" * 40
  PR = "https://github.com/acme/widgets/pull/7"
  READY_PR = { state: "OPEN", ci: "passed", clean: true, unresolved_threads: 0, head: HEAD, base: "main" }.freeze

  def setup
    @root = Dir.mktmpdir
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def via(pr: {}, commit_ci: "passed", ci_local: false, change_pass: true, ancestor: true, seen: [])
    ReadyBar::Sources.new(pr: ->(_url) { READY_PR.merge(pr) }, commit_ci: ->(_root, _sha) { commit_ci }, ci_local: ->(_sha) { ci_local },
                          change_pass: lambda { |_root, sha, profile, apps|
                            seen << [ sha, profile, apps ]
                            change_pass
                          }, ancestor: ->(_root, _sha, _branch) { ancestor })
  end

  def carve_out(sha: HEAD, **facts) = ReadyBar.check(@root, type: "carve-out", pr_url: PR, sha: sha, via: via(**facts))

  def release(**facts) = ReadyBar.check(@root, type: "release", tag: "skills/v1.0.0", sha: HEAD, via: via(**facts))

  def write_policy(rule)
    File.write(File.join(@root, "CHANGE.md"), "---\nchange_policy:\n  promotion:\n    tag:skills/v*: #{rule}\n---\n\nbody\n")
  end

  def test_a_carve_out_at_the_bar_has_no_unmet_item
    assert_empty carve_out
  end

  def test_a_closed_pr_is_unmet
    assert_equal [ "PR is MERGED, not OPEN" ], carve_out(pr: { state: "MERGED" })
  end

  def test_a_head_other_than_the_signed_sha_is_unmet
    assert_equal [ "PR head aaaaaaa is not the signed sha bbbbbbb" ], carve_out(sha: "b" * 40)
  end

  def test_a_nil_sha_means_the_pr_head
    seen = []
    assert_empty ReadyBar.check(@root, type: "carve-out", pr_url: PR, sha: nil, via: via(seen: seen))
    assert_equal HEAD, seen.first.first
  end

  def test_red_github_ci_without_a_ci_local_pass_is_unmet
    assert_equal [ "CI is failed at aaaaaaa and no ci_local PASS is recorded for it" ], carve_out(pr: { ci: "failed" })
  end

  def test_red_github_ci_with_a_ci_local_pass_at_head_meets_the_bar
    assert_empty carve_out(pr: { ci: "failed" }, ci_local: true)
  end

  def test_a_merge_state_other_than_clean_is_unmet
    assert_equal [ "merge state is not CLEAN" ], carve_out(pr: { clean: false })
  end

  def test_unresolved_threads_are_unmet
    assert_equal [ "2 unresolved review thread(s)" ], carve_out(pr: { unresolved_threads: 2 })
  end

  def test_a_missing_cf_change_pass_is_unmet
    assert_equal [ "no cf:change pass recorded at aaaaaaa" ], carve_out(change_pass: false)
  end

  def test_unreadable_github_facts_are_one_unmet_item
    broken = ReadyBar::Sources.new(pr: ->(_url) { raise Triage::GhLive::Unavailable, "gh: timed out" })
    assert_equal [ "GitHub facts for the PR are unreadable (gh: timed out)" ], ReadyBar.check(@root, type: "carve-out", pr_url: PR, sha: HEAD, via: broken)
  end

  def test_a_release_at_the_bar_has_no_unmet_item
    write_policy("{ require_trunk_ancestor: main, profile: release }")
    seen = []
    assert_empty ReadyBar.check(@root, type: "release", tag: "skills/v1.0.0", sha: HEAD, via: via(seen: seen))
    assert_equal [ [ HEAD, "release", nil ] ], seen
  end

  def test_a_release_commit_off_the_trunk_is_unmet
    write_policy("{ require_trunk_ancestor: main }")
    assert_equal [ "commit aaaaaaa is not an ancestor of main" ], release(ancestor: false)
  end

  def test_a_release_trunk_that_cannot_be_resolved_is_unmet
    write_policy("{ require_trunk_ancestor: main }")
    assert_equal [ "trunk main cannot be resolved to check that aaaaaaa is on it" ], release(ancestor: nil)
  end

  def test_a_release_without_green_ci_or_a_ci_local_pass_is_unmet
    assert_equal [ "CI is pending at aaaaaaa and no ci_local PASS is recorded for it" ], release(commit_ci: "pending")
  end

  def test_a_release_with_a_ci_local_pass_at_its_commit_meets_the_bar
    assert_empty release(commit_ci: "unknown", ci_local: true)
  end

  def test_a_release_without_a_cf_change_pass_is_unmet
    assert_equal [ "no cf:change pass recorded at aaaaaaa" ], release(change_pass: false)
  end

  def test_other_types_are_not_checked
    assert_empty ReadyBar.check(@root, type: "override", sha: HEAD, via: ReadyBar::Sources.new)
  end
end
