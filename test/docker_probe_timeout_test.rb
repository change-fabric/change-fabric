# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../scripts/change_docker"
require_relative "../scripts/resource_probe"

# A fake `docker` on PATH that never answers stands in for a hung daemon. No
# real daemon is touched; the bound is injected small so nothing waits 10s.
class DockerProbeTimeoutTest < Minitest::Test
  BOUND = 0.3

  def setup
    @dir = Dir.mktmpdir
    @pidfile = File.join(@dir, "pid")
    File.write(File.join(@dir, "docker"), "#!/bin/sh\necho $$ > #{@pidfile}\nexec sleep 600\n")
    File.chmod(0o755, File.join(@dir, "docker"))
    @path = ENV.fetch("PATH", nil)
    ENV["PATH"] = "#{@dir}#{File::PATH_SEPARATOR}#{@path}"
  end

  def teardown
    ENV["PATH"] = @path
    FileUtils.remove_entry(@dir)
  end

  def bounded
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    value = nil
    _, err = capture_subprocess_io { value = yield }
    [ value, err, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started ]
  end

  # A child killed before it wrote its pid left nothing behind to check. A
  # killed child that nothing has reaped yet (a container whose PID 1 does not
  # adopt) is a zombie: it still has a pid, but it is not running.
  def assert_reaped
    return unless File.exist?(@pidfile)

    pid = File.read(@pidfile).to_i
    state = IO.popen([ "ps", "-o", "stat=", "-p", pid.to_s ], err: File::NULL, &:read).strip
    assert state.empty? || state.start_with?("Z"), "the hung docker child #{pid} was left running (state #{state})"
  end

  def test_only_the_docker_sampler_is_bounded
    assert_same ResourceProbe::CAPTURE, ResourceProbe::DiskSampler.new.instance_variable_get(:@runner)
    assert_same ResourceProbe::CAPTURE, ResourceProbe::TreeSampler.new.instance_variable_get(:@runner)
    assert_same ResourceProbe::DOCKER_CAPTURE, ResourceProbe::DockerSampler.new.instance_variable_get(:@runner)
  end

  def test_available_returns_false_within_the_bound_and_names_the_probe
    ok, err, took = bounded { ChangeDocker.available?(timeout: BOUND) }
    refute ok
    assert_operator took, :<, 5
    assert_includes err, "docker info did not answer within 0.3s; is the Docker daemon running?"
    assert_reaped
  end

  def test_docker_ps_in_matching_names_is_bounded
    names, err, took = bounded { ChangeDocker.send(:matching_names, "docker", "ps", "-a", timeout: BOUND) }
    assert_equal [], names
    assert_operator took, :<, 5
    assert_includes err, "docker ps did not answer within 0.3s"
    assert_reaped
  end

  def test_the_resource_probe_sampler_is_bounded
    sampler = ResourceProbe::DockerSampler.new(runner: ->(*argv) { ChangeDocker.probe(*argv, timeout: BOUND, stderr: false).first })
    gb, err, took = bounded { sampler.disk_gb }
    assert_in_delta 0.0, gb
    assert_operator took, :<, 5
    assert_includes err, "docker system did not answer within 0.3s"
    assert_reaped
  end

  def test_a_prompt_probe_still_reports_success
    File.write(File.join(@dir, "docker"), "#!/bin/sh\necho up\n")
    assert_equal [ "up\n", true ], ChangeDocker.probe("docker", "info", timeout: 5)
  end

  def test_the_default_bound_is_short
    assert_operator ChangeDocker::PROBE_TIMEOUT, :<=, 15
  end
end
