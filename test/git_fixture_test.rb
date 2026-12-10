# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"
require_relative "git_fixture"

# The preloaded git_fixture turns off git's detached auto-maintenance, whose
# background process raced temp-repo removal in CI (Errno::ENOENT on
# .git/objects/maintenance.lock).
class GitFixtureTest < Minitest::Test
  def test_a_commit_in_a_temp_repo_starts_no_background_maintenance
    Dir.mktmpdir do |repo|
      GitFixture.git_init(repo)
      File.write(File.join(repo, "a.txt"), "a")
      GitFixture.git(repo, "add", "a.txt")
      env = { "GIT_TRACE" => "1", "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@t",
              "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@t" }
      out, status = Open3.capture2e(GitFixture::CLEAN_ENV.merge(env), "git", "-C", repo, "commit", "-qm", "x")
      assert_predicate status, :success?, out
      refute_match(/maintenance run|gc --auto/, out)
    end
  end

  def test_quiet_maintenance_appends_after_entries_already_set
    env = { "GIT_CONFIG_COUNT" => "1", "GIT_CONFIG_KEY_0" => "a.b", "GIT_CONFIG_VALUE_0" => "c" }
    GitFixture.quiet_maintenance!(env)
    assert_equal "3", env["GIT_CONFIG_COUNT"]
    assert_equal "a.b", env["GIT_CONFIG_KEY_0"]
    assert_equal %w[maintenance.auto gc.auto], [ env["GIT_CONFIG_KEY_1"], env["GIT_CONFIG_KEY_2"] ]
  end
end
