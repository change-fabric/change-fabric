# frozen_string_literal: true

require "json"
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

  # A merge that would run is refused or read as one plain merge; a merge that
  # is only mentioned (data in a heredoc, a pattern, a message, a name) is not a
  # merge at all. Each row is [command, expected kind].
  MERGE = "gh pr merge"
  EXECUTES = {
    "#{MERGE} 1 --squash" => :merge,
    "cd /x && #{MERGE} 1" => :merge,
    "echo x; #{MERGE} 1" => :compound,
    "grep foo f && #{MERGE} 1" => :compound,
    "cat > f <<'EOF'\nnotes\nEOF\n#{MERGE} 1" => :compound,
    "cat > f <<'EOF'\n#{MERGE} 9\nEOF\n#{MERGE} 1" => :compound,
    "echo 1 | xargs #{MERGE}" => :compound,
    "cat <<'EOF' | bash\n#{MERGE} 1\nEOF" => :unparseable,
    "cat <<'EOF' | xargs sh -c\n#{MERGE} 1\nEOF" => :unparseable,
    "bash <<'EOF'\n#{MERGE} 1\nEOF" => :unparseable,
    "sh <<EOF\n#{MERGE} 1\nEOF" => :unparseable,
    "ruby <<'EOF'\nsystem('#{MERGE} 1')\nEOF" => :unparseable,
    "python3 - <<'EOF'\nimport os; os.system('#{MERGE} 1')\nEOF" => :unparseable,
    "node <<'EOF'\nrequire('child_process').execSync('#{MERGE} 1')\nEOF" => :unparseable,
    "cat > f <<EOF\n$(#{MERGE} 1)\nEOF" => :unparseable,
    "cat > f <<EOF\n`#{MERGE} 1`\nEOF" => :unparseable,
    "bash -c '#{MERGE} 1'" => :unparseable,
    "eval '#{MERGE} 1'" => :unparseable,
    "$(echo gh) pr merge 1" => :unparseable,
    "`echo gh` pr merge 1" => :unparseable,
    "(#{MERGE} 1)" => :unparseable,
    "(g''h pr merge 1)" => :unparseable,
    "echo '#{MERGE} 1' | bash" => :unparseable,
    "printf '#{MERGE} 1' | sh" => :unparseable,
    "echo '#{MERGE} 1' | tee >(bash)" => :unparseable,
    "echo '#{MERGE} 1' | xargs -I{} sh -c {}" => :unparseable,
    "gh pr \"$(echo merge)\" 1" => :unparseable,
    "gh pr me$(echo rge) 1" => :unparseable,
    "gh pr $(printf mer)ge 1" => :unparseable,
    "(gh pr m*ge 1)" => :unparseable,
    "gh pr ${m}erge 1" => :unparseable
  }.freeze

  # The shapes main refused that are only a mention: a lone PR body or commit
  # message from a heredoc, a grep pattern, a branch name holding the word.
  ALLOWED_SHAPES = [
    "cat > /tmp/body.md <<'EOF'\nAfter review, run #{MERGE} 7 --squash.\nEOF",
    "git commit -F - <<'EOF'\nDocument when to #{MERGE}\nEOF",
    "gh pr create --title t --body-file - <<'EOF'\nRun #{MERGE} only after review\nEOF",
    "grep -rn '#{MERGE}' scripts",
    "git worktree add ../x -b fix/guard-merge-mentions origin/fix/guard-merge-mentions && gh pr view 7"
  ].freeze

  # A heredoc body dropped as data that the rest of the command (or a reader
  # opener that stores it where the shell can run it) runs afterwards. Each is
  # refused, as on main.
  RUN_LATER = [
    "cat > x.sh <<'E'\n#{MERGE} 1\nE\nbash x.sh",
    "cat > x.sh <<'E'\n#{MERGE} 1\nE\nchmod +x x.sh && ./x.sh",
    "cat > x.sh <<'E'\n#{MERGE} 1\nE\n. x.sh",
    "cat > x <<'E'\n#{MERGE} 1\nE\ncat x | sh",
    "cat > x <<'E'\n#{MERGE} 1\nE\ncp x y.sh && bash y.sh",
    "cat > x.sh <<'E'\n#{MERGE} 1\nE\nchmod +x x.sh; nohup ./x.sh",
    "cat > x.sh <<'E' && bash x.sh\n#{MERGE} 1\nE",
    "read -r c <<'E'\n#{MERGE} 1\nE\n$c",
    "read -r c <<'E'\n#{MERGE} 1\nE",
    "c=$(cat <<'E'\n#{MERGE} 1\nE\n)\n$c",
    "mapfile -t c <<'E'\n#{MERGE} 1\nE\n\"${c[@]}\"",
    "cat > Makefile <<'E'\nall:\n\t#{MERGE} 1\nE\nmake",
    "cat > x.rb <<'E'\nsystem('#{MERGE} 1')\nE\nruby x.rb",
    "cat > x.py <<'E'\nimport os; os.system('#{MERGE} 1')\nE\npython3 x.py",
    "git commit -m \"$(cat <<'EOF'\nRun #{MERGE} only after review\nEOF\n)\""
  ].freeze

  # A lone segment whose own command runs its stdin, or a data command behind a
  # wrapper, an alias, a global option or an unresolved path. Only the data-only
  # allowlist reads a body as data, so each is refused, as on main.
  STDIN_RUNNERS = [
    "ssh localhost <<'E'\n#{MERGE} 1\nE",
    "su someone <<'E'\n#{MERGE} 1\nE",
    "script -q /dev/null <<'E'\n#{MERGE} 1\nE",
    "tcsh <<'E'\n#{MERGE} 1\nE",
    "csh <<'E'\n#{MERGE} 1\nE",
    "nu <<'E'\n#{MERGE} 1\nE",
    "irb <<'E'\nsystem('#{MERGE} 1')\nE",
    "R --no-save <<'E'\nsystem('#{MERGE} 1')\nE",
    "go run /dev/stdin <<'E'\npackage main\n// exec #{MERGE} 1\nE",
    "make -f - <<'E'\nall:\n\t#{MERGE} 1\nE",
    "psql <<'E'\n\\! #{MERGE} 1\nE",
    "sqlite3 <<'E'\n.shell #{MERGE} 1\nE",
    "gdb -batch <<'E'\nshell #{MERGE} 1\nE",
    "vim -es <<'E'\n!#{MERGE} 1\nE",
    "ed <<'E'\n!#{MERGE} 1\nE",
    "env cat > n.md <<'E'\n#{MERGE} 1\nE",
    "sudo tee n.md <<'E'\n#{MERGE} 1\nE",
    "command cat <<'E'\n#{MERGE} 1\nE",
    "nohup cat <<'E'\n#{MERGE} 1\nE",
    "time cat <<'E'\n#{MERGE} 1\nE",
    "/tmp/cat > n.md <<'E'\n#{MERGE} 1\nE",
    "./gh pr create --body-file - <<'E'\n#{MERGE} 1\nE",
    "git -c core.hooksPath=h commit -F - <<'E'\n#{MERGE} 1\nE",
    "git ci -F - <<'E'\n#{MERGE} 1\nE",
    "git commit -m x <<'E'\n#{MERGE} 1\nE",
    "gh pr create --body x <<'E'\n#{MERGE} 1\nE",
    "gh pr view --body-file - <<'E'\n#{MERGE} 1\nE",
    "PATH=/tmp/evil cat <<'E'\n#{MERGE} 1\nE",
    "PATH=/tmp/evil git commit -F - <<'E'\n#{MERGE} 1\nE",
    "DYLD_INSERT_LIBRARIES=/tmp/x.dylib cat <<'E'\n#{MERGE} 1\nE",
    "LD_PRELOAD=/tmp/x.so tee n.md <<'E'\n#{MERGE} 1\nE",
    "GIT_EXEC_PATH=/tmp/e git commit -F - <<'E'\n#{MERGE} 1\nE",
    "A=1 tee -a n.md <<'E'\n#{MERGE} 1\nE",
    "GH_HOST=example.com gh pr create --body-file - <<'E'\n#{MERGE} 1\nE"
  ].freeze

  # Each data-only command, with a body that mentions a merge.
  DATA_SINKS = [
    "cat <<'E'\n#{MERGE} 1\nE",
    "cat > n.md <<'E'\n#{MERGE} 1\nE",
    "tee n.md <<'E'\n#{MERGE} 1\nE",
    "git commit -F - <<'E'\n#{MERGE} 1\nE",
    "git commit --file=- <<'E'\n#{MERGE} 1\nE",
    "gh pr create --title t --body-file - <<'E'\n#{MERGE} 1\nE",
    "gh pr comment 7 --body-file=- <<'E'\n#{MERGE} 1\nE",
    "gh pr edit 7 --body-file - <<'E'\n#{MERGE} 1\nE",
    "gh issue create --title t --body-file - <<'E'\n#{MERGE} 1\nE",
    "gh issue comment 7 --body-file - <<'E'\n#{MERGE} 1\nE",
    "gh issue edit 7 --body-file - <<'E'\n#{MERGE} 1\nE"
  ].freeze

  # Every command main's merge_command and merge guard tests read as anything
  # but :none, with the kind main gave it.
  MAIN_KINDS = JSON.parse(File.read(File.expand_path("fixtures/merge_command/main_kinds.json", __dir__)))

  MENTIONS = [
    "cat > workflow.js <<'EOF'\nawait run('#{MERGE} 1 --squash')\nEOF",
    "cat > notes.md <<EOF\nnever #{MERGE} by hand\nEOF",
    "cat > notes.md <<'EOF'\ndon't #{MERGE} yet\nEOF",
    "tee plan.md <<'EOF'\n#{MERGE} 1\nEOF",
    *ALLOWED_SHAPES,
    "grep -rn '#{MERGE}' scripts",
    "grep -n 'pr merge' scripts/a.rb 2>/dev/null",
    "rg \"#{MERGE}\" .",
    "echo '#{MERGE} 1'",
    "printf '%s\\n' '#{MERGE} 1' > notes.txt",
    "git merge-base HEAD origin/main",
    "git merge-base a b > out",
    "git log --merges --oneline | head",
    "git branch --merged",
    "git worktree add ../x -b pr7 origin/fix/merge-x 2>/dev/null && gh pr view 7",
    "gh pr create --title t --body \"$(cat <<'EOF'\nRun the merge only after review\nEOF\n)\"",
    "gh pr view 7 --json files -q '.files[].path'",
    "gh pr list --search \"head:$BRANCH\"",
    "gh pr view \"$PR\" --json state",
    "gh pr checks ${PR:-7}"
  ].freeze

  def test_a_merge_that_would_execute_is_refused_or_read_as_one_plain_merge
    EXECUTES.each { |command, kind| assert_equal kind, parse(command).kind, command }
  end

  def test_a_merge_that_is_only_mentioned_is_not_a_merge
    MENTIONS.each { |command| assert_equal :none, parse(command).kind, command }
  end

  def test_a_body_the_command_can_run_later_is_refused
    RUN_LATER.each { |command| assert_includes %i[compound unparseable], parse(command).kind, command }
  end

  def test_a_lone_command_that_runs_its_stdin_is_refused
    STDIN_RUNNERS.each { |command| assert_includes %i[compound unparseable], parse(command).kind, command }
  end

  def test_each_data_only_command_reads_its_body_as_data
    (DATA_SINKS + ALLOWED_SHAPES).each { |command| assert_equal :none, parse(command).kind, command }
  end

  def test_git_or_gh_by_its_resolved_path_is_a_data_command
    gh = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "gh") }.find { |path| File.executable?(path) }
    skip "gh is not on PATH" unless gh
    assert_equal :none, parse("#{gh} pr create --body-file - <<'E'\n#{MERGE} 1\nE").kind
  end

  # Differential against main: every command main's tests did not pass keeps
  # main's kind, and every new refusal stays refused. The named allowed shapes
  # are the only commands that pass here and not on main.
  def test_main_refusals_are_unchanged_except_the_named_allowed_shapes
    MAIN_KINDS.each { |command, kind| assert_equal kind.to_sym, parse(command).kind, command }
    (MAIN_KINDS.keys + RUN_LATER + STDIN_RUNNERS - ALLOWED_SHAPES).each { |command| refute_equal :none, parse(command).kind, command }
  end
end
