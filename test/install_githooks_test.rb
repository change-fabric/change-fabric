# frozen_string_literal: true

require_relative "test_helpers"
require "open3"
require_relative "../install"

# install.rb sets core.hooksPath to the relative .githooks in the checkout's
# shared config; git resolves it per worktree, so each runs its own hook.
class InstallGithooksTest < Minitest::Test
  def setup
    @home = Dir.mktmpdir
    @work = Dir.mktmpdir
    @checkout = File.join(@work, "checkout")
    FileUtils.mkdir_p(@checkout)
    git(@checkout, "init", "-q", "-b", "main")
    git(@checkout, "config", "user.email", "t@example.com")
    git(@checkout, "config", "user.name", "t")
    write_hook(@checkout, "main")
    git(@checkout, "add", ".")
    git(@checkout, "commit", "-q", "--no-verify", "-m", "init")
  end

  def teardown
    FileUtils.remove_entry(@home)
    FileUtils.remove_entry(@work)
  end

  def git(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir, *args)
    assert status.success?, "git #{args.join(' ')}: #{out}"
    out
  end

  def write_hook(dir, marker)
    path = File.join(dir, ".githooks", "pre-commit")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "#!/usr/bin/env bash\necho \"hook:#{marker}\" >> \"#{File.join(@work, 'markers')}\"\n")
    FileUtils.chmod(0o755, path)
  end

  def install(hooks_repo: @checkout)
    paths = Install::Paths.new(repo: File.expand_path("..", __dir__), home: @home)
    capture_io { Install::Installer.new(paths: paths, ruby: "/usr/bin/ruby", hooks_repo: hooks_repo).install }
  end

  def test_hooks_path_is_the_relative_githooks
    install
    assert_equal ".githooks", git(@checkout, "config", "--get", "core.hooksPath").strip
    refute File.exist?(File.join(@home, ".claude", "cf", "githooks"))
  end

  def test_two_worktrees_each_run_their_own_hook
    install
    other = File.join(@work, "other")
    git(@checkout, "worktree", "add", "-q", "-b", "other", other)
    write_hook(other, "other")
    [ @checkout, other ].each_with_index do |dir, i|
      File.write(File.join(dir, "f#{i}.txt"), "x\n")
      git(dir, "add", "f#{i}.txt")
      git(dir, "commit", "-q", "-m", "c#{i}")
    end
    assert_equal [ "hook:main", "hook:other" ], File.readlines(File.join(@work, "markers"), chomp: true)
  end

  def test_without_a_hooks_repo_git_config_is_left_alone
    install(hooks_repo: nil)
    _out, status = Open3.capture2e("git", "-C", @checkout, "config", "--get", "core.hooksPath")
    refute status.success?
  end
end
