# frozen_string_literal: true

require "minitest/autorun"
require_relative "../scripts/merge_command"

# What the merge guard learns from a Bash command: the plain merge and its own
# argv and repository, or a shape it must refuse.
class MergeCommandTest < Minitest::Test
  SHA = "b" * 40

  def parse(command) = MergeCommand.parse(command)

  def test_a_plain_merge_has_its_own_argv_and_no_repo
    result = parse("gh pr merge 714 --squash --admin --match-head-commit #{SHA}")
    assert_equal :merge, result.kind
    assert_equal [ "714", "--squash", "--admin", "--match-head-commit", SHA ], result.args
    assert_nil result.repo
  end

  def test_the_repository_comes_from_r_repo_or_gh_repo_in_every_position
    [ "gh pr merge -R o/r 714 --admin", "gh pr merge 714 --repo o/r", "gh pr merge 714 --repo=o/r", "gh pr merge 714 -Ro/r",
      "gh pr -R o/r merge 714 --admin", "gh pr --repo=o/r merge 714", "GH_REPO=o/r gh pr merge 714 --admin",
      "env GH_REPO=o/r gh pr merge 714" ].each do |command|
      result = parse(command)
      assert_equal :merge, result.kind, command
      assert_equal "o/r", result.repo, command
    end
  end

  def test_a_leading_cd_is_the_only_chaining_allowed
    assert_equal :merge, parse("cd /work/repo && gh pr merge 5 --squash").kind
    assert_equal :merge, parse("cd ../a && cd b && gh pr merge 5").kind
    [ "cd $HOME && gh pr merge 5", "cd /x; gh pr merge 5", "cd /x || gh pr merge 5", "git pull && gh pr merge 5", "cd /x && git push && gh pr merge 5" ].each do |command|
      assert_equal :compound, parse(command).kind, command
    end
  end

  def test_chaining_substitution_and_subshells_are_compound
    [ "echo --match-head-commit #{SHA}; git push origin evil:branch && gh pr merge 714 --squash --admin", "gh pr edit 5 --base x && gh pr merge 5",
      "gh pr merge 5 | tee out", "gh pr merge 5 &", "gh pr merge 5\ngit push", "gh pr merge 5 --body \"$(cat f)\"", "gh pr merge 5 --body `cat f`",
      "gh pr merge 5 --body <(cat f)" ].each do |command|
      assert_equal :compound, parse(command).kind, command
    end
    assert_equal :merge, parse("gh pr merge 5 --body 'a; b && $(c)'").kind, "inside single quotes is text"
  end

  def test_a_merge_it_cannot_read_is_unparseable
    [ "bash -c 'gh pr merge 5 --admin'", "sh -c \"gh pr merge 5\"", "eval 'gh pr merge 5'", "(gh pr merge 5)", "gh pr --unknown x merge 5" ].each do |command|
      assert_equal :unparseable, parse(command).kind, command
    end
  end

  def test_the_api_and_an_alias_are_recognised
    assert_equal :api_merge, parse("gh api -X PUT repos/o/r/pulls/5/merge").kind
    assert_equal :api_merge, parse("gh api --method PUT /repos/o/r/pulls/5/merge -f merge_method=squash").kind
    assert_equal :api_merge, parse("gh api graphql -f query='mutation { mergePullRequest(input: {}) { clientMutationId } }'").kind
    assert_equal :alias_merge, parse("gh alias set m 'pr merge'").kind
    assert_equal :alias_merge, parse("gh alias set --shell m 'gh pr merge $1 --admin'").kind
    assert_equal :none, parse("gh api repos/o/r/pulls/5/comments").kind
    assert_equal :none, parse("gh alias list").kind
  end

  def test_other_commands_are_not_merges
    [ "gh pr view 5", "gh pr edit 5 --body \"mentions gh pr merge in prose\"", "git merge main", "gh issue list" ].each do |command|
      assert_equal :none, parse(command).kind, command
    end
  end
end
