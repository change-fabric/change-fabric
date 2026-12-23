# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../scripts/change_process"
require_relative "../scripts/change_docker"

# The shared host-step runner: exact environment, merged output, exit code,
# and a timeout that takes the whole process group down with it.
class ChangeProcessTest < Minitest::Test
  def test_infra_failure_reads_the_outcome
    assert ChangeProcess::Result.new(status: :fail, outcome: ChangeProcess::INFRA_FAILURE).infra_failure?
    refute ChangeProcess::Result.new(status: :fail, outcome: "TEST_FAILURE").infra_failure?
    assert ChangeDocker.killed?(ChangeProcess::Result.new(status: :fail, outcome: "INFRA_FAILURE"))
    status_like = Struct.new(:outcome, :exitstatus).new("INFRA_FAILURE", 1)
    refute ChangeDocker.killed?(status_like)
    refute ChangeDocker.killed?(nil)
  end

  ENV_MIN = { "PATH" => "/usr/bin:/bin" }.freeze

  def setup
    skip "/bin/sh is not available" unless File.executable?("/bin/sh")
  end

  # A step runs in its own group, so nothing else would stop it.
  def test_stopping_the_caller_stops_the_step
    Dir.mktmpdir do |dir|
      pidfile = File.join(dir, "pid")
      lib = File.expand_path("../scripts/change_process", __dir__)
      code = "require #{lib.inspect}; ChangeProcess.run('sleep 30 & echo $! > #{pidfile}; wait', env: #{ENV_MIN.inspect}, chdir: '/')"
      caller_pid = Process.spawn(RbConfig.ruby, "-e", code, err: File::NULL)
      sleep 0.02 until File.exist?(pidfile) && !File.empty?(pidfile)
      Process.kill("TERM", caller_pid)
      Process.wait(caller_pid)
      step = File.read(pidfile).to_i
      50.times { Process.kill(0, step) && sleep(0.02) } rescue nil
      assert_raises(Errno::ESRCH) { Process.kill(0, step) }
    end
  end

  def test_captures_merged_output_and_exit_code
    result = ChangeProcess.run("echo out; echo err 1>&2; exit 3", env: ENV_MIN, chdir: Dir.tmpdir)
    assert_equal :fail, result.status
    assert_equal 3, result.exit_code
    assert_includes result.output, "out"
    assert_includes result.output, "err"
    refute result.timed_out
  end

  def test_runs_with_only_the_given_environment
    ENV["CF_PROCESS_TEST_LEAK"] = "leaked"
    result = ChangeProcess.run('echo "[$CF_PROCESS_TEST_LEAK][$ONLY]"', env: ENV_MIN.merge("ONLY" => "yes"), chdir: Dir.tmpdir)
    assert_equal :pass, result.status
    assert_includes result.output, "[][yes]"
  ensure
    ENV.delete("CF_PROCESS_TEST_LEAK")
  end

  def test_timeout_kills_the_whole_process_group
    result = ChangeProcess.run("sleep 30 & echo $!; sleep 30", env: ENV_MIN, chdir: Dir.tmpdir, timeout: 1, grace: 1)
    assert result.timed_out
    assert_equal :fail, result.status
    child = result.output.lines.first.to_i
    assert child.positive?
    deadline = Time.now + 5
    sleep 0.1 while alive?(child) && Time.now < deadline
    refute alive?(child), "background child #{child} survived the group kill"
  end

  def test_normal_exit_does_not_wait_for_a_background_child_holding_the_pipe
    started = Time.now
    result = ChangeProcess.run("sleep 30 & echo $!", env: ENV_MIN, chdir: Dir.tmpdir, timeout: 20)
    assert_equal :pass, result.status
    assert_operator Time.now - started, :<, 10
  ensure
    child = result&.output.to_s.to_i
    Process.kill("KILL", child) if child&.positive? && alive?(child)
  end

  private

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  rescue Errno::EPERM
    true
  end
end
