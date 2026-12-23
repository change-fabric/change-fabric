# frozen_string_literal: true

require "minitest/autorun"
require_relative "require_docker"
require "open3"
require "json"
require "tmpdir"
require "yaml"
require_relative "../scripts/change_docker"

class ChangeDockerTest < Minitest::Test
  # The browserless /function envelope unwrap, the fix for the a11y and
  # browserless lane crashes: browserless returns { data, type } and the lane
  # needs the value under "data".
  def browserless = ChangeDocker::Browserless.new(port: 1, token: "x")

  # ZAP is pinned like k6: a version tag plus the manifest list digest, so the
  # image a scan runs is reproducible and its version is readable at a glance.
  def test_zap_image_is_pinned_to_a_version_tag_and_digest
    assert_match(/:\d+\.\d+\.\d+@sha256:[0-9a-f]{64}\z/, ChangeDocker::ZAP_IMAGE)
  end

  def test_unwrap_returns_the_data_payload
    payload = [ { "route" => "/", "violations" => [] } ]
    assert_equal payload, browserless.unwrap("data" => payload, "type" => "application/json")
  end

  def test_unwrap_passes_through_a_bare_array
    payload = [ { "route" => "/" } ]
    assert_equal payload, browserless.unwrap(payload)
  end

  def test_unwrap_passes_through_a_hash_without_data
    hash = { "route" => "/", "violations" => [] }
    assert_equal hash, browserless.unwrap(hash)
  end

  # The server-side limiter is set explicitly, and its default job timeout is
  # never below the per-call timeout the client sends.
  def test_browserless_command_sets_the_limiter_explicitly
    argv = ChangeDocker.browserless_command("cf-change-bl-x", nil, 1234, "tok")
    envs = argv.each_cons(2).select { |flag, _| flag == "-e" }.map(&:last)
    assert_includes envs, "CONCURRENT=10"
    assert_includes envs, "QUEUED=10"
    assert_includes envs, "TIMEOUT=#{ChangeDocker::Browserless::FUNCTION_TIMEOUT_MS}"
    assert_equal ChangeDocker::BROWSERLESS_IMAGE, argv.last
  end

  # Env values ride in the docker client's environment; only names reach
  # argv, so `ps` never shows a key or the browserless token.
  def test_run_keeps_env_values_off_argv
    seen = nil
    original = ChangeDocker.method(:bounded)
    ChangeDocker.define_singleton_method(:bounded) do |argv, env:, **|
      seen = [ env, *argv ]
      ChangeProcess::Result.new(status: :pass, output: "", outcome: "PASS")
    end
    begin
      ChangeDocker.run(network: nil, image: "img", args: %w[cmd], env: { "API_KEY" => "sk-never-on-argv" })
    ensure
      ChangeDocker.define_singleton_method(:bounded, original)
    end
    env, *argv = seen
    assert_equal({ "API_KEY" => "sk-never-on-argv" }, env)
    assert_equal [ "-e", "API_KEY" ], argv.each_cons(2).find { |flag, _| flag == "-e" }
    refute(argv.any? { |arg| arg.include?("sk-never-on-argv") })
  end

  def test_browserless_command_names_the_token_without_its_value
    argv = ChangeDocker.browserless_command("cf-change-bl-x", nil, 1234, "tok-secret")
    assert_includes argv.each_cons(2).to_a, [ "-e", "TOKEN" ]
    refute(argv.any? { |arg| arg.include?("tok-secret") })
  end

  # A session whose post returns the scripted responses in order.
  def scripted_session(*responses)
    session = browserless
    calls = []
    session.define_singleton_method(:post) do |_uri, _body, _type, **|
      calls << 1
      responses.shift
    end
    [ session, calls ]
  end

  def http_response(klass, code, body)
    response = klass.new("1.1", code, "")
    response.instance_variable_set(:@body, body)
    response.instance_variable_set(:@read, true)
    response
  end

  def ok_response = http_response(Net::HTTPOK, "200", '{"data":["frame"],"type":"application/json"}')
  def timed_out = http_response(Net::HTTPRequestTimeout, "408", "Request has timed out")

  # run_function itself never re-runs: a module that clicked or submitted may
  # have acted before the timeout. A 408 gets its own class for replay-safe
  # callers; anything else stays a plain failure.
  def test_run_function_raises_timed_out_on_a_408_without_rerunning
    session, calls = scripted_session(timed_out, ok_response)
    error = assert_raises(ChangeDocker::Browserless::TimedOut) { session.run_function("code") }
    assert_match(/408 Request has timed out \(after \d+\.\ds of a 115s budget\)\z/, error.message)
    assert_equal 1, calls.size
  end

  def test_run_function_raises_a_plain_error_on_another_failure
    session, calls = scripted_session(http_response(Net::HTTPBadRequest, "400", "boom"), ok_response)
    error = assert_raises(RuntimeError) { session.run_function("code") }
    refute_kind_of ChangeDocker::Browserless::TimedOut, error
    assert_equal 1, calls.size
  end

  # A 400 whose body is only a DOM event name is the page failing, not our
  # script, so it gets its own class; a 400 with a message stays plain.
  def test_run_function_raises_page_event_on_a_400_with_a_bare_event_body
    [ "Event", "ErrorEvent\n", "[object Event]" ].each do |body|
      session, calls = scripted_session(http_response(Net::HTTPBadRequest, "400", body), ok_response)
      error = assert_raises(ChangeDocker::Browserless::PageEvent) { session.run_function("code") }
      assert_match(/400/, error.message)
      assert_equal 1, calls.size
    end
    [ "Error: Event handler missing", "boom", "TypeError: x is not a function" ].each do |body|
      session, = scripted_session(http_response(Net::HTTPBadRequest, "400", body), ok_response)
      error = assert_raises(RuntimeError) { session.run_function("code") }
      refute_kind_of ChangeDocker::Browserless::PageEvent, error, body
    end
  end

  # A full queue never started the job, so it gets its own class: the
  # testcases lane retries it with backoff and does not count it as an attempt.
  def test_run_function_raises_queue_rejected_on_a_429_or_503
    [ [ Net::HTTPTooManyRequests, "429" ], [ Net::HTTPServiceUnavailable, "503" ] ].each do |klass, code|
      session, calls = scripted_session(http_response(klass, code, "queue full"), ok_response)
      assert_raises(ChangeDocker::Browserless::QueueRejected) { session.run_function("code") }
      assert_equal 1, calls.size
    end
  end

  def wrapper_timeout = http_response(Net::HTTPInternalServerError, "500", "TimeoutError: Navigation timeout of 30000 ms exceeded")

  # browserless's own runner page timing out never ran the module, so it is
  # replayed once; a second failure surfaces rather than looping.
  def test_run_function_retries_the_runner_page_navigation_timeout_once
    session, calls = scripted_session(wrapper_timeout, ok_response)
    assert_equal [ "frame" ], session.run_function("code")
    assert_equal 2, calls.size
  end

  def test_run_function_surfaces_a_repeated_runner_page_timeout
    session, calls = scripted_session(wrapper_timeout, wrapper_timeout, ok_response)
    error = assert_raises(RuntimeError) { session.run_function("code") }
    assert_match(/Navigation timeout of 30000/, error.message)
    assert_equal 2, calls.size
  end

  def test_run_function_does_not_retry_a_module_failure_that_mentions_a_timeout
    [ [ Net::HTTPBadRequest, "400", "Navigation timeout of 30000 ms exceeded" ],
      [ Net::HTTPInternalServerError, "500", "Error: Navigation timeout of 30000 ms exceeded in module" ] ].each do |klass, code, text|
      session, calls = scripted_session(http_response(klass, code, text), ok_response)
      assert_raises(RuntimeError) { session.run_function("code") }
      assert_equal 1, calls.size
    end
  end

  def test_run_function_unwraps_a_success
    session, = scripted_session(ok_response)
    assert_equal [ "frame" ], session.run_function("code")
  end

  # The configured-network branch must not touch docker: it just wraps the name.
  # This exercises the keyword-arg Struct construction that a runtime bug once
  # broke (a mixed positional/keyword call raised ArgumentError).
  def test_with_network_uses_a_configured_network_without_creating_one
    seen = nil
    ChangeDocker.with_network("my-existing-net") { |net| seen = net }
    assert_equal "my-existing-net", seen.name
    refute seen.owned
  end

  # The host alias. The spec tells authors to reach a host-booted app via
  # host.docker.internal when no boot.network is configured, but only Docker
  # Desktop defines that name for free; on Docker Engine every lane failed
  # against a target the host-side health check had just called healthy.
  # Asserted on the argv so the flag is covered without a docker daemon.
  def test_run_command_maps_the_host_alias_to_the_host_gateway
    argv = ChangeDocker.run_command(network: nil, image: "img", args: [ "cmd" ])
    assert_includes argv.each_cons(2).to_a, [ "--add-host", "host.docker.internal:host-gateway" ]
  end

  def test_run_command_labels_every_container_with_the_owner_pid
    argv = ChangeDocker.run_command(network: nil, image: "img", args: [], name: "cf-change-k6-x")
    assert_includes argv.each_cons(2).to_a, [ "--label", "#{ChangeDocker::OWNER_LABEL}=#{Process.pid}" ]
  end

  def test_run_command_keeps_the_image_and_its_command_last
    argv = ChangeDocker.run_command(network: "net", image: "img", args: %w[a b], name: "cf-change-x")
    assert_equal %w[img a b], argv.last(3)
    assert_includes argv.each_cons(2).to_a, [ "--network", "net" ]
  end

  # A host path holding ":" or "," splits the old `-v host:container` form;
  # the CSV-quoted --mount source keeps it whole.
  def test_run_command_quotes_a_mount_source_with_a_colon_and_a_comma
    argv = ChangeDocker.run_command(network: nil, image: "img", args: [],
                                    mounts: { "/a:b,c" => { target: "/repo", readonly: true } })
    assert_includes argv.each_cons(2).to_a, [ "--mount", 'type=bind,"source=/a:b,c",target=/repo,readonly' ]
    refute_includes argv, "-v"
  end

  def test_run_command_string_mount_target_is_writable
    argv = ChangeDocker.run_command(network: nil, image: "img", args: [], mounts: { "/work" => "/out" })
    assert_includes argv.each_cons(2).to_a, [ "--mount", 'type=bind,"source=/work",target=/out' ]
  end

  def test_run_command_emits_an_entrypoint_override_before_the_image
    argv = ChangeDocker.run_command(network: nil, image: "img", args: %w[cmd], entrypoint: "ffprobe")
    at = argv.index("--entrypoint")
    assert_equal "ffprobe", argv[at + 1]
    assert_operator at, :<, argv.index("img")
    refute_includes ChangeDocker.run_command(network: nil, image: "img", args: %w[cmd]), "--entrypoint"
  end

  # user: :host runs as the calling uid:gid, so a bind-mount output is owned
  # by the host user on Linux; Docker Desktop maps ownership either way.
  def test_host_user_runs_as_the_calling_uid_and_gid_with_a_writable_home
    argv = ChangeDocker.run_command(network: nil, image: "img", args: %w[cmd], user: :host)
    user_at = argv.index("--user")
    assert_equal "#{Process.uid}:#{Process.gid}", argv[user_at + 1]
    assert_includes argv, "HOME=/tmp"
    assert_operator user_at, :<, argv.index("img")
    assert_equal "#{Process.uid}:#{Process.gid}", ChangeDocker.host_user
  end

  # Every FFmpeg container writes into a bind mount (renders, share copies,
  # probes, b-roll, roast clips), so each call site runs as the host user.
  def test_every_ffmpeg_run_writes_as_the_host_user
    root = File.expand_path("../scripts", __dir__)
    calls = Dir.glob(File.join(root, "*.rb")).flat_map do |path|
      src = File.read(path)
      src.enum_for(:scan, /ChangeDocker\.run_command\(/).map do
        start = Regexp.last_match.begin(0)
        depth = 0
        stop = (start...src.size).find do |i|
          depth += 1 if src[i] == "("
          depth -= 1 if src[i] == ")"
          src[i] == ")" && depth.zero?
        end
        [ File.basename(path), src[start..stop] ]
      end
    end
    ffmpeg = calls.select { |_, call| call.include?("FFMPEG_IMAGE") }
    refute_empty ffmpeg
    missing = ffmpeg.reject { |_, call| call.include?("user: :host") }.map(&:first)
    assert_empty missing, "FFmpeg runs without user: :host"
  end

  def test_run_command_emits_user_and_workdir_before_the_image
    argv = ChangeDocker.run_command(network: nil, image: "img", args: %w[cmd], user: "1:2", workdir: "/w")
    image_at = argv.index("img")
    user_at = argv.index("--user")
    workdir_at = argv.index("-w")
    assert_equal "1:2", argv[user_at + 1]
    assert_equal "/w", argv[workdir_at + 1]
    assert_operator user_at, :<, image_at
    assert_operator workdir_at, :<, image_at
    assert_equal %w[img cmd], argv.last(2)
  end

  def test_browserless_command_maps_the_host_alias_to_the_host_gateway
    argv = ChangeDocker.browserless_command("cf-change-bl-x", "net", 1234, "tok")
    assert_includes argv.each_cons(2).to_a, [ "--add-host", "host.docker.internal:host-gateway" ]
    assert_equal ChangeDocker::BROWSERLESS_IMAGE, argv.last
    assert_includes argv, "127.0.0.1:1234:3000"
  end

  # The ephemeral-network branch really creates and removes a docker network.
  def test_with_network_creates_and_removes_an_ephemeral_network
    require_docker!

    captured = nil
    ChangeDocker.with_network(nil) do |net|
      captured = net
      assert net.owned
      assert net.name.start_with?("cf-change-")
      _out, status = Open3.capture2e("docker", "network", "inspect", net.name)
      assert status.success?, "ephemeral network should exist during the block"
    end
    _out, status = Open3.capture2e("docker", "network", "inspect", captured.name)
    refute status.success?, "ephemeral network should be removed after the block"
  end

  # start_browserless used to discard docker's own stderr on failure, so a
  # missing/renamed network (the boot.network inheritance footgun: a non-local
  # profile inheriting a local-only network name) surfaced as a bare "failed to
  # start browserless container" with nothing to act on.
  def test_with_browserless_surfaces_dockers_own_error_on_a_bad_network
    require_docker!

    error = assert_raises(RuntimeError) do
      ChangeDocker.with_browserless(network: "cf-change-no-such-network-#{SecureRandom.hex(4)}") { |_s| }
    end
    assert_match(/network/i, error.message)
  end

  # docker network create used to run unchecked: a failure (a name collision, a
  # daemon hiccup) was silently ignored and the run proceeded as if a real
  # network existed, only to fail confusingly at the first container that tried
  # to join it.
  def test_with_network_raises_with_dockers_output_when_create_fails
    require_docker!

    existing = "cf-change-#{SecureRandom.hex(4)}"
    Open3.capture2e("docker", "network", "create", existing)
    begin
      error = assert_raises(RuntimeError) do
        ChangeDocker.send(:create_ephemeral_network, existing) { |_n| }
      end
      assert_match(/#{Regexp.escape(existing)}/, error.message)
    ensure
      Open3.capture2e("docker", "network", "rm", existing)
    end
  end

  # The dogfooding fix: a run that crashes before its own teardown leaves a
  # prefixed container or network behind, with no way to reclaim it. Tests sweep
  # only their own per-test prefix, never the global `cf-change-`, so a test run
  # cannot remove a live render's browserless container.
  def test_sweep_removes_an_orphaned_container_and_network
    require_docker!

    prefix = test_prefix
    network = "#{prefix}net"
    Open3.capture2e("docker", "network", "create", network)
    container = "#{prefix}zap"
    Open3.capture2e("docker", "run", "-d", "--name", container, "alpine", "sleep", "60")

    removed = ChangeDocker.sweep(prefix: prefix)

    assert_equal [ container ], removed[:containers]
    assert_includes removed[:networks], network
    _out, status = Open3.capture2e("docker", "inspect", container)
    refute status.success?, "swept container should be gone"
  end

  # It runs while other jobs are starting, so it takes only what is certainly
  # a dead run's: cf's own name, with a label naming a process that is gone.
  def test_sweep_dead_owners_takes_only_labelled_containers_of_dead_runs
    require_docker!

    id = SecureRandom.hex(4)
    made = { "cf-qa-dead-#{id}" => 2_147_483_646, "cf-qa-live-#{id}" => Process.pid, "cf-qa-plain-#{id}" => nil, "other-#{id}" => 2_147_483_646 }
    made.each do |name, pid|
      Open3.capture2e("docker", "run", "-d", "--name", name, *(pid ? [ "--label", "cf.owner_pid=#{pid}" ] : []), "alpine", "sleep", "60")
    end
    ChangeDocker.sweep_dead_owners
    left, = Open3.capture2("docker", "ps", "-a", "--filter", "name=#{id}", "--format", "{{.Names}}")
    assert_equal made.keys.drop(1).sort, left.split.sort
  ensure
    made&.each_key { |name| Open3.capture2e("docker", "rm", "-f", name) }
  end

  def test_sweep_keeps_a_container_whose_owner_pid_is_alive
    require_docker!

    prefix = test_prefix
    live = "#{prefix}live"
    dead = "#{prefix}dead"
    Open3.capture2e("docker", "run", "-d", "--name", live, "--label", "cf.owner_pid=#{Process.pid}", "alpine", "sleep", "60")
    Open3.capture2e("docker", "run", "-d", "--name", dead, "--label", "cf.owner_pid=2147483646", "alpine", "sleep", "60")
    begin
      removed = ChangeDocker.sweep(prefix: prefix)

      assert_equal [ dead ], removed[:containers]
      _out, status = Open3.capture2e("docker", "inspect", live)
      assert status.success?, "a container owned by a live pid must survive the sweep"
    ensure
      Open3.capture2e("docker", "rm", "-f", live)
      Open3.capture2e("docker", "rm", "-f", dead)
    end
  end

  def test_browserless_command_labels_the_owner_pid
    cmd = ChangeDocker.browserless_command("cf-change-bl-x", nil, 1234, "tok")

    assert_includes cmd.each_cons(2).to_a, [ "--label", "cf.owner_pid=#{Process.pid}" ]
  end

  def test_sweep_default_prefix_is_the_resource_prefix
    # Stubbed (no minitest/mock in this bundle) so no real sweep touches docker.
    seen = []
    original = ChangeDocker.method(:matching_names)
    ChangeDocker.define_singleton_method(:matching_names) { |*cmd| seen << cmd; [] }
    begin
      ChangeDocker.sweep
    ensure
      ChangeDocker.define_singleton_method(:matching_names, original)
    end

    refute_empty seen
    swept = seen.reject { |cmd| cmd.include?("label=#{ChangeDocker::EXPLORE_SESSION_LABEL}") }
    assert swept.all? { |cmd| cmd.include?("name=#{ChangeDocker::RESOURCE_PREFIX}") }
  end

  BIND_FAILURE = "docker: Error response from daemon: failed to set up container networking: " \
                 "driver failed programming external connectivity: failed to bind host port 127.0.0.1:53111/tcp"

  # free_port closes its socket before docker publishes the port, so another
  # process can take it in between. That lost race is retried on a new port;
  # every docker call here is scripted, so no Docker is needed.
  def scripted_start(*outputs)
    runs = []
    removed = []
    ports = (50_001..50_010).to_a
    ok = success
    failed = failure
    docker = lambda do |*argv|
      next (removed << argv.last; [ "", ok ]) if argv[0..2] == %w[docker rm -f]

      runs << argv.find { |a| a.to_s.start_with?("127.0.0.1:") }
      out = outputs.shift
      [ out.to_s, out ? failed : ok ]
    end
    start = ->(argv, **) { docker.call(*argv) }
    remove = ->(name, _timeout) { docker.call("docker", "rm", "-f", name) and true }
    result = with_singleton(ChangeDocker, :free_port, -> { ports.shift }) do
      with_singleton(ChangeDocker, :start_detached, start) do
        with_singleton(ChangeDocker, :remove_container, remove) do
          ChangeDocker.on_free_port("cf-qa-t") { |port| ChangeDocker.start_browserless("cf-qa-t", nil, port, "tok") }
        rescue RuntimeError => e
          e
        end
      end
    end
    [ result, runs, removed ]
  end

  def test_a_lost_port_race_is_retried_on_a_fresh_port
    port, runs, removed = scripted_start(BIND_FAILURE, nil)

    assert_equal 50_002, port
    assert_equal [ "127.0.0.1:50001:3000", "127.0.0.1:50002:3000" ], runs
    assert_equal [ "cf-qa-t" ], removed
  end

  def test_a_start_failure_that_is_not_a_port_race_raises_at_once
    error, runs, removed = scripted_start("docker: Error response from daemon: network cf-x not found", nil)

    assert_instance_of RuntimeError, error
    assert_match(/network cf-x not found/, error.message)
    assert_equal 1, runs.size
    assert_empty removed
  end

  def test_three_lost_port_races_raise
    error, runs, removed = scripted_start(BIND_FAILURE, "Bind for 127.0.0.1:50002 failed: port is already allocated",
                                          "listen tcp: address already in use", nil)

    assert_kind_of ChangeDocker::PortBindFailed, error
    assert_match(/address already in use/, error.message)
    assert_equal 3, runs.size
    assert_equal 3, removed.size
  end

  private

  def success = Struct.new(:success?).new(true)
  def failure = Struct.new(:success?).new(false)

  # minitest/mock is not bundled; swap a singleton method for one block.
  def with_singleton(target, name, impl)
    original = target.method(name)
    target.define_singleton_method(name, &impl)
    yield
  ensure
    target.define_singleton_method(name, original)
  end

  def test_prefix = "cf-change-test-#{SecureRandom.hex(4)}-"

  def test_browserless_command_bind_mounts_the_evidence_dir
    argv = ChangeDocker.browserless_command("cf-change-bl-x", nil, 1234, "tok", [], { "/tmp/run dir" => "/cf-run" })
    assert_includes argv, 'type=bind,"source=/tmp/run dir",target=/cf-run'
    assert_operator argv.index("--mount"), :<, argv.index(ChangeDocker::BROWSERLESS_IMAGE)
  end

  # --- measured-verification containers and networks --------------------------

  def test_browser_names_are_cf_scoped_and_deterministic_per_run
    id = "run-#{SecureRandom.hex(3)}"
    assert_equal "cf-qa-#{id}", ChangeDocker.browser_name(id)
    assert_equal "cf-qa-#{id}-1", ChangeDocker.browser_name(id)
    assert_equal "cf-qa-#{id}-2", ChangeDocker.browser_name(id)
  end

  def test_browser_name_keeps_only_docker_name_characters
    assert_match(/\Acf-qa-a-b-c\z/, ChangeDocker.browser_name("a b/c"))
  end

  def test_browserless_command_caps_memory_from_config
    Dir.mktmpdir do |dir|
      shipped = File.join(dir, "shipped.yml")
      user = File.join(dir, "user.yml")
      assert_equal "2g", ChangeDocker.browser_memory(user_file: user, shipped_file: shipped)
      File.write(shipped, "defaults:\n  browser_memory: 3g\n")
      assert_equal "3g", ChangeDocker.browser_memory(user_file: user, shipped_file: shipped)
      File.write(user, "defaults:\n  browser_memory: 1536M\n")
      assert_equal "1536m", ChangeDocker.browser_memory(user_file: user, shipped_file: shipped)
      File.write(user, "defaults:\n  browser_memory: lots\n")
      assert_equal "3g", ChangeDocker.browser_memory(user_file: user, shipped_file: shipped)
    end
    argv = ChangeDocker.browserless_command("cf-qa-x", nil, 1234, "tok", memory: "512m")
    assert_includes argv.each_cons(2).to_a, [ "--memory", "512m" ]
    assert_operator argv.index("--memory"), :<, argv.index(ChangeDocker::BROWSERLESS_IMAGE)
  end

  def test_the_shipped_config_sets_a_browser_memory_default
    assert_equal "2g", YAML.safe_load_file(File.expand_path("../config/resource_floors.yml", __dir__)).dig("defaults", "browser_memory")
  end

  def test_an_ephemeral_network_is_labeled_and_removed_when_the_block_raises
    require_docker!

    names = []
    20.times do
      assert_raises(RuntimeError) do
        ChangeDocker.with_network(nil) do |net|
          names << net.name
          info = JSON.parse(Open3.capture2e("docker", "network", "inspect", net.name).first).first
          assert_equal "1", info["Labels"]["cf.owned"]
          assert_match(/\A\d+\z/, info["Labels"]["cf.created_at"])
          raise "forced"
        end
      end
    end
    leaked = names.select { |name| Open3.capture2e("docker", "network", "inspect", name).last.success? }
    assert_empty leaked, "networks left behind after a raise"
  end

  # The sweep is driven through an injected runner, so each guard is asserted
  # without docker: labeled, idle and old removes; unlabeled, young, in use and
  # unparseable ages never do.
  class NetworkRunner
    attr_reader :removed

    def initialize(networks)
      @networks = networks
      @removed = []
    end

    def call(*argv)
      case argv[2]
      when "ls" then @networks.keys.join("\n")
      when "inspect" then JSON.generate([ @networks.fetch(argv[3]) ])
      when "rm" then @removed << argv[3] && ""
      end
    end
  end

  def network(labels:, containers: {}) = { "Labels" => labels, "Containers" => containers }

  def test_the_sweep_removes_only_idle_old_labeled_networks
    now = Time.at(1_800_000_000)
    old = { "cf.owned" => "1", "cf.created_at" => (now.to_i - 7200).to_s }
    runner = NetworkRunner.new(
      "stale" => network(labels: old),
      "young" => network(labels: old.merge("cf.created_at" => (now.to_i - 60).to_s)),
      "in-use" => network(labels: old, containers: { "abc" => {} }),
      "unlabeled" => network(labels: {}),
      "no-age" => network(labels: { "cf.owned" => "1" }),
      "bad-age" => network(labels: { "cf.owned" => "1", "cf.created_at" => "soon" })
    )
    assert_equal [ "stale" ], ChangeDocker.sweep_stale_networks(now: now, runner: runner)
    assert_equal [ "stale" ], runner.removed
  end

  def test_the_sweep_lists_by_label_so_it_never_asks_for_unlabeled_networks
    seen = []
    ChangeDocker.sweep_stale_networks(runner: ->(*argv) { seen << argv; "" })
    assert_equal [ %w[docker network ls --filter label=cf.owned=1 --format {{.Name}}] ], seen
  end

  def test_the_sweep_survives_a_docker_that_fails
    assert_equal [], ChangeDocker.sweep_stale_networks(runner: ->(*_argv) { raise "daemon down" })
  end

  def test_an_unlabeled_real_network_survives_the_sweep
    require_docker!

    name = "cf-change-test-#{SecureRandom.hex(4)}"
    Open3.capture2e("docker", "network", "create", name)
    begin
      ChangeDocker.sweep_stale_networks(min_age_s: 0)
      assert Open3.capture2e("docker", "network", "inspect", name).last.success?, "an unlabeled network must survive"
    ensure
      Open3.capture2e("docker", "network", "rm", name)
    end
  end
end
