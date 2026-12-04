# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "fileutils"
require "socket"
require_relative "../scripts/change_docker"
require_relative "../scripts/ffmpeg_watchdog"

class ChangeDockerNativeTest < Minitest::Test
  ENV_KEYS = %w[CF_DOCKER_RUNNER CF_NATIVE_WORK_LINK CF_BROWSERLESS_ENDPOINT CF_BROWSERLESS_TOKEN].freeze

  def setup
    @saved = ENV_KEYS.to_h { |k| [ k, ENV[k] ] }
    @tmp = File.realpath(Dir.mktmpdir)
    @root = File.join(@tmp, "root")
    Dir.mkdir(@root)
    @link = File.join(@tmp, "work")
    File.symlink(@root, @link)
    ENV["CF_NATIVE_WORK_LINK"] = @link
  end

  def teardown
    @saved.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
    FileUtils.rm_rf(@tmp)
  end

  def native! = ENV["CF_DOCKER_RUNNER"] = "native"

  def cmd(**over)
    ChangeDocker.run_command(network: "none", image: ChangeDocker::FFMPEG_IMAGE, args: [ "-version" ],
                             mounts: { @root => "/work" }, workdir: "/work", user: :host, **over)
  end

  def test_runner_defaults_to_docker
    ENV.delete("CF_DOCKER_RUNNER")
    assert_equal :docker, ChangeDocker.runner
    native!
    assert_equal :native, ChangeDocker.runner
  end

  def test_native_argv_has_no_docker_prefix_and_its_own_process_group
    native!
    argv = cmd
    assert_equal({ pgroup: true }, argv.last)
    words = argv[0...-1]
    refute_includes words, "docker"
    assert_equal [ "env", "-C", "/work", "ffmpeg", "-version" ], words
  end

  def test_native_entrypoint_leads_and_env_is_inlined
    native!
    argv = cmd(entrypoint: "sh", args: [ "-c", "true" ], env: { "A" => "1" })
    assert_equal [ "env", "-C", "/work", "A=1", "sh", "-c", "true" ], argv[0...-1]
  end

  def test_native_mount_must_be_the_single_work_symlink
    native!
    error = assert_raises(ChangeDocker::NativeMountError) { cmd(mounts: { @root => "/other" }) }
    assert_includes error.message, "/work"
    assert_equal [ "df", "-Pk", "/" ], cmd(mounts: {}, workdir: nil, entrypoint: "df", args: [ "-Pk", "/" ])[0...-1]
    elsewhere = File.join(@tmp, "elsewhere")
    Dir.mkdir(elsewhere)
    error = assert_raises(ChangeDocker::NativeMountError) { cmd(mounts: { elsewhere => "/work" }) }
    assert_includes error.message, elsewhere
    File.delete(@link)
    assert_raises(ChangeDocker::NativeMountError) { cmd }
  end

  def test_browserless_endpoint_comes_from_env
    native!
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    thread = Thread.new do
      loop do
        client = server.accept
        client.gets
        client.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
        client.close
      end
    rescue IOError
      nil
    end
    ENV["CF_BROWSERLESS_ENDPOINT"] = "http://127.0.0.1:#{port}"
    ENV["CF_BROWSERLESS_TOKEN"] = "tok"
    seen = nil
    ChangeDocker.with_browserless(network: nil) { |session| seen = session.function_url }
    assert_equal "http://127.0.0.1:#{port}/function?token=tok&timeout=115000", seen
  ensure
    server&.close
    thread&.join(1)
  end

  def test_browserless_needs_env
    native!
    ENV.delete("CF_BROWSERLESS_ENDPOINT")
    ENV.delete("CF_BROWSERLESS_TOKEN")
    assert_raises(RuntimeError) { ChangeDocker.with_browserless(network: nil) { flunk } }
  end

  def test_live_sessions_are_refused
    native!
    ENV["CF_BROWSERLESS_ENDPOINT"] = "http://127.0.0.1:3999"
    ENV["CF_BROWSERLESS_TOKEN"] = "tok"
    assert_raises(ChangeDocker::NativeLiveRefused) do
      ChangeDocker.with_browserless(network: nil, add_hosts: [ "app.test:10.0.0.1" ]) { flunk }
    end
    assert_raises(ChangeDocker::NativeLiveRefused) do
      ChangeDocker.with_browserless(network: nil, local_tls_hosts: [ "app.test" ]) { flunk }
    end
  end

  def test_with_cache_links_is_a_no_op_native_and_links_in_docker
    cache = File.join(@tmp, "cache")
    Dir.mkdir(cache)
    File.symlink(cache, File.join(@root, ".cache"))
    mounts = { @root => "/work" }
    ENV.delete("CF_DOCKER_RUNNER")
    assert_equal 2, ChangeDocker.with_cache_links(mounts).size
    native!
    assert_equal mounts, ChangeDocker.with_cache_links(mounts)
  end

  def test_docker_mode_argv_is_unchanged
    ENV.delete("CF_DOCKER_RUNNER")
    argv = cmd(name: "n")
    expected = [ "docker", "run", "--rm", "--name", "n", "--label", "#{ChangeDocker::OWNER_LABEL}=#{Process.pid}",
                 "--network", "none", "--add-host", ChangeDocker::HOST_GATEWAY, "--user", ChangeDocker.host_user,
                 "-e", "HOME=/tmp", "-w", "/work", "--mount", "type=bind,\"source=#{@root}\",target=/work",
                 ChangeDocker::FFMPEG_IMAGE, "-version" ]
    assert_equal expected, argv
  end

  def test_docker_kill_job_runs_docker_kill
    ENV.delete("CF_DOCKER_RUNNER")
    calls = []
    ChangeDocker.define_singleton_method(:system) { |*a, **| calls << a; true }
    begin
      ChangeDocker.kill_job("cf-name")
    ensure
      ChangeDocker.singleton_class.send(:remove_method, :system)
    end
    assert_equal [ [ "docker", "kill", "cf-name" ] ], calls
  end

  # Orphaned children of a killed leader are reaped by init asynchronously on
  # Linux, so the group can answer a liveness probe briefly after the kill.
  def group_gone?(pgid, within: 5)
    deadline = Time.now + within
    sleep 0.05 while ChangeDocker.group_alive?(pgid) && Time.now < deadline
    !ChangeDocker.group_alive?(pgid)
  end

  def test_kill_job_kills_a_real_process_group
    native!
    pid = Process.spawn("sh", "-c", "sleep 60 & sleep 60 & wait", pgroup: true)
    sleep 0.3
    assert ChangeDocker.group_alive?(pid)
    ChangeDocker.kill_job(pid, grace: 2)
    Process.wait(pid)
    assert group_gone?(pid), "the leader and its children are gone"
  end

  def test_kill_job_escalates_to_kill_when_term_is_ignored
    native!
    pid = Process.spawn("sh", "-c", "trap '' TERM; sleep 60 & wait", pgroup: true)
    sleep 0.3
    started = Time.now
    ChangeDocker.kill_job(pid, grace: 0.5)
    Process.wait(pid)
    assert_operator Time.now - started, :<, 10
    assert group_gone?(pid), "the group is gone after KILL"
  end

  def test_watchdog_hands_the_pid_to_a_kill_hook_that_takes_one
    native!
    got = nil
    argv = [ "sh", "-c", "echo out_time_us=99000000; sleep 30", { pgroup: true } ]
    assert_raises(FfmpegWatchdog::RunawayError) do
      FfmpegWatchdog.run(argv, limit_s: 1, kill: ->(pid) { got = pid; ChangeDocker.kill_job(pid, grace: 1) })
    end
    assert_kind_of Integer, got
  end

  def test_loudness_argv_uses_the_work_root_in_native_mode
    native!
    require_relative "../scripts/walkthrough_loudness"
    argv = WalkthroughLoudness.argv(File.join(@root, "out.mp4"))
    assert_includes argv, "/work/out.mp4"
    assert_includes argv, "/work"
  end

  def test_broll_probe_addresses_the_clip_relative_to_the_work_root
    native!
    require_relative "../scripts/b_roll"
    FileUtils.mkdir_p(File.join(@root, ".cache", "broll"))
    seen = nil
    ok = Struct.new(:success?).new(true)
    runner = ->(argv) { seen = argv; [ { "streams" => [ { "codec_type" => "video", "width" => 8, "height" => 8 } ], "format" => { "duration" => "9" } }.to_json, ok ] }
    BRoll.probe!(File.join(@root, ".cache", "broll", "c.mp4"), docker: runner)
    assert_includes seen, "/work/.cache/broll/c.mp4"
  end
end
