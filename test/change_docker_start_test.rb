# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"
require_relative "require_docker"
require_relative "../scripts/change_docker"

# Detached starts, the start-and-exit availability probe, run_argv and
# require_docker!, all against a fake docker on PATH with short injected
# bounds. FAKE_INFO, FAKE_IMAGES, FAKE_RUN and FAKE_STATE pick its answers.
class ChangeDockerStartTest < Minitest::Test
  FAKE = <<~SH
    #!/bin/sh
    echo "$*" >> "$FAKE_LOG"
    case "$1" in
      info) [ "$FAKE_INFO" = hang ] && exec sleep 30; echo ok ;;
      image) case " $FAKE_IMAGES " in *" $3 "*) echo '[]' ;; *) exit 1 ;; esac ;;
      run)
        case "$FAKE_RUN" in
          hang) exec sleep 30 ;;
          fail) echo "boom"; exit 125 ;;
          *) echo "cid123"; exit 0 ;;
        esac ;;
      inspect) echo "${FAKE_STATE:-running}" ;;
      rm) echo removed ;;
      ps) echo "NAMES" ;;
    esac
  SH
  KEYS = %w[PATH FAKE_LOG FAKE_INFO FAKE_IMAGES FAKE_RUN FAKE_STATE CF_TEST_RUN_ID CF_DOCKER_RUNNER].freeze

  def setup
    @dir = Dir.mktmpdir("cf-fake-docker")
    File.write(File.join(@dir, "docker"), FAKE)
    File.chmod(0o755, File.join(@dir, "docker"))
    @log = File.join(@dir, "calls.log")
    @saved = ENV.to_h.slice(*KEYS)
    ENV["PATH"] = "#{@dir}:#{ENV.fetch('PATH')}"
    ENV["FAKE_LOG"] = @log
    ENV["CF_TEST_RUN_ID"] = "start-test"
    ENV["FAKE_IMAGES"] = ChangeDocker::NODE_IMAGE
    ENV.delete("CF_DOCKER_RUNNER")
    ChangeDocker.reset_docker_status!
  end

  def teardown
    KEYS.each { |key| @saved.key?(key) ? ENV[key] = @saved[key] : ENV.delete(key) }
    ChangeDocker.reset_docker_status!
    FileUtils.rm_rf(@dir)
  end

  def calls = File.exist?(@log) ? File.readlines(@log, chomp: true) : []

  def start(**opts)
    ChangeDocker.start_detached(%w[docker run -d --rm --name cf-qa-x img], name: "cf-qa-x",
                                **{ timeout: 1, start_timeout: 0.5, cleanup_timeout: 1, grace: 0.2 }.merge(opts))
  end

  def test_a_detached_start_that_runs_returns_with_labels
    _out, result = start
    assert_predicate result, :success?
    assert_includes calls.find { |line| line.start_with?("run ") }, "--label cf.owner=start-test"
  end

  def test_a_hung_detached_start_is_infra_failure_and_removed
    ENV["FAKE_RUN"] = "hang"
    error = assert_raises(ChangeDocker::InfraFailure) { start }
    assert_match(/\AINFRA_FAILURE: deadline 1s/, error.message)
    assert_includes calls, "rm -f cf-qa-x"
  end

  def test_a_detached_container_left_in_created_is_infra_failure
    ENV["FAKE_STATE"] = "created"
    error = assert_raises(ChangeDocker::InfraFailure) { start }
    assert_includes error.message, "stayed created past 0.5s"
    assert_includes calls, "rm -f cf-qa-x"
  end

  def test_status_is_no_daemon_when_info_does_not_answer
    ENV["FAKE_INFO"] = "hang"
    _, err = capture_subprocess_io { assert_equal :no_daemon, ChangeDocker.docker_status(timeout: 0.3, cache: false) }
    assert_includes err, "docker info did not answer"
  end

  def test_status_is_cannot_start_when_the_probe_container_sits_in_created
    ENV["FAKE_RUN"] = "hang"
    ENV["FAKE_STATE"] = "created"
    assert_equal :cannot_start, ChangeDocker.docker_status(start_timeout: 0.5, cache: false)
    run = calls.find { |line| line.start_with?("run ") }
    assert_includes run, "--pull never"
    assert_includes run, ChangeDocker::NODE_IMAGE
  end

  def test_status_is_ok_and_cached_once_per_process
    assert_equal :ok, ChangeDocker.docker_status
    assert_equal :ok, ChangeDocker.docker_status
    assert_equal 1, calls.count { |line| line.start_with?("run ") }
    assert ChangeDocker.available?
  end

  def test_with_no_local_probe_image_info_alone_decides_and_says_so
    ENV["FAKE_IMAGES"] = ""
    _, err = capture_subprocess_io { assert_equal :ok, ChangeDocker.docker_status(cache: false) }
    assert_includes err, "no probe image is present locally"
    refute(calls.any? { |line| line.start_with?("run ") })
  end

  def test_run_argv_names_an_unnamed_docker_run_and_bounds_a_native_argv
    _out, result = ChangeDocker.run_argv(%w[docker run --rm img], timeout: 1)
    assert_predicate result, :success?
    assert_match(/ --name cf-test-start-test-\d+ --rm img/, calls.find { |line| line.start_with?("run ") })
    started = ChangeProcess.now
    _out, result = ChangeDocker.run_argv([ "sleep", "30", { pgroup: true } ], timeout: 0.5)
    assert_equal "INFRA_FAILURE", result.outcome
    assert_operator ChangeProcess.now - started, :<, 15
  end

  def test_require_docker_flunks_in_ci_and_skips_locally
    error = assert_raises(Minitest::Assertion) { require_docker!(ci: true, status: :cannot_start) }
    refute_kind_of Minitest::Skip, error
    assert_equal "INFRA_FAILURE: docker daemon answers but cannot start containers", error.message
    skipped = assert_raises(Minitest::Skip) { require_docker!(ci: false, status: :no_daemon) }
    assert_equal "docker not available", skipped.message
    assert_nil require_docker!(ci: true, status: :ok)
  end
end
