# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "home_fixture"
require_relative "../scripts/cf_secret_store"
require_relative "../scripts/test_run"

# Every test file runs with a private root as HOME and TMPDIR, so the secret
# store a test touches is never the machine's real one, and two workers or
# two runs never share a path.
class HomeFixtureTest < Minitest::Test
  TEST_DIR = __dir__
  REPO = File.expand_path("..", __dir__)
  FAKE = "sk-proj-#{'a' * 40}".freeze

  # A Ruby process outside this one's isolation: no owner pid, no worker.
  def fresh_env(extra = {})
    { HomeFixture::OWNER_VAR => nil, "CF_TEST_WORKER" => nil, "RUBYOPT" => nil }.merge(extra)
  end

  def test_home_and_the_secret_store_are_not_the_real_ones
    refute_equal HomeFixture::REAL_HOME, ENV.fetch("HOME")
    refute CfSecretStore.root.start_with?(File.join(HomeFixture::REAL_HOME, ".claude")), CfSecretStore.root
  end

  def test_this_file_runs_in_its_own_root
    root = HomeFixture.root_for(__FILE__)
    assert_match(/\Acf-test-#{Regexp.escape(HomeFixture.run_id)}-[\w.-]+-home_fixture\z/o, File.basename(root))
    assert_equal File.join(root, "home"), ENV.fetch("HOME")
    assert_equal File.join(root, "tmp"), Dir.tmpdir
    assert_empty HomeFixture::XDG_VARS.select { |name| ENV.key?(name) }
  end

  def test_two_concurrent_workers_of_one_run_get_different_roots
    script = 'print HomeFixture.root_for("a_test.rb"); STDOUT.flush; sleep 0.5'
    env = fresh_env(HomeFixture::RUN_ID_VAR => "1-abcdef01")
    workers = 2.times.map { Open3.popen3(env, RbConfig.ruby, "-I#{TEST_DIR}", "-rhome_fixture", "-e", script) }
    roots = workers.map do |stdin, out, err, wait|
      stdin.close
      [ out.read, err.read, wait.value ].tap { |_, e, st| assert st.success?, e }.first
    end
    assert_equal 2, roots.uniq.size, roots.inspect
    roots.each { |root| assert_match(%r{/cf-test-1-abcdef01-w\d+-a\z}, root) }
  end

  def test_two_worktrees_get_different_run_ids
    Dir.mktmpdir do |dir|
      main, other = File.join(dir, "main"), File.join(dir, "other")
      system("git", "init", "-q", main, exception: true)
      system("git", "-C", main, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x", exception: true)
      system("git", "-C", main, "worktree", "add", "-q", other, exception: true)
      script = "require #{File.join(REPO, 'scripts/test_run').dump}; print TestRun.run_id; STDOUT.flush; sleep 0.5"
      env = fresh_env(HomeFixture::RUN_ID_VAR => nil)
      runs = [ main, other ].map { |tree| Open3.popen3(env, RbConfig.ruby, "-e", script, chdir: tree) }
      ids = runs.map do |stdin, out, err, wait|
        stdin.close
        [ out.read, err.read, wait.value ].tap { |_, e, st| assert st.success?, e }.first
      end
      ids.each { |id| assert_match(/\A\d+-\h{8}\z/, id) }
      refute_equal ids.first, ids.last
    end
  end

  def test_the_runner_passes_the_run_id_and_the_preload_to_each_lane
    env = TestRun.lane_env("/repo", "42-deadbeef", { "RUBYOPT" => "-W0" })
    assert_equal "42-deadbeef", env.fetch("CF_TEST_RUN_ID")
    assert_equal "-W0 -I/repo/test -rgit_fixture", env.fetch("RUBYOPT")
    assert_equal "-I/repo/test -rgit_fixture", TestRun.lane_env("/repo", "1-00000000", {}).fetch("RUBYOPT")
  end

  # A child Ruby process started with the runner's RUBYOPT keeps a temp HOME
  # its test chose, but never runs in the real one.
  def test_a_child_ruby_process_inherits_the_isolation
    rubyopt = TestRun.lane_env(REPO, HomeFixture.run_id, {}).fetch("RUBYOPT")
    script = "print ENV.fetch('HOME')"
    Dir.mktmpdir do |chosen|
      out, err, st = Open3.capture3({ "RUBYOPT" => rubyopt, "HOME" => chosen }, RbConfig.ruby, "-e", script)
      assert st.success?, err
      assert_equal chosen, out
      out, err, st = Open3.capture3({ "RUBYOPT" => rubyopt, "HOME" => HomeFixture::REAL_HOME }, RbConfig.ruby, "-e", script)
      assert st.success?, err
      refute_equal HomeFixture::REAL_HOME, out
      assert out.start_with?(HomeFixture::BASE_TMPDIR), out
    end
  end

  # A direct `ruby test/x_test.rb` warns, in one line, how to get isolation.
  def test_a_direct_run_names_the_runner_in_one_line
    _out, err, st = Open3.capture3(fresh_env(HomeFixture::RUN_ID_VAR => nil), RbConfig.ruby, "-I#{TEST_DIR}", "-rhome_fixture", "-e", "",
                                   "--", chdir: REPO)
    assert st.success?, err
    assert_empty err, "-e is not a direct run of a test file"
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "x_test.rb"), "")
      _out, err, st = Open3.capture3(fresh_env(HomeFixture::RUN_ID_VAR => nil), RbConfig.ruby, "-I#{TEST_DIR}", "-rhome_fixture", "x_test.rb", chdir: dir)
      assert st.success?, err
      assert_equal [ "cf test: x_test.rb ran directly; isolation needs scripts/test_run.rb --files x_test.rb\n" ], err.lines
    end
  end

  # Credential and installer paths write under the private root: the real
  # ~/.claude is untouched, in this process and in a child that arrived
  # carrying the real HOME.
  def test_credential_writes_never_touch_the_real_claude_dir
    real = File.join(HomeFixture::REAL_HOME, ".claude")
    before = File.exist?(real) && File.mtime(real)
    path = CfSecretStore.write_key("isolation-check", "openai", FAKE)
    assert path.start_with?(HomeFixture.root_for(__FILE__)), path
    rubyopt = TestRun.lane_env(REPO, HomeFixture.run_id, {}).fetch("RUBYOPT")
    script = "require #{File.join(REPO, 'scripts/cf_secret_store').dump}; print CfSecretStore.write_key('isolation-check', 'openai', #{FAKE.dump})"
    out, err, st = Open3.capture3({ "RUBYOPT" => rubyopt, "HOME" => HomeFixture::REAL_HOME }, RbConfig.ruby, "-e", script)
    assert st.success?, err
    refute out.start_with?(real), out
    assert_equal before, File.exist?(real) && File.mtime(real)
  end
end
