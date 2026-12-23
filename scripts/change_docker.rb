#!/usr/bin/env ruby
# frozen_string_literal: true

require 'open3'
require 'securerandom'
require 'net/http'
require 'json'
require 'uri'
require 'yaml'
require_relative 'change_local_tls'
require_relative 'change_process'
require 'shellwords'
require 'socket'

# Ephemeral-container plumbing shared by every lane, holding the cf:docker
# doctrine in one place: every runner image is digest-pinned, every container is
# `--rm`, and nothing here stands up a host or long-lived daemon. A lane asks for
# a one-shot run or a scoped browser; this module owns the run, the network, and
# the teardown so a lane script never writes a raw `docker run`.
#
# Native runner (CF_DOCKER_RUNNER=native), for a host that is itself already
# inside the pinned image (the AWS render task, whose orchestrator image is
# built FROM FFMPEG_IMAGE and whose browser is a sidecar). The same lane
# calls keep their contract with no docker daemon: run_command returns the
# bare command (no docker prefix; a trailing options hash puts it in its own
# process group), /work must be a symlink to the one mounted host path,
# with_browserless reads CF_BROWSERLESS_ENDPOINT and CF_BROWSERLESS_TOKEN and
# refuses live sessions, with_cache_links is a no-op, and kill_job signals the
# process group. The pin in native mode is the task image digest, which a test
# holds equal to FFMPEG_IMAGE; nothing here pulls or starts a container.
module ChangeDocker
  # Raised in native mode when the mount is not the single `/work` symlink.
  class NativeMountError < StandardError; end

  # Raised in native mode when a lane asks for a live session or a host alias.
  class NativeLiveRefused < StandardError; end

  NATIVE_KILL_GRACE_S = 5

  # Images reused verbatim from the ad hoc runners this platform subsumes, so
  # a project migrating off those files gets byte-identical tooling. Bump these in
  # one place when a runner is upgraded.
  K6_IMAGE = 'grafana/k6:1.4.0@sha256:6a3ee54ac0e9ff5527923f6295257453dd88012f32f40dadf0eb1b638cbb21c7'
  ZAP_IMAGE = 'ghcr.io/zaproxy/zaproxy:2.17.0@sha256:9624669db72f54d86c4b46a7064518bd9bf79d8c61a4c31befa9923489f328af'
  # Two browserless pins with two roles, kept apart on purpose. The upstream
  # third-party digest is only the FROM of docker/browserless-cf/Dockerfile
  # (a test holds them equal). The runtime pin is what capture, diagram, and
  # the lint lanes run: the published browserless-cf digest, moved by a
  # follow-up PR after each image/v* tag. Rollback is reverting that pin.
  # See RELEASING.md, Image track.
  BROWSERLESS_UPSTREAM = 'ghcr.io/browserless/chromium:v2.38.1@sha256:78afaada9f7b049783bfed624e6b5e9a2d3438fc04bb46801ed777e82ae1501f'
  BROWSERLESS_IMAGE = 'ghcr.io/change-fabric/browserless-cf:0.1.1@sha256:2a5fbca65a6bc962808a2ba409cd5e7e17584f61bd53bd461f572edc59f0a1d9'
  # The one Node image cf:color's Tailwind compile step runs under (and any
  # future lane that needs a throwaway Node CLI): Alpine keeps the pull
  # small, and the digest pins it the same way every other runner image here
  # is pinned.
  NODE_IMAGE = 'node:22-alpine@sha256:0a7108bf6c7bf5de370ffb1a3ed6be93d405b43ff159f681a8d18c0e2bc2e402'
  # The FFmpeg image cf:walkthrough composes and renders with. It must carry
  # libass (burned-in subtitles) and libx264 (H.264 output); verified with:
  #   docker run --rm jrottenberg/ffmpeg:7.1.2-ubuntu2404 -hide_banner -buildconf | grep -E 'libass|libx264'
  # and pinned from `docker buildx imagetools inspect`.
  FFMPEG_IMAGE = 'jrottenberg/ffmpeg:7.1.2-ubuntu2404@sha256:292a972c60356abd651d9a4f9c808c13e7473f65ad400b7eb99215f4e571931d'
  # The tesseract 5.5.4 image cf:incident OCRs screenshots and report pages
  # with (run with no network), pinned from `docker buildx imagetools inspect`.
  TESSERACT_IMAGE = 'jitesoft/tesseract-ocr@sha256:c40c545e752b7d033994600d873a74b3a9adc3521962a81a1c553b4f24acb65b'
  # Icon packages fetched by `npm pack` inside NODE_IMAGE and checked against
  # these sha512 integrity values; a mismatch fails, never falls back.
  PHOSPHOR_PKG = {
    name: '@phosphor-icons/core',
    version: '2.1.1',
    integrity: 'sha512-v4ARvrip4qBCImOE5rmPUylOEK4iiED9ZyKjcvzuezqMaiRASCHKcRIuvvxL/twvLpkfnEODCOJp5dM4eZilxQ=='
  }.freeze
  SIMPLE_ICONS_PKG = {
    name: 'simple-icons',
    version: '16.36.0',
    integrity: 'sha512-+VNPPkqSOLidFeSgBKUWX4n50WPpDC09hav+BgS26anIF1oQOlGBb8LvwGR+6fYRjo+B6CiKzNBceMPkSVXANQ=='
  }.freeze

  # The hostname a runner container addresses the host by, and the docker
  # magic value that makes it resolve. The spec has always told authors to
  # reach a host-booted app via `host.docker.internal` when no `boot.network`
  # is configured, but only Docker Desktop defines that name for free. On
  # Docker Engine (every Linux host, and CI) the name resolves nowhere, so
  # every containerized lane failed with ERR_CONNECTION_REFUSED or a DNS
  # error against a target the host-side health check had just confirmed
  # healthy. `host-gateway` is docker's own alias for the host as seen from
  # the container (the bridge gateway, 172.17.0.1 by default); mapping it
  # here, once, makes the documented convention true everywhere. It is
  # accepted on Docker Desktop too, where it simply restates the mapping
  # Desktop already provides, so this is not Linux-only plumbing.
  HOST_ALIAS = 'host.docker.internal'
  HOST_GATEWAY = "#{HOST_ALIAS}:host-gateway"

  module_function

  # Every container this module starts gets the host alias. Kept as one method
  # so a new runner cannot be added without it, which is exactly how the zap
  # and browserless lanes drifted from the spec's documented convention.
  def host_gateway_args = [ '--add-host', HOST_GATEWAY ]

  # :native when CF_DOCKER_RUNNER=native, else :docker.
  def runner = ENV['CF_DOCKER_RUNNER'] == 'native' ? :native : :docker

  def native? = runner == :native

  # A hung daemon never answers `docker info`; every daemon probe runs under
  # this bound so a test or lane fails fast instead of hanging.
  PROBE_TIMEOUT = 10

  # Runs one docker CLI probe through ChangeProcess with a deadline, killing
  # its process group on timeout. Returns [output, ok?]; a timeout warns with
  # the probe's name and bound and returns ['', false]. stderr: false drops
  # stderr so JSON output stays parseable.
  def probe(*argv, timeout: PROBE_TIMEOUT, stderr: true)
    cmd = Shellwords.join(argv) + (stderr ? '' : ' 2>/dev/null')
    result = ChangeProcess.run(cmd, env: ENV.to_h, chdir: Dir.pwd, timeout: timeout, grace: 1)
    if result.timed_out
      warn probe_timeout_message(argv, timeout)
      return [ '', false ]
    end
    [ result.output, result.success? ]
  rescue SystemCallError
    [ '', false ]
  end

  def probe_timeout_message(argv, timeout)
    "#{argv.first(2).join(' ')} did not answer within #{format('%g', timeout)}s; is the Docker daemon running?"
  end

  # Whether the daemon answers `docker info` within the bound. Cheap and
  # uncached; production callers use it. The stronger start-and-exit check is
  # container_start_status, for the test suite and a preflight.
  def available?(timeout: PROBE_TIMEOUT)
    probe('docker', 'info', timeout: timeout).last
  end

  # Bound on the start-and-exit probe container.
  START_PROBE_TIMEOUT = 30
  # Images the suite already pulls, smallest first. The first one present
  # locally is probed; in CI with none present, the first is pulled.
  PROBE_IMAGES = -> { [ NODE_IMAGE, FFMPEG_IMAGE, BROWSERLESS_IMAGE ] }

  # Whether a container can actually start here, cached once per process
  # whatever the arguments (reset_container_start_status! clears it):
  #   :ok           a probe container started and exited
  #   :no_daemon    `docker info` did not answer
  #   :cannot_start the daemon answered but the probe did not start and exit,
  #                 or (CI only) the probe image could not be pulled
  #   :unverified   local only: no probe image is present and a local run
  #                 never pulls, so only `docker info` was checked; printed once
  #
  # The result is memoized for the whole process, so one slow `docker info`
  # would fail every Docker test in a CI shard. In CI a daemon that does not
  # answer is asked again until daemon_window seconds pass; locally one probe
  # decides, so a machine without Docker skips at once.
  def container_start_status(ci: ENV.key?('CI'), start_timeout: START_PROBE_TIMEOUT,
                             pull_timeout: size_seconds(:moderate), daemon_window: ci ? DAEMON_WINDOW : 0)
    @container_start_status ||= compute_start_status(ci, start_timeout, pull_timeout, daemon_window)
  end

  # CI only: how long a silent daemon is asked again before the suite treats
  # Docker as missing.
  DAEMON_WINDOW = 60
  DAEMON_RETRY_PAUSE = 2

  # Asks `docker info` until it answers or the window has passed. Returns
  # whether it answered; says on stderr when it took more than one attempt.
  def daemon_answers?(window)
    deadline = ChangeProcess.now + window
    attempts = 0
    loop do
      attempts += 1
      if available?
        warn "[cf] docker info answered on attempt #{attempts}" if attempts > 1
        return true
      end
      break if ChangeProcess.now + DAEMON_RETRY_PAUSE >= deadline

      sleep DAEMON_RETRY_PAUSE
    end
    warn "[cf] docker info did not answer in #{attempts} attempt(s) over #{format('%g', window)}s; " \
         'treating Docker as not available for this process' if window.positive?
    false
  end

  def reset_container_start_status! = @container_start_status = nil

  def compute_start_status(ci, start_timeout, pull_timeout, daemon_window)
    return :no_daemon unless daemon_answers?(daemon_window)

    image = PROBE_IMAGES.call.find { |img| probe('docker', 'image', 'inspect', img, stderr: false).last }
    if image.nil? && !ci
      # A Docker test that then fails is the expected local signal of a daemon
      # that answers but cannot start containers; this notice names the fix.
      warn "[cf] Docker is unverified: no probe image present; pull #{PROBE_IMAGES.call.first} " \
           'to verify container starts (docker info answered; a local run never pulls)'
      return :unverified
    end
    image ||= pull_probe_image(pull_timeout)
    return :cannot_start unless image

    start_probe(image, start_timeout) ? :ok : :cannot_start
  end

  # CI only: pulls the smallest probe image under its own deadline. Returns
  # the image, or nil when the pull failed or was killed.
  def pull_probe_image(pull_timeout)
    image = PROBE_IMAGES.call.first
    extend_test_limit(pull_timeout + ChangeProcess::KILL_GRACE_SECONDS)
    result = ChangeProcess.run(Shellwords.join([ 'docker', 'pull', image ]), env: ENV.to_h, chdir: Dir.pwd,
                                                                             timeout: pull_timeout, grace: 1)
    result.success? ? image : nil
  rescue SystemCallError
    nil
  end

  def start_probe(image, start_timeout)
    name = "cf-probe-#{run_id}-#{SecureRandom.hex(3)}"
    argv = [ 'docker', 'run', '--rm', '--pull', 'never', '--name', name, '--entrypoint', 'true', image ]
    bounded(argv, name: name, timeout: start_timeout, start_timeout: start_timeout, cleanup_timeout: 10,
                  grace: 1).success?
  end

  # Raised when a detached container start was killed at its deadline or its
  # container never reached running; the message starts INFRA_FAILURE.
  class InfraFailure < RuntimeError; end

  # Raised when a test file whose test/manifest.yml resources lack docker
  # reaches a container call. The test runner sets CF_TEST_CAPS (a comma
  # list) per file; unset or empty, nothing is checked.
  class UndeclaredResource < RuntimeError; end

  def require_docker_cap!(call)
    caps = ENV.fetch('CF_TEST_CAPS', '')
    return if caps.empty? || caps.split(',').include?('docker')

    raise UndeclaredResource, "ChangeDocker.#{call} from a test file whose declared resources (#{caps}) " \
                              'lack docker; add docker to its entry in test/manifest.yml'
  end

  # Starts a detached container (`docker run -d`) under a deadline, then
  # requires `docker inspect` to see it running within `start_timeout`.
  # Either bound passing removes the container (bounded) and raises
  # InfraFailure. Returns [output, ChangeProcess::Result] of the client call.
  def start_detached(argv, name:, env: {}, size: :moderate, timeout: nil, start_timeout: START_TIMEOUT,
                     cleanup_timeout: CLEANUP_TIMEOUT, grace: ChangeProcess::KILL_GRACE_SECONDS)
    require_docker_cap!(:start_detached)
    timeout ||= size_seconds(size)
    extend_test_limit(timeout + grace + start_timeout + cleanup_timeout)
    result = ChangeProcess.run(Shellwords.join(with_labels(argv)), env: ENV.to_h.merge(env), chdir: Dir.pwd,
                                                                   timeout: timeout, grace: grace)
    detached_failure!(name, "deadline #{format('%g', timeout)}s (size #{size}) passed", result,
                      cleanup_timeout) if result.timed_out
    return [ result.output, result ] unless result.success?

    state = wait_running(name, start_timeout)
    detached_failure!(name, "container #{name} stayed #{state || 'absent'} past #{format('%g', start_timeout)}s",
                      result, cleanup_timeout) unless state == 'running'
    [ result.output, result ]
  end

  def wait_running(name, start_timeout)
    deadline = ChangeProcess.now + start_timeout
    loop do
      state = container_state(name)
      return state if state && state != 'created'
      return state if ChangeProcess.now >= deadline

      sleep [ INSPECT_INTERVAL, start_timeout / 4.0 ].min
    end
  end

  def detached_failure!(name, reason, result, cleanup_timeout)
    remove_container(name, cleanup_timeout)
    raise InfraFailure, infra_failure(result, reason, cleanup_timeout).output
  end

  # Runs a one-shot container to completion and returns [stdout+stderr, ok?].
  # `--rm` and the digest pin are enforced here so no lane can opt out. `name`
  # gets the `cf-change-` prefix every resource this platform creates carries,
  # so a container orphaned by a crashed run (`--rm` never ran) is identifiable
  # and reachable by `sweep`. Extra args are the image plus its command.
  # Env values travel in the docker client's own environment and only the
  # names reach argv (`-e KEY`), so a key or token never shows up in `ps`.
  #
  # In docker mode the client runs under a host-side deadline from `size:`
  # (see bounded), so a hung client or daemon costs at most that deadline.
  # The second element is a ChangeProcess::Result; its `outcome` says whether
  # the run passed, failed, or was killed (INFRA_FAILURE).
  def run(network:, image:, args:, env: {}, mounts: {}, name: nil, user: nil, workdir: nil, entrypoint: nil,
          size: :moderate, timeout: nil)
    name ||= test_container_name unless native?
    argv = run_command(network: network, image: image, args: args, env: env, mounts: mounts, name: name, user: user,
                       workdir: workdir, entrypoint: entrypoint, inline_env: false)
    run_argv(argv, env: child_env(env), size: size, timeout: timeout)
  end

  # Runs an argv from run_command under the same deadline as `run`, for a
  # caller that builds the argv itself. A docker argv without --name gets a
  # cf-test name so the deadline can remove its container; a native argv
  # (its trailing options hash dropped) runs in its own process group under
  # the size-class deadline. Returns [output, ChangeProcess::Result].
  def run_argv(argv, env: {}, size: :moderate, timeout: nil)
    argv = argv.reject { |a| a.is_a?(Hash) }
    if argv.first == 'docker' && %w[run create].include?(argv[1])
      name = argv[argv.index('--name') + 1] if argv.include?('--name')
      argv = argv[0..1] + [ '--name', name = test_container_name ] + argv[2..] unless name
      result = bounded(argv, name: name, env: env, size: size, timeout: timeout)
    else
      timeout ||= size_seconds(size)
      extend_test_limit(timeout + ChangeProcess::KILL_GRACE_SECONDS)
      result = ChangeProcess.run(Shellwords.join(argv), env: ENV.to_h.merge(env), chdir: Dir.pwd, timeout: timeout)
    end
    [ result.output, result ]
  end

  # True when a run's result says the call was killed at a deadline or a
  # stuck start (INFRA_FAILURE). A lane must read that as a failure, never as
  # a pass, an empty result, or "nothing found".
  def killed?(status) = status.is_a?(ChangeProcess::Result) && status.infra_failure?

  # Removes a named container with the bounded cleanup, for callers outside
  # this module. True when `docker rm -f` finished cleanly.
  def remove(name) = remove_container(name, CLEANUP_TIMEOUT)

  # Deadline classes for a container call, after Bazel's test sizes: short
  # 60 s, moderate 300 s (ffmpeg, browserless renders), long 900 s, eternal
  # 3600 s.
  SIZE_SECONDS = { short: 60, moderate: 300, long: 900, eternal: 3600 }.freeze
  # A container that has not left the Created state by this bound never will
  # on its own; the run is an infrastructure failure, not a slow test.
  START_TIMEOUT = 60
  CLEANUP_TIMEOUT = 30
  INSPECT_INTERVAL = 1.0
  RUN_LABEL = 'cf.owner'
  OUTPUT_TAIL_LINES = 50

  def size_seconds(size)
    SIZE_SECONDS.fetch(size.to_sym) do
      raise ArgumentError, "unknown size #{size.inspect}; one of #{SIZE_SECONDS.keys.join(', ')}"
    end
  end

  # The id every container of this process carries in its cf.owner label and
  # its name, so a deadline or the hang watchdog can find and remove them.
  def run_id
    ENV.fetch('CF_TEST_RUN_ID') { "#{Socket.gethostname[/\A[^.]+/]}-#{Process.pid}" }.gsub(/[^A-Za-z0-9_.-]/, '-')
  end

  def test_container_name
    @container_seq = (@container_seq || 0) + 1
    "cf-test-#{run_id}-#{@container_seq}"
  end

  # The labels every container gets: run id, pid, host.
  def run_labels
    [ '--label', "#{RUN_LABEL}=#{run_id}", '--label', "cf.pid=#{Process.pid}",
      '--label', "cf.host=#{Socket.gethostname}" ]
  end

  # Runs a docker client argv (`docker run ...`) under a deadline. While the
  # client runs, a bounded `docker inspect` must see the container leave
  # Created within `start_timeout`. On a deadline or a stuck start the
  # client's process group gets TERM then KILL, the container gets a
  # `docker rm -f` bounded at `cleanup_timeout`, and the result is
  # INFRA_FAILURE with the last 50 lines of output and the run's labelled
  # containers. A killed run is never PASS.
  def bounded(argv, name:, env: {}, size: :moderate, timeout: nil, start_timeout: START_TIMEOUT,
              cleanup_timeout: CLEANUP_TIMEOUT, grace: ChangeProcess::KILL_GRACE_SECONDS)
    require_docker_cap!(:bounded)
    timeout ||= size_seconds(size)
    extend_test_limit(timeout + grace + cleanup_timeout)
    stuck = start_watch(name, start_timeout)
    result = ChangeProcess.run(Shellwords.join(with_labels(argv)), env: ENV.to_h.merge(env), chdir: Dir.pwd,
                                                                   timeout: timeout, grace: grace, watch: stuck)
    return result unless result.timed_out

    reason = stuck.reason || "deadline #{format('%g', timeout)}s (size #{size}) passed"
    cleaned = remove_container(name, cleanup_timeout)
    infra_failure(result, reason, cleanup_timeout, cleanup: cleaned ? nil : name)
  end

  # Margin past a call's own bounds before the per-test timer may fire, so a
  # bounded call always reaches its own deadline and reports INFRA_FAILURE.
  TEST_LIMIT_MARGIN = 30

  # Raises the current test's hang-watchdog limit to cover this call, when
  # the watchdog is loaded (it is in every rake test run).
  def extend_test_limit(seconds)
    HangWatchdog.extend_current(seconds + TEST_LIMIT_MARGIN) if defined?(HangWatchdog)
  end

  # Inserts the run labels right after `docker run` or `docker create`.
  def with_labels(argv)
    at = argv.index { |a| %w[run create].include?(a) }
    return argv unless argv.first == 'docker' && at

    argv[0..at] + run_labels + argv[(at + 1)..]
  end

  # A watch proc for ChangeProcess.run: true once the container has sat in
  # Created for start_timeout. An absent container is not stuck: `docker run`
  # on an uncached image pulls first and creates nothing meanwhile, and the
  # call's size-class deadline covers that. `reason` names why.
  def start_watch(name, start_timeout)
    state = { up: false, reason: nil, last: nil, created_at: nil }
    watch = -> { start_stuck?(name, start_timeout, state) }
    watch.define_singleton_method(:reason) { state[:reason] }
    watch
  end

  def start_stuck?(name, start_timeout, state)
    return false if state[:up]

    now = ChangeProcess.now
    return false if state[:last] && now - state[:last] < [ INSPECT_INTERVAL, start_timeout / 4.0 ].min

    state[:last] = now
    status = container_state(name)
    state[:up] = true if status && status != 'created'
    return false if state[:up] || status.nil?

    state[:created_at] ||= now
    return false if now - state[:created_at] < start_timeout

    state[:reason] = "container #{name} stayed created past #{format('%g', start_timeout)}s"
    true
  end

  def container_state(name)
    out, ok = probe('docker', 'inspect', '-f', '{{.State.Status}}', name, timeout: 5, stderr: false)
    ok ? out.strip : nil
  end

  # True when the container is gone: `docker rm -f` finished cleanly, or
  # reported that no such container exists (the deadline hit during a pull,
  # before anything was created). A hung or otherwise failed rm is false.
  def remove_container(name, cleanup_timeout)
    result = ChangeProcess.run(Shellwords.join([ 'docker', 'rm', '-f', name ]), env: ENV.to_h, chdir: Dir.pwd,
                                                                                timeout: cleanup_timeout, grace: 1)
    result.success? || (!result.timed_out && result.output.match?(/no such container/i))
  rescue SystemCallError
    false
  end

  def infra_failure(result, reason, cleanup_timeout, cleanup: nil)
    left, = probe('docker', 'ps', '-a', '--filter', "label=#{RUN_LABEL}=#{run_id}", timeout: cleanup_timeout)
    tail = result.output.to_s.lines.last(OUTPUT_TAIL_LINES).join
    reason += "; cleanup failed: container #{cleanup} may remain" if cleanup
    output = "INFRA_FAILURE: #{reason}\n#{tail}\n[containers labelled #{RUN_LABEL}=#{run_id}]\n#{left}"
    ChangeProcess::Result.new(status: :fail, exit_code: result.exit_code, output: output, timed_out: true,
                              duration: result.duration, outcome: 'INFRA_FAILURE')
  end

  # The calling uid:gid. `user: :host` runs a container as it, so a file the
  # container writes into a bind mount is owned by the host user on Linux
  # (Docker Desktop on macOS maps ownership to the host user either way).
  # HOME points at a writable dir, since the uid has no home in the image.
  def host_user = "#{Process.uid}:#{Process.gid}"

  def user_args(user)
    return [] unless user
    return [ '--user', host_user, '-e', 'HOME=/tmp' ] if user == :host

    [ '--user', user ]
  end

  def child_env(env) = env.to_h { |key, value| [ key.to_s, value.to_s ] }

  # The argv `run` executes, split out so a test can assert the flags without
  # a docker daemon. The container command is always an argument list handed
  # to the image's entrypoint, never a shell string, so a path or value with
  # spaces or shell metacharacters stays one argument. A `mounts` value is a
  # String target or a Hash `{ target:, readonly: }`. `inline_env: false`
  # emits only `-e KEY`, for a caller that hands the values to the spawn; the
  # default inlines them, for callers that run the argv themselves with fixed,
  # non-secret build settings.
  def run_command(network:, image:, args:, env: {}, mounts: {}, name: nil, user: nil, workdir: nil, entrypoint: nil,
                  inline_env: true)
    if native?
      return native_command(image: image, args: args, env: env, mounts: mounts, workdir: workdir,
                            entrypoint: entrypoint, inline_env: inline_env)
    end

    require_docker_cap!(:run_command)
    cmd = [ 'docker', 'run', '--rm' ]
    cmd += [ '--entrypoint', entrypoint ] if entrypoint
    # Only a named container can match the sweep's prefix filter, so only it
    # needs the owner label that tells a live run from an orphan.
    cmd += [ '--name', name, '--label', "#{OWNER_LABEL}=#{Process.pid}" ] if name
    cmd += [ '--network', network ] if network
    cmd += host_gateway_args
    cmd += user_args(user)
    cmd += [ '-w', workdir ] if workdir
    env.each { |key, value| cmd += [ '-e', inline_env ? "#{key}=#{value}" : key.to_s ] }
    with_cache_links(mounts).each { |host, spec| cmd += mount_arg(host, spec) }
    cmd << image
    cmd + Array(args)
  end

  # The native-mode argv: the command itself, no docker prefix. The ffmpeg
  # image's entrypoint is `ffmpeg`, so a bare arg list gets it prepended; an
  # explicit entrypoint (sh, ffprobe) leads instead. A working directory
  # becomes `env -C`, inline env becomes `env K=V`, and the trailing options
  # hash (`pgroup: true`) makes the child its own process group so kill_job
  # can signal the whole tree. Image, network, name and user are ignored.
  def native_command(image:, args:, env:, mounts:, workdir:, entrypoint:, inline_env:)
    verify_native_mounts!(mounts)
    cmd = []
    cmd += [ 'env' ] if workdir || (inline_env && !env.empty?)
    cmd += [ '-C', workdir ] if workdir
    env.each { |key, value| cmd << "#{key}=#{value}" } if inline_env
    cmd << entrypoint if entrypoint
    cmd << 'ffmpeg' if !entrypoint && image == FFMPEG_IMAGE
    cmd + Array(args) + [ { pgroup: true } ]
  end

  # Exactly one mount, mapped to `/work`, and `/work` a symlink resolving to
  # that host path: one task renders exactly one root. A mountless probe
  # (the `df` disk preflight) touches no files and passes.
  def verify_native_mounts!(mounts)
    return if mounts.empty?

    pairs = mounts.map { |host, spec| [ host.to_s, spec.is_a?(Hash) ? spec.fetch(:target) : spec ] }
    unless pairs.size == 1 && pairs.first.last == '/work'
      raise NativeMountError, "native runner needs exactly one mount mapped to /work, got #{pairs.inspect}"
    end

    host = pairs.first.first
    link = native_work_link
    linked = File.symlink?(link) ? File.realpath(link) : nil
    return if linked && linked == (File.exist?(host) ? File.realpath(host) : host)

    raise NativeMountError, "native runner: /work must be a symlink to #{host}, found #{linked || 'no symlink'}"
  end

  # Where the /work symlink lives; the env override is a test hook.
  def native_work_link = ENV.fetch('CF_NATIVE_WORK_LINK', '/work')

  # Stops a job `run_command` started. `handle` is the container name in docker
  # mode, a pid (the process-group leader) in native mode: TERM the group, then
  # KILL it after NATIVE_KILL_GRACE_S if anything is left.
  def kill_job(handle, grace: NATIVE_KILL_GRACE_S)
    return system('docker', 'kill', handle.to_s, out: File::NULL, err: File::NULL) unless native?

    pgid = Integer(handle)
    Process.kill('TERM', -pgid)
    deadline = Time.now + grace
    sleep 0.05 while group_alive?(pgid) && Time.now < deadline
    Process.kill('KILL', -pgid) if group_alive?(pgid)
    true
  rescue Errno::ESRCH
    true
  end

  def group_alive?(pgid)
    Process.kill(0, -pgid)
    true
  rescue Errno::ESRCH, Errno::EPERM
    # EPERM: macOS reports an unreaped zombie group leader this way.
    false
  end

  # A mount source whose `.cache` is a symlink (cf:walkthrough's
  # CF_WALKTHROUGH_CACHE_ROOT) also mounts the link's target at the link's
  # own absolute path, so the link resolves inside the container too.
  def with_cache_links(mounts)
    return mounts if native?

    extra = mounts.keys.filter_map do |host|
      link = File.join(host.to_s, '.cache')
      next unless File.symlink?(link) && File.directory?(link)

      target = File.readlink(link)
      next unless target.start_with?('/')

      [ File.realpath(link), target ]
    end
    mounts.merge(extra.to_h.reject { |src, _| mounts.key?(src) })
  end

  # One bind mount as `--mount` with its source CSV-quoted, so a host path
  # holding `:` or `,` survives (the `-v host:container` form splits on `:`).
  # A double quote inside the path is doubled, the CSV escape.
  def mount_arg(host, spec)
    target, readonly = spec.is_a?(Hash) ? [ spec.fetch(:target), spec[:readonly] ] : [ spec, false ]
    source = %("source=#{host.to_s.gsub('"', '""')}")
    [ '--mount', [ 'type=bind', source, "target=#{target}", (readonly ? 'readonly' : nil) ].compact.join(',') ]
  end

  # Yields a Network the caller uses for the whole run: the app's own network
  # when the config names one (the runners reach services by name on it), or a
  # throwaway network created here and removed on exit.
  def with_network(configured)
    if configured && !configured.empty?
      yield Network.new(name: configured, owned: false)
    else
      create_ephemeral_network("cf-change-#{SecureRandom.hex(4)}") { |network| yield network }
    end
  end

  # A create failure (a name collision, a daemon hiccup) used to go unchecked:
  # the run proceeded as if a real network existed, only to fail confusingly
  # at the first container that tried to join it. Raising here with docker's
  # own output makes that failure immediate and named.
  def create_ephemeral_network(name)
    require_docker_cap!(:create_ephemeral_network)
    sweep_stale_networks_quietly
    out, status = Open3.capture2e('docker', 'network', 'create', '--label', "#{NETWORK_OWNED_LABEL}=1",
                                  '--label', "#{NETWORK_CREATED_LABEL}=#{Time.now.to_i}", name)
    raise "failed to create network '#{name}': #{out.strip}" unless status.success?

    begin
      yield Network.new(name: name, owned: true)
    ensure
      Open3.capture2e('docker', 'network', 'rm', name)
    end
  end

  # Starts one browserless Chromium container for the browser lanes (a11y and
  # viewport), scoped to the block. It joins the run network so it can reach the
  # target app by service name, and publishes 3000 on a loopback host port so the
  # host-side lane can POST scan scripts to its /function endpoint. Torn down on
  # exit whether the block succeeds or raises.
  #
  # `add_hosts` ("host:ip" strings) become extra `--add-host` mappings, so a
  # live walkthrough can reach an app by its own hostname. `local_tls_hosts`
  # (a ChangeLocalTls.allowed_hosts list) ignores certificate errors for those
  # hosts only; every other HTTPS request is aborted.
  # `mounts` maps a host dir to a container path, for evidence the browser
  # writes as downloads (the testcases lane's run dir at /cf-run).
  # `allow_file_protocol` lets a page open file:// urls, which browserless
  # refuses by default; only a container with nothing but a report dir
  # mounted should ask for it.
  def with_browserless(network:, add_hosts: [], local_tls_hosts: nil, mounts: {}, allow_file_protocol: false, run_id: nil, &block)
    return with_native_browserless(add_hosts, local_tls_hosts, mounts, &block) if native?

    require_docker_cap!(:with_browserless)
    token = SecureRandom.hex(8)
    name = browser_name(run_id)
    port = on_free_port(name) do |candidate|
      start_browserless(name, network, candidate, token, add_hosts, mounts, allow_file_protocol)
    end
    begin
      session = Browserless.new(port: port, token: token, local_tls_hosts: local_tls_hosts)
      session.wait_ready or raise 'browserless did not become ready'
      yield session
    ensure
      remove_container(name, CLEANUP_TIMEOUT)
    end
  end

  # Native mode: the browser is a sidecar the task did not start, so nothing
  # is started or removed. Live sessions (host aliases, local TLS) and mounts
  # cannot cross to a sidecar and are refused rather than silently dropped.
  def with_native_browserless(add_hosts, local_tls_hosts, mounts)
    raise NativeLiveRefused, 'native runner refuses live sessions (add_hosts)' unless Array(add_hosts).empty?
    raise NativeLiveRefused, 'native runner refuses live sessions (local TLS hosts)' if local_tls_hosts
    raise NativeMountError, 'native runner cannot mount into an external browserless' unless mounts.to_h.empty?

    endpoint = ENV['CF_BROWSERLESS_ENDPOINT'].to_s
    token = ENV['CF_BROWSERLESS_TOKEN'].to_s
    raise 'native runner needs CF_BROWSERLESS_ENDPOINT and CF_BROWSERLESS_TOKEN' if endpoint.empty? || token.empty?

    uri = URI(endpoint)
    session = Browserless.new(port: uri.port, token: token, host: uri.host)
    session.wait_ready or raise 'browserless did not become ready'
    yield session
  end

  # The longest a session may live (240 minute timebox plus grace), in ms, as
  # browserless's own TIMEOUT: -1 is read as 1 ms, so "unbounded" is a number.
  EXPLORE_TIMEOUT_MS = 15_000_000

  # One browserless container that outlives this process: the exploratory
  # engine's per-session browser, held by a detached daemon across many CLI
  # turns. It carries no owner-pid label (the starter exits at once) and an
  # unbounded browserless TIMEOUT (a CDP session would otherwise be cut at the
  # per-call limit); its own labels carry the deadline the sweeps act on.
  # Returns the Browserless handle once the container answers.
  def start_persistent_browserless(name:, labels:)
    token = SecureRandom.hex(8)
    limits = browserless_limits.merge('TIMEOUT' => EXPLORE_TIMEOUT_MS)
    port = on_free_port(name) do |candidate|
      argv = browserless_command(name, nil, candidate, token, [], {}, labels: labels, owner_pid: nil, limits: limits)
      run_browserless_start(argv, token)
    end

    handle = Browserless.new(port: port, token: token)
    return handle if handle.wait_ready

    Open3.capture2e('docker', 'rm', '-f', name)
    raise 'browserless did not become ready'
  end

  def start_browserless(name, network, port, token, add_hosts = [], mounts = {}, allow_file_protocol = false)
    argv = browserless_command(name, network, port, token, add_hosts, mounts, allow_file_protocol: allow_file_protocol)
    run_browserless_start(argv, token)
  end

  # docker's wording when the published host port was taken between free_port
  # closing it and the daemon binding it.
  PORT_BIND_FAILURE = /failed to bind host port|port is already allocated|address already in use/i
  PORT_START_ATTEMPTS = 3

  # Raised when `docker run` lost the host-port race; on_free_port retries it.
  class PortBindFailed < RuntimeError; end

  def run_browserless_start(argv, token)
    name = argv[argv.index('--name') + 1]
    out, status = start_detached(argv, name: name, env: { 'TOKEN' => token.to_s }, size: :moderate)
    return if status.success?

    message = "failed to start browserless container: #{out.strip}"
    raise(out.match?(PORT_BIND_FAILURE) ? PortBindFailed : RuntimeError, message)
  end

  # Yields a fresh free port to the container start and returns the port it
  # started on. A lost port race (PortBindFailed) removes any half-created
  # container of that name and tries again with a new port, at most
  # PORT_START_ATTEMPTS times; any other failure raises at once.
  def on_free_port(name)
    attempt = 0
    begin
      attempt += 1
      port = free_port
      yield port
      port
    rescue PortBindFailed
      remove_container(name, CLEANUP_TIMEOUT)
      retry if attempt < PORT_START_ATTEMPTS
      raise
    end
  end

  # The browser container's argv, split out for the same reason as
  # run_command: the host alias is asserted in a test, not in a docker run.
  def browserless_command(name, network, port, _token, add_hosts = [], mounts = {}, allow_file_protocol: false,
                          memory: browser_memory, labels: {}, owner_pid: Process.pid, limits: browserless_limits)
    cmd = [ 'docker', 'run', '-d', '--rm', '--name', name, '--memory', memory ]
    cmd += [ '--label', "#{OWNER_LABEL}=#{owner_pid}" ] if owner_pid
    labels.each { |key, value| cmd += [ '--label', "#{key}=#{value}" ] }
    cmd += [ '--network', network ] if network
    cmd += host_gateway_args
    Array(add_hosts).each { |entry| cmd += [ '--add-host', entry ] }
    mounts.to_h.each { |host, target| cmd += mount_arg(host, target) }
    cmd += [ '-p', "127.0.0.1:#{port}:3000", '-e', 'TOKEN' ]
    limits.each { |key, value| cmd += [ '-e', "#{key}=#{value}" ] }
    cmd += [ '-e', 'ALLOW_FILE_PROTOCOL=true' ] if allow_file_protocol
    cmd + [ BROWSERLESS_IMAGE ]
  end

  # The browser container's name: `cf-qa-<run_id>` for a run's first browser,
  # `cf-qa-<run_id>-<n>` for each later one in the same process, so a leftover
  # container is traceable to its run and a sweep can tell it is cf's. A caller
  # with no run id gets one from CF_RUN_ID, else this process's pid.
  def browser_name(run_id = nil)
    id = (run_id || ENV['CF_RUN_ID'] || "p#{Process.pid}").to_s.gsub(/[^A-Za-z0-9_.-]/, '-')[0, 60]
    count = BROWSER_NAME_LOCK.synchronize { BROWSER_NAME_COUNTS[id] += 1 } - 1
    count.zero? ? "#{QA_PREFIX}#{id}" : "#{QA_PREFIX}#{id}-#{count}"
  end

  # The memory cap every browser container gets: `defaults.browser_memory` from
  # the resource-floors config (the user's override file first, then the shipped
  # defaults), `2g` when neither sets a usable value. Config, not a schema key,
  # so raising it never needs a CHANGE.md version bump.
  def browser_memory(user_file: USER_FLOORS_FILE, shipped_file: SHIPPED_FLOORS_FILE)
    [ user_file, shipped_file ].each do |file|
      value = floors_defaults(file)['browser_memory'].to_s.strip
      return value.downcase if value.match?(/\A[1-9]\d*(\.\d+)?[bkmg]\z/i)
    end
    DEFAULT_BROWSER_MEMORY
  end

  def floors_defaults(file)
    parsed = File.file?(file) ? YAML.safe_load_file(file) : nil
    defaults = parsed.is_a?(Hash) ? parsed['defaults'] : nil
    defaults.is_a?(Hash) ? defaults : {}
  rescue Psych::Exception, SystemCallError
    {}
  end

  # browserless's own limiter settings, set explicitly rather than left to the
  # image defaults (CONCURRENT 10, QUEUED 10, TIMEOUT 30000 ms in v2.38.1;
  # the older MAX_CONCURRENT_SESSIONS, QUEUE_LENGTH and CONNECTION_TIMEOUT
  # names are aliases). TIMEOUT is the server-side job limit for any request
  # that carries no `timeout` query parameter, so it matches the per-call
  # FUNCTION_TIMEOUT_MS and the server is never stricter than the client.
  def browserless_limits
    { 'CONCURRENT' => 10, 'QUEUED' => 10, 'TIMEOUT' => Browserless::FUNCTION_TIMEOUT_MS }
  end

  # Prefix every ephemeral resource this platform creates carries, so a
  # container or network orphaned by a run that crashed before its own
  # teardown (a kill, an interrupted host) is identifiable and reclaimable.
  RESOURCE_PREFIX = 'cf-change-'

  # A browser container is `cf-qa-<run_id>[-<n>]`. Not under RESOURCE_PREFIX,
  # so `sweep` takes it by its own prefix (`sweep(prefix: QA_PREFIX)`).
  QA_PREFIX = 'cf-qa-'
  BROWSER_NAME_LOCK = Mutex.new
  BROWSER_NAME_COUNTS = Hash.new(0)

  # The cap comes from the resource-floors config, never a literal in a lane.
  DEFAULT_BROWSER_MEMORY = '2g'
  USER_FLOORS_FILE = File.join(Dir.home, '.claude', 'cf', 'config', 'resource_floors.yml')
  SHIPPED_FLOORS_FILE = begin
    config = File.expand_path('../config', __dir__)
    installed = File.join(config, 'resource_floors.defaults.yml')
    File.exist?(installed) ? installed : File.join(config, 'resource_floors.yml')
  end

  # Labels on every network cf creates. The stale-network sweep acts on these
  # and on nothing else: a network without them was not made by this code.
  NETWORK_OWNED_LABEL = 'cf.owned'
  NETWORK_CREATED_LABEL = 'cf.created_at'
  STALE_NETWORK_AGE_S = 3600

  # Label carrying the pid of the process that started a container, so a sweep
  # can tell a live run's container from an orphan.
  OWNER_LABEL = 'cf.owner_pid'

  # Labels on a persistent exploratory-session container: its session id and
  # the unix epoch after which no live session can own it.
  EXPLORE_SESSION_LABEL = 'cf.explore.session'
  EXPLORE_DEADLINE_LABEL = 'cf.explore.deadline'
  EXPLORE_DIR_LABEL = 'cf.explore.dir'

  # Persistent-session containers as [name, session id, deadline epoch, session
  # dir] rows. The dir label lets a sweep tell a session whose directory is gone
  # from one whose directory lives in a store this process is not looking at.
  def explore_containers
    fmt = [ '{{.Names}}', *[ EXPLORE_SESSION_LABEL, EXPLORE_DEADLINE_LABEL, EXPLORE_DIR_LABEL ].map { |l| "{{.Label \"#{l}\"}}" } ].join("\t")
    matching_names('docker', 'ps', '-a', '--filter', "label=#{EXPLORE_SESSION_LABEL}", '--format', fmt)
      .map { |row| row.split("\t", -1) }.select { |cols| cols.size == 4 }
      .map { |name, id, deadline, dir| [ name, id, deadline.to_i, dir ] }
  end

  # Force-removes persistent-session containers whose deadline has passed, the
  # label-based supervisor that does not depend on the session's own daemon.
  # Returns [name, session id] pairs removed.
  def sweep_expired_explore(now: Time.now)
    explore_containers.select { |_name, _id, deadline, _dir| deadline.positive? && deadline < now.to_i }
                      .each { |name, *| Open3.capture2e('docker', 'rm', '-f', name) }
                      .map { |name, id, *| [ name, id ] }
  end

  # Force-removes containers carrying `prefix` (default `cf-change-`) whose
  # owner process is gone, and networks carrying it. A container labelled with a
  # live owner pid belongs to a run in progress and is left alone; one with no
  # label (an older run, a lane container) is reaped by prefix as before. Tests
  # pass their own prefix so they never touch another run's resources.
  # Returns the names removed.
  def sweep(prefix: RESOURCE_PREFIX)
    sweep_expired_explore
    containers = orphaned_containers(prefix)
    containers.each { |name| Open3.capture2e('docker', 'rm', '-f', name) }
    networks = matching_names('docker', 'network', 'ls', '--filter', "name=#{prefix}", '--format', '{{.Name}}')
    networks.each { |name| Open3.capture2e('docker', 'network', 'rm', name) }
    { containers: containers, networks: networks }
  end

  # Removes cf-labeled networks that are idle and old: carrying cf.owned=1,
  # with zero attached containers, and cf.created_at at least `min_age_s`
  # ago. An unlabeled network, a young one and one with a container on it are
  # never touched, so a live run's network cannot be removed. Networks leaked
  # before the labels existed carry none; `sweep` (by name prefix) takes those.
  # `runner` takes an argv and returns stdout, raising when the command fails.
  # Returns the names removed.
  def sweep_stale_networks(min_age_s: STALE_NETWORK_AGE_S, now: Time.now, runner: nil)
    run = runner || method(:docker_output)
    names = run.call('docker', 'network', 'ls', '--filter', "label=#{NETWORK_OWNED_LABEL}=1", '--format', '{{.Name}}')
    names.split("\n").map(&:strip).reject(&:empty?).select { |name| stale_network?(name, min_age_s, now, run) }
         .select { |name| remove_network(run, name) }
  end

  def remove_network(run, name)
    run.call('docker', 'network', 'rm', name)
    true
  rescue StandardError
    false
  end

  def stale_network?(name, min_age_s, now, run)
    info = JSON.parse(run.call('docker', 'network', 'inspect', name)).first
    labels = info['Labels'] || {}
    created = Integer(labels[NETWORK_CREATED_LABEL].to_s, exception: false)
    labels[NETWORK_OWNED_LABEL] == '1' && created && (info['Containers'] || {}).empty? && now.to_i - created >= min_age_s
  rescue StandardError
    false
  end

  def sweep_stale_networks_quietly
    sweep_stale_networks
  rescue StandardError
    []
  end

  def docker_output(*argv)
    out, status = Open3.capture2e(*argv)
    raise "#{argv.first(3).join(' ')} failed: #{out.strip}" unless status.success?

    out
  end

  # Removes cf's containers whose recorded owner process is gone, so a crashed run's
  # browser does not take memory from the next one. Unlike `sweep` it never
  # touches one without the label, nor a network, so it is safe while other
  # runs are starting. Returns the names removed.
  def sweep_dead_owners
    rows = matching_names('docker', 'ps', '-a', '--filter', "label=#{OWNER_LABEL}", '--format', "{{.Names}} {{.Label \"#{OWNER_LABEL}\"}}")
    dead = rows.map(&:split).select { |name, pid| name.start_with?(RESOURCE_PREFIX, QA_PREFIX) && !pid_alive?(pid.to_i) }.map(&:first)
    # This repo's tests make containers with a dead owner on purpose.
    dead.reject { |name| name.start_with?("#{RESOURCE_PREFIX}test-") }.each { |name| remove(name) }
  end

  def orphaned_containers(prefix)
    rows = matching_names('docker', 'ps', '-a', '--filter', "name=#{prefix}", '--format', "{{.Names}} {{.Label \"#{OWNER_LABEL}\"}}")
    rows.map(&:split).reject { |_name, pid| pid && pid_alive?(pid.to_i) }.map(&:first)
  end

  def pid_alive?(pid)
    return false unless pid.positive?

    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  rescue Errno::EPERM
    true
  end

  def matching_names(*cmd, timeout: PROBE_TIMEOUT)
    out, ok = probe(*cmd, timeout: timeout)
    return [] unless ok

    out.split("\n").map(&:strip).reject(&:empty?)
  end

  # An OS-assigned free loopback port. Bind to 0 to let the kernel pick, read it
  # back, and close before docker publishes it. Another process can take the
  # port in that gap (seen under load in the full suite), so callers start the
  # container through on_free_port, which retries a lost bind on a new port.
  def free_port
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    server.close
    port
  end

  # A live network handle; `owned` tells the caller whether teardown already
  # happened in with_network (it did for an owned one).
  Network = Struct.new(:name, :owned, keyword_init: true)

  # A running browserless container reachable on the host loopback. It exposes
  # just enough to run a scan script in a fresh page: the /function endpoint takes
  # a JS module whose default export receives the puppeteer page, so a lane ships
  # its scan logic as a string and gets structured JSON back. This keeps the
  # browser automation in the browserless container, no host browser, no second
  # runner image to build.
  class Browserless
    require 'socket'

    READY_TRIES = 30
    READY_SLEEP = 1

    def initialize(port:, token:, local_tls_hosts: nil, host: '127.0.0.1')
      @host = host
      @port = port
      @token = token
      @local_tls_hosts = local_tls_hosts
    end

    def wait_ready
      READY_TRIES.times do
        return true if version_ok?

        sleep READY_SLEEP
      end
      false
    end

    # Runs `code` (an ES module exporting `default async ({ page }) => {...}`)
    # against a fresh page and returns the payload the module resolves with.
    # Raises on a transport or browserless-side error so a lane surfaces it as a
    # failing finding rather than a silent empty result.
    #
    # A browserless /function module returns `{ data, type }`, and browserless
    # echoes that whole envelope back as the JSON body rather than unwrapping it,
    # so the module's real result is under "data". Unwrap it here so a lane
    # receives the value it returned (its array of route results), not the
    # envelope. Treating the envelope as the result was what made the a11y and
    # browserless lanes crash with "no implicit conversion of String into
    # Integer": Array({data,type}) yields [key, value] pairs, and indexing a pair
    # by a string key raised.
    # browserless's own function-execution timeout defaults to well under our
    # client-side read_timeout below (30s in the stock image), so a module that
    # walks a multi-route/multi-viewport matrix with an auth login flow first
    # (as the browserless lane's real-app checks do) can legitimately exceed it
    # and gets killed server-side with "408 Request has timed out" even though
    # the client would have waited longer. Pass an explicit timeout in ms,
    # just under our own read_timeout, so browserless's limit is never the
    # first one hit.
    FUNCTION_TIMEOUT_MS = 115_000

    # A 408: browserless's limiter gave up on the job and no result came back.
    # Its own class so a caller whose module is a pure replay can re-run it;
    # a module that clicks or submits may have acted before the timeout, so
    # nothing here retries.
    class TimedOut < RuntimeError; end

    # A 429 or 503: the container's queue was full and the job never started.
    # Nothing ran, so a caller may retry it without replaying any action.
    class QueueRejected < RuntimeError; end

    QUEUE_REJECTION_CODES = %w[429 503].freeze

    # A 400 whose whole body is a DOM event's class name ("Event",
    # "ErrorEvent"): the page or browser raised a bare event, such as a
    # crashed target or a failed resource load, and browserless stringified
    # it. A script of ours that throws sends an Error with a message instead.
    # Its own class so a caller whose module is a pure replay can re-run it.
    class PageEvent < RuntimeError; end

    PAGE_EVENT_BODY = /\A\[?(?:object )?(?:[A-Z][A-Za-z]*)?Event\]?\s*\z/

    # The client read timeout for a call with browserless timeout `ms`: the
    # default call keeps its 120 s, a longer one waits 5 s past the server.
    def self.read_timeout_s(ms) = [ 120, (ms / 1000.0).ceil + 5 ].max

    # `timeout_ms` raises the per-call limit (a long live scene); the
    # `timeout` query parameter overrides the container's TIMEOUT.
    def run_function(code, launch_args: [], timeout_ms: FUNCTION_TIMEOUT_MS)
      if @local_tls_hosts
        code = ChangeLocalTls.wrap(code, @local_tls_hosts)
        launch_args = launch_args + [ ChangeLocalTls::LAUNCH_ARG ]
      end
      uri = URI(function_url(launch_args, timeout_ms: timeout_ms))
      send_module = -> { post(uri, code, 'application/javascript', read_timeout: self.class.read_timeout_s(timeout_ms)) }
      started = ChangeProcess.now
      response = send_module.call
      response = send_module.call if wrapper_navigation_timeout?(response)
      unless response.is_a?(Net::HTTPSuccess)
        failure = "browserless /function failed: #{response.code} #{response.body}" \
                  "#{self.class.elapsed_note(ChangeProcess.now - started, timeout_ms)}"
        raise TimedOut, failure if response.code.to_s == '408'
        raise QueueRejected, failure if QUEUE_REJECTION_CODES.include?(response.code.to_s)
        raise PageEvent, failure if response.code.to_s == '400' && response.body.to_s.match?(PAGE_EVENT_BODY)
        raise failure
      end

      unwrap(JSON.parse(response.body))
    end

    # How long the call took against its budget, so a 408 tells a stalled
    # browser (elapsed near the budget) from a job the limiter cut short.
    def self.elapsed_note(seconds, timeout_ms)
      " (after #{format('%.1f', seconds)}s of a #{format('%g', timeout_ms / 1000.0)}s budget)"
    end

    # browserless first loads its own function-runner page with puppeteer's
    # 30 s navigation default, outside the module's own error handling, so a
    # loaded host fails with a 500 "Navigation timeout of 30000 ms" before the
    # module has run a single line. Nothing ran, so run_function replays that
    # one case once. A failure inside the module comes back as a 400, and a
    # module's own navigation timeout is never a bare 500, so neither matches.
    WRAPPER_NAV_TIMEOUT = /\A\s*TimeoutError: Navigation timeout of 30000 ms exceeded\s*\z/

    def wrapper_navigation_timeout?(response)
      response.code.to_s == '500' && response.body.to_s.match?(WRAPPER_NAV_TIMEOUT)
    end

    # browserless runs the whole module as one puppeteer protocol call, which
    # gives up at puppeteer's default protocolTimeout however long `timeout`
    # allows. A call budgeted past it raises protocolTimeout to match.
    PROTOCOL_TIMEOUT_MS = 180_000

    # Chromium flags (e.g. --ignore-certificate-errors) go in browserless's
    # `launch` query parameter, which starts this call's browser with them;
    # so does a protocolTimeout for a call longer than PROTOCOL_TIMEOUT_MS.
    def function_url(launch_args = [], timeout_ms: FUNCTION_TIMEOUT_MS)
      url = "http://#{@host}:#{@port}/function?token=#{@token}&timeout=#{timeout_ms}"
      launch = launch_args.empty? ? {} : { 'args' => launch_args }
      launch['protocolTimeout'] = timeout_ms if timeout_ms > PROTOCOL_TIMEOUT_MS
      return url if launch.empty?

      "#{url}&launch=#{URI.encode_www_form_component(JSON.generate(launch))}"
    end

    # browserless echoes the module's `{ data, type }` return value back as the
    # JSON body rather than unwrapping it, so the real result is under "data".
    def unwrap(parsed)
      parsed.is_a?(Hash) && parsed.key?('data') ? parsed['data'] : parsed
    end

    def alive? = version_ok?

    # The CDP endpoint a host-side Playwright run connects to with
    # `chromium.connectOverCDP`. Loopback only; the token dies with the container.
    def ws_endpoint = "ws://#{@host}:#{@port}?token=#{@token}"

    private

    def version_ok?
      uri = URI("http://#{@host}:#{@port}/json/version?token=#{@token}")
      Net::HTTP.get_response(uri).is_a?(Net::HTTPSuccess)
    rescue StandardError
      false
    end

    def post(uri, body, content_type, read_timeout: 120)
      http = Net::HTTP.new(uri.host, uri.port)
      http.read_timeout = read_timeout
      request = Net::HTTP::Post.new(uri)
      request['Content-Type'] = content_type
      request.body = body
      http.request(request)
    end
  end
end
