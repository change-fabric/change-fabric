# frozen_string_literal: true

require_relative "test_helpers"
require_relative "#{SKILL_SCRIPTS}/change_tag_refs"

class ChangeTagRefsTest < Minitest::Test
  def setup
    @origin = Dir.mktmpdir
    @repo = Dir.mktmpdir
    GitFixture.git_init(@origin, "--bare")
    GitFixture.git_init(@repo, "-b", "main")
    git(@repo, "config", "user.email", "test@example.com")
    git(@repo, "config", "user.name", "Test")
    git(@repo, "remote", "add", "origin", @origin)
    write_file("app.txt", "one")
    git(@repo, "add", "app.txt")
    git(@repo, "commit", "-q", "-m", "initial")
    git(@repo, "push", "-q", "origin", "main")
  end

  def teardown
    FileUtils.remove_entry(@origin)
    FileUtils.remove_entry(@repo)
  end

  def git(dir, *args) = GitFixture.git(dir, *args)
  def write_file(name, contents) = File.write(File.join(@repo, name), contents)
  def head_sha = git(@repo, "rev-parse", "HEAD").strip

  def test_explicit_refspec_resolves_to_the_pointed_at_commit
    git(@repo, "tag", "-a", "staging/v1.4.0", "-m", "release")
    pairs = ChangeTagRefs.from_push("git push origin staging/v1.4.0", @repo)
    assert_equal [ [ "staging/v1.4.0", head_sha ] ], pairs
  end

  def test_refs_tags_form_strips_the_prefix
    git(@repo, "tag", "v2.0.0")
    pairs = ChangeTagRefs.from_push("git push origin refs/tags/v2.0.0", @repo)
    assert_equal [ [ "v2.0.0", head_sha ] ], pairs
  end

  def test_tag_keyword_form_is_resolved
    git(@repo, "tag", "v3.0.0")
    pairs = ChangeTagRefs.from_push("git push origin tag v3.0.0", @repo)
    assert_equal [ [ "v3.0.0", head_sha ] ], pairs
  end

  def test_src_dst_refspec_takes_the_destination_name_and_the_source_commit
    git(@repo, "checkout", "-q", "-b", "release-branch")
    write_file("app.txt", "two")
    git(@repo, "commit", "-q", "-am", "release commit")
    release_sha = git(@repo, "rev-parse", "HEAD").strip

    pairs = ChangeTagRefs.from_push("git push origin release-branch:refs/tags/production/v1.0.0", @repo)
    assert_equal [ [ "production/v1.0.0", release_sha ] ], pairs
  end

  def test_annotated_tag_resolves_to_the_commit_not_the_tag_object
    git(@repo, "tag", "-a", "v1.0.0", "-m", "annotated")
    pairs = ChangeTagRefs.from_push("git push origin v1.0.0", @repo)
    assert_equal [ [ "v1.0.0", head_sha ] ], pairs
  end

  def test_a_positional_that_is_not_a_real_tag_resolves_to_nothing
    pairs = ChangeTagRefs.from_push("git push origin main", @repo)
    assert_empty pairs
  end

  def test_tags_flag_publishes_every_local_tag_not_already_on_the_remote
    git(@repo, "tag", "v1.0.0")
    git(@repo, "tag", "v2.0.0")
    git(@repo, "push", "-q", "origin", "v1.0.0")

    pairs = ChangeTagRefs.from_push("git push origin --tags", @repo)
    assert_equal [ [ "v2.0.0", head_sha ] ], pairs
  end

  def test_follow_tags_flag_publishes_reachable_annotated_tags_not_on_the_remote
    git(@repo, "tag", "-a", "v1.0.0", "-m", "one")
    git(@repo, "tag", "unreachable-lightweight")

    pairs = ChangeTagRefs.from_push("git push origin --follow-tags", @repo)
    assert_equal [ [ "v1.0.0", head_sha ] ], pairs
  end

  def names(command) = ChangeTagRefs.from_push(command, @repo).map(&:first).sort

  def test_wildcard_and_mirror_pushes_list_every_new_tag
    git(@repo, "tag", "v1")
    git(@repo, "tag", "old")
    git(@repo, "push", "-q", "origin", "old")
    [ "origin 'refs/tags/*'", "origin 'refs/tags/v*:refs/tags/v*'", "origin 'refs/*:refs/*'", "origin tag 'v*'",
      "--mirror", "--mirror origin", "--mirr origin", "--tag origin", "--all --tags", "origin main 'refs/tags/*' 2>&1" ].each do |args|
      assert_equal %w[v1], names("git push #{args}"), args
    end
    assert_equal %w[rel/1], names("git push origin 'refs/tags/v*:refs/tags/rel/*'")
    assert_equal %w[main], names("git push origin 'refs/heads/*:refs/tags/*'")
    assert_empty names("git push origin 'refs/heads/*'")
    assert_empty names("git push --all origin")
    assert_equal %w[v1], names("git push origin main && git push origin 'refs/tags/*'")
  end

  def test_a_forced_push_lists_moved_tags_and_a_plain_one_does_not
    git(@repo, "tag", "same")
    git(@repo, "tag", "-a", "moved", "-m", "one")
    git(@repo, "push", "-q", "origin", "same", "moved")
    git(@repo, "commit", "-q", "--allow-empty", "-m", "two")
    git(@repo, "tag", "-f", "-a", "moved", "-m", "two")
    [ "--force --tags origin", "-f --tags origin", "-uf origin --tags", "--force-with-lease --tags origin", "origin '+refs/tags/*:refs/tags/*'",
      "--mirror origin", "origin +moved", "origin +HEAD:refs/tags/moved", "origin tags/moved" ].each do |args|
      assert_includes [ %w[moved], %w[moved tags/moved] ], names("git push #{args}"), args
    end
    assert_empty names("git push --tags origin")
    assert_empty names("git push origin 'refs/tags/*'")
  end

  def test_git_config_that_adds_tags_to_a_push_is_read
    git(@repo, "tag", "-a", "v1", "-m", "one")
    assert_empty names("git push")
    assert_empty names("git push origin main")
    { "push.followTags" => "true", "remote.origin.push" => "refs/tags/*", "remote.origin.mirror" => "true" }.each do |key, value|
      assert_equal %w[v1], names("git -c '#{key}=#{value}' push"), key
      git(@repo, "config", key, value)
      assert_equal %w[v1], names("git push"), key
      assert_equal %w[v1], names("git push origin > log"), key
      git(@repo, "config", "--unset", key)
    end
    git(@repo, "config", "push.followTags", "true")
    assert_equal %w[v1], names("git push origin main")
    assert_empty names("git push --no-follow-tags origin main")
  end

  def test_follow_tags_reads_what_is_pushed_not_only_head
    git(@repo, "checkout", "-q", "-b", "side")
    git(@repo, "commit", "-q", "--allow-empty", "-m", "side")
    git(@repo, "tag", "-a", "v1", "-m", "one")
    git(@repo, "checkout", "-q", "main")
    assert_empty names("git push --follow-tags origin main")
    [ "origin side", "origin 'refs/heads/*'", "--all origin" ].each { |args| assert_equal %w[v1], names("git push --follow-tags #{args}"), args }
  end

  # git also follows tags on what the remote already has, whatever is pushed.
  def test_follow_tags_reads_what_the_remote_already_has
    git(@repo, "checkout", "-q", "-b", "side")
    git(@repo, "commit", "-q", "--allow-empty", "-m", "side")
    git(@repo, "tag", "-a", "v1", "-m", "one")
    assert_empty names("git push --follow-tags origin main")
    git(@repo, "push", "-q", "origin", "side")
    assert_equal %w[v1], names("git push --follow-tags origin main")
    assert_equal %w[v1], names("git -c push.followTags=true push origin main")
    # An object only the remote has is no tip here.
    git(@origin, "update-ref", "refs/heads/theirs", git(@origin, "-c", "user.name=t", "-c", "user.email=t@e.x", "commit-tree", "-m", "x", "side^{tree}").strip)
    assert_equal %w[v1], names("git push --follow-tags origin main")
    git(@repo, "push", "-q", "origin", "v1")
    assert_empty names("git push --follow-tags origin main")
  end

  def test_a_push_of_a_tag_the_same_command_creates_raises
    git(@repo, "tag", "old")
    [ "git tag v2 && git push origin v2", "git tag v2; git push --tags origin", "git tag -a v2 -m x && git push origin main --follow-tags",
      "git tag -am 'x' v2 && git push origin v2:refs/tags/v2", "git tag v2 && git push --mirror", "git tag v2 && git push origin 'refs/tags/*'",
      "git tag -f old && git push -f origin old", "git tag \"$T\" && git push origin \"$T\"", "T=v2; git tag $T; git push origin v2",
      "git tag -m -d v2 && git push origin tag v2" ].each do |command|
      error = assert_raises(ChangeTagRefs::Unexpandable, command) { names(command) }
      assert_match(/Create the tag in a separate command first/, error.message)
    end
  end

  def test_a_command_that_creates_no_tag_or_pushes_none_does_not_raise
    git(@repo, "tag", "old")
    [ "git tag v2 && git push origin main", "git tag v2 && git push origin 'refs/heads/*'", "git tag v2 && git push origin HEAD:refs/heads/new",
      "git tag -d v2; git push origin main", "git tag v2 && git push origin --delete gone" ].each { |command| assert_empty names(command).grep_v(%r{\Arefs/heads/}), command }
    [ "git tag -l 'v*'", "git tag", "git tag > list", "git tag -n3 old", "git tag --sort=refname", "git tag --points-at HEAD", "git tag -d gone" ].each do |command|
      assert_equal %w[old], names("#{command}; git push --tags origin"), command
    end
  end

  def test_the_push_url_says_which_tags_are_there
    git(@repo, "tag", "v1")
    git(@repo, "push", "-q", "origin", "v1")
    empty = Dir.mktmpdir
    GitFixture.git_init(empty, "--bare")
    git(@repo, "config", "remote.origin.pushurl", empty)
    assert_equal %w[v1], names("git push --tags origin")
  ensure
    FileUtils.remove_entry(empty)
  end

  def test_a_wildcard_with_shell_syntax_raises
    assert_raises(ChangeTagRefs::Unexpandable) { ChangeTagRefs.from_push('git push origin "refs/tags/$X*"', @repo) }
    assert_raises(ChangeTagRefs::Unexpandable) { names('git push origin "+${X}*"') }
    assert_empty names('git push origin "refs/heads/$X*"')
    assert_empty names("cat > n.md <<'E'\nAfter git push the `refs/*` list is read, **`CI`** runs.\nE")
  end

  def test_gh_release_create_resolves_an_existing_tag
    git(@repo, "tag", "v9.0.0")
    pairs = ChangeTagRefs.from_gh_release("gh release create v9.0.0", @repo)
    assert_equal [ [ "v9.0.0", head_sha ] ], pairs
  end

  def test_gh_release_create_falls_back_to_head_when_the_tag_does_not_exist_yet
    pairs = ChangeTagRefs.from_gh_release("gh release create v10.0.0", @repo)
    assert_equal [ [ "v10.0.0", head_sha ] ], pairs
  end

  def test_gh_release_create_honors_an_explicit_target
    git(@repo, "checkout", "-q", "-b", "release-branch")
    write_file("app.txt", "three")
    git(@repo, "commit", "-q", "-am", "target commit")
    target_sha = git(@repo, "rev-parse", "HEAD").strip

    pairs = ChangeTagRefs.from_gh_release("gh release create v11.0.0 --target release-branch", @repo)
    assert_equal [ [ "v11.0.0", target_sha ] ], pairs
  end

  def test_gh_release_option_values_are_not_the_tag
    git(@repo, "tag", "v2")
    [ "create --title 'Two' v2", "create -t Two -n notes v2", "create -dt Two v2", "create --notes-file n.md v2", "create --title=Two v2", "new v2",
      "new --notes-start-tag v1 --discussion-category c -R o/r v2" ].each do |args|
      assert_equal [ [ "v2", head_sha ] ], ChangeTagRefs.for_command("gh release #{args}", @repo), args
    end
    git(@repo, "checkout", "-q", "-b", "feat")
    git(@repo, "commit", "-q", "--allow-empty", "-m", "feat")
    feat = head_sha
    git(@repo, "checkout", "-q", "main")
    [ "--target feat v3", "--target=feat v3" ].each { |args| assert_equal [ [ "v3", feat ] ], ChangeTagRefs.for_command("gh release create #{args}", @repo) }
  end

  def test_for_command_dispatches_push_and_release_create
    git(@repo, "tag", "v12.0.0")
    assert_equal [ [ "v12.0.0", head_sha ] ], ChangeTagRefs.for_command("git push origin v12.0.0", @repo)
    assert_equal [ [ "v12.0.0", head_sha ] ], ChangeTagRefs.for_command("gh release create v12.0.0", @repo)
  end

  def test_for_command_returns_nothing_for_an_unrelated_command
    assert_empty ChangeTagRefs.for_command("gh pr view 12", @repo)
  end

  def test_unresolvable_repo_fails_open_to_empty
    assert_empty ChangeTagRefs.from_push("git push origin v1.0.0", "/no/such/repo")
  end
end
