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

  def test_every_spelling_of_gh_is_a_merge
    [ "g\\h pr merge 714 --admin", "g''h pr merge 714 --admin", '"gh" pr merge 714 --admin', "'g'h pr merge 714", "/opt/homebrew/bin/gh pr merge 714 --admin",
      "command gh pr merge 714", "env gh pr merge 714", "env GH_REPO=o/r gh pr merge 714" ].each do |command|
      assert_equal :merge, parse(command).kind, command
    end
    assert_equal "o/r", parse("env GH_REPO=o/r gh pr merge 714").repo
    assert_equal "acme/governed", parse("gh pr merge 714 -R acme/governed -sb '--repo=acme/ungoverned' --admin").repo
    assert_equal "714", MergeCommand.positional(parse("gh pr merge --body '-R' 714 --squash --admin").args)
    assert_equal "acme/governed", parse("gh pr merge 714 -sR acme/governed --admin").repo
    assert_equal "acme/governed", parse("gh pr merge 714 -R acme/governed --body '--repo=acme/ungoverned' --squash --admin").repo
  end

  def test_a_comment_carries_no_arguments
    result = parse("gh pr merge 714 --admin # --match-head-commit #{SHA}")
    assert_equal :merge, result.kind
    assert_equal [ "714", "--admin" ], result.args
    assert_equal :none, parse("echo hi # gh pr merge 5").kind
    assert_equal [ "5", "a#b" ], parse("gh pr merge 5 a#b").args, "a # inside a word is not a comment"
    assert_equal [ "5", "#x" ], parse("gh pr merge 5 '#x'").args, "a quoted # is not a comment"
  end

  def test_the_api_merge_endpoint_with_a_query_string_a_slash_or_a_fragment
    [ "gh api -X PUT repos/o/r/pulls/714/merge?merge_method=squash", "gh api -X PUT repos/o/r/pulls/714/merge/", "gh api repos/o/r/pulls/714/merge#x",
      "gh api -X PUT /repos/o/r/pulls/714/merge" ].each { |command| assert_equal :api_merge, parse(command).kind, command }
    assert_equal :none, parse("gh api repos/o/r/pulls/714/merged").kind
    assert_equal :none, parse("gh api repos/o/r/pulls/714/mergeable").kind
  end

  def test_a_graphql_query_read_from_a_file_is_opaque
    [ "gh api graphql -F query=@q.gql", "gh api graphql -f query=@q.gql", "gh api graphql --input q.json" ].each do |command|
      assert_equal :api_opaque, parse(command).kind, command
    end
    assert_equal :none, parse("gh api graphql -f query='{ viewer { login } }'").kind
  end

  def test_a_command_word_built_at_run_time_with_pr_and_merge_is_unparseable
    [ "x=gh; $x pr merge 714 --admin", "gh pr $'merge' 714", "$GH pr merge 5", "`which gh` pr merge 5", "gh pr ${M} 5 # merge" ].each do |command|
      kind = parse(command).kind
      assert_includes %i[unparseable compound], kind, command
    end
    assert_equal :unparseable, parse("x=gh; $x pr merge 714").kind
    assert_equal :unparseable, parse("gh pr $'merge' 714").kind
    assert_equal :none, parse("gh pr view $PR").kind
    assert_equal :none, parse("echo $HOME pr merge").kind
  end

  def test_a_quoted_plain_path_may_lead_with_cd
    assert_equal :merge, parse('cd "/tmp/my dir" && gh pr merge 5 --squash').kind
    assert_equal :merge, parse("cd '/tmp/my dir' && gh pr merge 5").kind
    [ 'cd "/tmp/$X" && gh pr merge 5', 'cd "/tmp/`pwd`" && gh pr merge 5', 'cd "$(pwd)" && gh pr merge 5' ].each do |command|
      assert_equal :compound, parse(command).kind, command
    end
  end

  def test_a_redirection_is_refused_deliberately_including_a_bare_2_and_1
    [ "gh pr merge 5 2>&1", "gh pr merge 5 > out", "gh pr merge 5 >> out", "gh pr merge 5 < in", "gh pr merge 5 &> out" ].each do |command|
      assert_equal :compound, parse(command).kind, command
    end
    assert_equal :merge, parse("gh pr merge 5 --body 'a > b'").kind, "inside quotes it is text"
  end
end
