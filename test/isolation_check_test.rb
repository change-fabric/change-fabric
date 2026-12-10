# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"
require_relative "git_fixture"
require_relative "isolation_check"

# The pollution check fails a test file that leaves ENV, the cwd or
# $LOAD_PATH changed, names the file, and never lets docker stall the run.
class IsolationCheckTest < Minitest::Test
  TEST_DIR = __dir__

  # Runs `body` as a one-class test file under the suite preloads, in a fresh
  # process outside this one's isolation. Returns [output, status].
  def run_fixture(body, name: "leaky_test.rb")
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "test"))
      file = File.join(dir, "test", name)
      File.write(file, <<~RUBY)
        require "minitest/autorun"
        class LeakyTest < Minitest::Test
          #{body}
        end
      RUBY
      env = { HomeFixture::OWNER_VAR => nil, "RUBYOPT" => nil, "LEAK" => nil }
      out, status = Open3.capture2e(env, RbConfig.ruby, "-I#{TEST_DIR}", "-rgit_fixture", "-e", "require #{file.dump}", chdir: dir)
      return [ out, status ]
    end
  end

  def test_a_file_that_leaks_env_fails_and_is_named
    out, status = run_fixture('def test_leak = ENV["LEAK"] = "1"')
    refute status.success?, out
    assert_match(%r{test/leaky_test\.rb left the test process changed}, out)
    assert_includes out, 'ENV changed: LEAK="1" (was "(unset)")'
  end

  def test_a_file_that_leaks_the_cwd_fails
    out, status = run_fixture('def test_leak = Dir.chdir("/")')
    refute status.success?, out
    assert_match(/cwd changed: ".*" -> "\/"/, out)
  end

  def test_a_file_that_leaks_the_load_path_fails
    out, status = run_fixture('def test_leak = $LOAD_PATH.unshift("/nowhere")')
    refute status.success?, out
    assert_includes out, "$LOAD_PATH changed"
  end

  def test_a_file_that_cleans_up_passes
    out, status = run_fixture('def test_clean = ENV.fetch("HOME") && Dir.chdir("/") { assert true }')
    assert status.success?, out
    assert_includes out, "1 runs, 1 assertions, 0 failures, 0 errors"
  end

  def test_a_leak_is_reported_once_and_undone
    before = IsolationCheck.snapshot(docker: false)
    after = before.merge("ENV" => before["ENV"].merge("LEAK" => "1"), "cwd" => "/")
    assert_equal [ 'ENV changed: LEAK="1" (was "(unset)")', %(cwd changed: #{before['cwd'].inspect} -> "/") ],
                 IsolationCheck.changes(before, after)
    assert_empty IsolationCheck.changes(before, IsolationCheck.snapshot(docker: false))
  end

  def test_docker_is_never_asked_about_a_file_without_the_docker_cap
    refute IsolationCheck.docker_cap?(File.join(TEST_DIR, "home_fixture_test.rb"))
    refute IsolationCheck.docker_cap?(File.join(TEST_DIR, "no_such_test.rb"))
    refute IsolationCheck.docker_cap?(nil)
    assert_nil IsolationCheck.snapshot(docker: false)["containers"]
  end

  # A hung docker is cut off at the bound and turns the container check off,
  # rather than stalling every class after it.
  def test_a_docker_that_does_not_answer_is_skipped_within_the_bound
    Dir.mktmpdir do |bin|
      File.write(File.join(bin, "docker"), "#!/bin/sh\nsleep 30\n")
      File.chmod(0o755, File.join(bin, "docker"))
      path = ENV.fetch("PATH")
      prior = IsolationCheck.docker_dead
      begin
        ENV["PATH"] = "#{bin}:#{path}"
        IsolationCheck.docker_dead = false
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        _, err = capture_subprocess_io { assert_nil IsolationCheck.containers(run_id: "x", bound: 1) }
        assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
        assert_includes err, "docker did not answer in 1s"
        assert IsolationCheck.docker_dead
        assert_nil IsolationCheck.containers(run_id: "x", bound: 1), "a dead docker is not asked again"
      ensure
        ENV["PATH"] = path
        IsolationCheck.docker_dead = prior
      end
    end
  end

  def test_containers_lists_the_runs_owner_label
    Dir.mktmpdir do |bin|
      log = File.join(bin, "log")
      File.write(File.join(bin, "docker"), "#!/bin/sh\necho \"$@\" > #{log}\nprintf 'b\\na\\n'\n")
      File.chmod(0o755, File.join(bin, "docker"))
      path = ENV.fetch("PATH")
      prior = IsolationCheck.docker_dead
      begin
        ENV["PATH"] = "#{bin}:#{path}"
        IsolationCheck.docker_dead = false
        assert_equal %w[a b], IsolationCheck.containers(run_id: "r-1", bound: 5)
        assert_equal "ps -aq --filter label=cf.owner=r-1\n", File.read(log)
      ensure
        ENV["PATH"] = path
        IsolationCheck.docker_dead = prior
      end
    end
  end
end
