# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../scripts/change_pr_facts"

class ChangePrFactsTest < Minitest::Test
  URL = "https://github.com/acme/widgets/pull/7"

  def test_repo_id_comes_from_the_pr_url
    assert_equal "repo:github.com/acme/widgets", ChangePrFacts.repo_id(URL)
    assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.repo_id("https://example.com/not-a-pr") }
  end

  def test_head_reads_sha_base_and_title_and_refuses_an_incomplete_answer
    ok = ->(*) { JSON.generate("headRefOid" => "a" * 40, "baseRefName" => "main", "title" => "T") }
    assert_equal({ sha: "a" * 40, base: "main", title: "T" }, ChangePrFacts.head(URL, runner: ok))
    assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.head(URL, runner: ->(*) { JSON.generate("headRefOid" => "", "baseRefName" => "main", "title" => "T") }) }
    assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.head(URL, runner: ->(*) { "oops" }) }
  end
end

require "tmpdir"
require_relative "support/pr_git_fixture"

# The head-bound file list: computed locally for the exact head, never taken
# from the API (git fixture repos, no network).
class ChangePrFactsLocalChangeTest < Minitest::Test
  include PrGitFixture

  REMOTE = PrGitFixture::PR_REPO_URL

  def setup
    @dir = File.realpath(Dir.mktmpdir)
    @fx = build_pr_fixture(@dir)
  end

  def teardown = FileUtils.remove_entry(@dir)

  def change(head: @fx[:head_sha], base: "main", remote: REMOTE, **extra)
    ChangePrFacts.local_change(@fx[:checkout], head_sha: head, base_branch: base, remote: remote, **extra)
  end

  def test_lists_what_the_exact_head_changes_against_the_merge_base
    assert_equal [ "docs/a.md" ], change
  end

  def test_a_base_that_moved_on_does_not_list_its_own_changes
    git!(@fx[:origin], "checkout", "-q", "main")
    write_files!(@fx[:origin], "other.md" => "o\n")
    git!(@fx[:origin], "add", "-A")
    git!(@fx[:origin], "commit", "-q", "-m", "later")
    assert_equal [ "docs/a.md" ], change
  end

  def test_a_guardrail_file_present_only_in_the_real_head_is_listed
    git!(@fx[:origin], "checkout", "-q", "pr")
    write_files!(@fx[:origin], "scripts/change_merge_guard.rb" => "# changed\n")
    git!(@fx[:origin], "add", "-A")
    git!(@fx[:origin], "commit", "-q", "-m", "guard")
    real = git!(@fx[:origin], "rev-parse", "HEAD")
    assert_equal [ "docs/a.md", "scripts/change_merge_guard.rb" ], change(head: real)
    assert_equal [ "docs/a.md" ], change(head: @fx[:head_sha]), "an earlier head lists only its own changes"
  end

  def test_a_rename_lists_both_names
    git!(@fx[:origin], "checkout", "-q", "pr")
    git!(@fx[:origin], "mv", "README.md", "docs/readme.md")
    git!(@fx[:origin], "commit", "-q", "-m", "mv")
    assert_equal [ "README.md", "docs/a.md", "docs/readme.md" ], change(head: git!(@fx[:origin], "rev-parse", "HEAD"))
  end

  def test_an_unreachable_remote_fails_closed
    error = assert_raises(ChangePrFacts::Unreadable) { change(remote: File.join(@dir, "missing")) }
    assert_match(/fetch of main/, error.message)
  end

  def test_an_unfetchable_head_sha_fails_closed
    assert_raises(ChangePrFacts::Unreadable) { change(head: "e" * 40) }
  end

  def test_a_missing_base_branch_fails_closed
    assert_raises(ChangePrFacts::Unreadable) { change(base: "nope") }
  end

  def test_a_head_that_is_not_a_full_sha_or_a_base_that_is_not_a_branch_name_is_refused
    assert_raises(ChangePrFacts::Unreadable) { change(head: "HEAD") }
    assert_raises(ChangePrFacts::Unreadable) { change(head: @fx[:head_sha][0, 12]) }
    [ "", "-x", "main:refs/heads/x", "a b", "a..b" ].each do |bad|
      assert_raises(ChangePrFacts::Unreadable, bad.inspect) { change(base: bad) }
    end
  end

  def test_a_merge_base_that_is_not_an_ancestor_of_the_base_tip_is_refused
    unrelated = @fx[:head_sha]
    lying = lambda do |root, *args|
      next [ "#{unrelated}\n", true ] if args.first == "merge-base" && args.size == 3

      ChangePrFacts.run_git(root, *args).then { |out, ok| args[1] == "--is-ancestor" ? [ out, false ] : [ out, ok ] }
    end
    error = assert_raises(ChangePrFacts::Unreadable) { change(git: lying) }
    assert_match(/not an ancestor/, error.message)
  end

  def test_no_private_ref_is_left_behind_and_the_working_tree_is_untouched
    change
    assert_equal "", git!(@fx[:checkout], "for-each-ref", "refs/cf/merge-guard")
    assert_equal "", git!(@fx[:checkout], "status", "--porcelain")
  end
end
