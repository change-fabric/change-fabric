# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"
require_relative "../scripts/change_docker"

# A fake docker client on PATH stands in for a hung client or daemon, so the
# deadline is tested with short injected bounds and never touches the real
# daemon. FAKE_RUN picks what `docker run` does, FAKE_STATE what `docker
# inspect` reports, FAKE_RM whether `docker rm -f` hangs. Every call is logged.
class ChangeDockerDeadlineTest < Minitest::Test
  FAKE = <<~SH
    #!/bin/sh
    echo "$*" >> "$FAKE_LOG"
    case "$1" in
      run)
        echo "starting"
        case "$FAKE_RUN" in
          hang) exec sleep 30 ;;
          fail) exit 3 ;;
          slow) sleep 1.5; echo done; exit 0 ;;
          *) echo done; exit 0 ;;
        esac ;;
      inspect)
        [ "$FAKE_STATE" = absent ] && { echo "No such object" >&2; exit 1; }
        echo "${FAKE_STATE:-running}" ;;
      rm)
        case "$FAKE_RM" in
          hang) exec sleep 30 ;;
          absent) echo "Error response from daemon: No such container: $3" >&2; exit 1 ;;
          fail) echo "Error response from daemon: removal already in progress" >&2; exit 1 ;;
          *) echo removed ;;
        esac ;;
      ps) echo "NAMES"; echo "cf-test-left" ;;
    esac
  SH

  def setup
    @dir = Dir.mktmpdir("cf-fake-docker")
    File.write(File.join(@dir, "docker"), FAKE)
    File.chmod(0o755, File.join(@dir, "docker"))
    @log = File.join(@dir, "calls.log")
    @saved = ENV.to_h.slice("PATH", "FAKE_LOG", "FAKE_RUN", "FAKE_STATE", "FAKE_RM", "CF_TEST_RUN_ID",
                            "CF_DOCKER_RUNNER")
    ENV["PATH"] = "#{@dir}:#{ENV.fetch('PATH')}"
    ENV["FAKE_LOG"] = @log
    ENV["CF_TEST_RUN_ID"] = "deadline-test"
    ENV.delete("CF_DOCKER_RUNNER")
  end

  def teardown
    %w[PATH FAKE_LOG FAKE_RUN FAKE_STATE FAKE_RM CF_TEST_RUN_ID CF_DOCKER_RUNNER].each do |key|
      @saved.key?(key) ? ENV[key] = @saved[key] : ENV.delete(key)
    end
    FileUtils.rm_rf(@dir)
  end

  def calls = File.exist?(@log) ? File.readlines(@log, chomp: true) : []

  # Wall-clock bound: the configured budget plus load slack, kept well below the
  # fake's 30 s hang, so a real hang fails but a loaded machine does not.
  LOAD_SLACK = 10
  DEFAULTS = { timeout: 1, start_timeout: 5, cleanup_timeout: 1, grace: 0.2 }.freeze

  def budget(first, **opts)
    o = DEFAULTS.merge(opts)
    o[first] + o[:grace] + o[:cleanup_timeout] + LOAD_SLACK
  end

  def bounded(**opts)
    started = ChangeProcess.now
    result = ChangeDocker.bounded(%w[docker run --rm --name cf-test-x img], name: "cf-test-x",
                                  **DEFAULTS.merge(opts))
    [ result, ChangeProcess.now - started ]
  end

  def test_a_hung_client_is_killed_at_the_deadline_and_removed
    ENV["FAKE_RUN"] = "hang"
    result, took = bounded
    assert_equal "INFRA_FAILURE", result.outcome
    refute_predicate result, :success?
    assert_operator took, :<, budget(:timeout)
    assert_includes calls, "rm -f cf-test-x"
    assert_includes result.output, "deadline 1s"
    assert_includes result.output, "starting"
    assert_includes result.output, "cf-test-left"
  end

  def test_a_container_left_in_created_fails_at_the_start_bound
    ENV["FAKE_RUN"] = "hang"
    ENV["FAKE_STATE"] = "created"
    result, took = bounded(timeout: 30, start_timeout: 0.5)
    assert_equal "INFRA_FAILURE", result.outcome
    assert_operator took, :<, budget(:start_timeout, timeout: 30, start_timeout: 0.5)
    assert_match(/stayed created past 0.5s/, result.output)
    assert_includes calls, "rm -f cf-test-x"
  end

  # docker run pulls an uncached image before it creates anything, so a
  # container that is absent past the start bound is not stuck.
  def test_an_absent_container_past_the_start_bound_still_runs_to_success
    ENV["FAKE_RUN"] = "slow"
    ENV["FAKE_STATE"] = "absent"
    result, = bounded(timeout: 10, start_timeout: 0.5)
    assert_equal "PASS", result.outcome
  end

  def test_a_cleanup_that_hangs_is_bounded_and_named
    ENV["FAKE_RUN"] = "hang"
    ENV["FAKE_RM"] = "hang"
    result, took = bounded
    assert_equal "INFRA_FAILURE", result.outcome
    assert_operator took, :<, budget(:timeout)
    assert_includes calls, "rm -f cf-test-x"
    assert_includes result.output, "cleanup failed: container cf-test-x may remain"
  end

  # A deadline hit during a pull leaves no container: rm saying so is clean.
  def test_an_absent_container_at_cleanup_is_not_a_cleanup_failure
    ENV["FAKE_RUN"] = "hang"
    ENV["FAKE_RM"] = "absent"
    result, = bounded
    assert_equal "INFRA_FAILURE", result.outcome
    refute_includes result.output, "cleanup failed"
  end

  def test_a_failed_rm_is_a_cleanup_failure
    ENV["FAKE_RUN"] = "hang"
    ENV["FAKE_RM"] = "fail"
    result, = bounded
    assert_includes result.output, "cleanup failed: container cf-test-x may remain"
  end

  def test_the_run_labels_the_container_with_owner_pid_and_host
    ENV["FAKE_RUN"] = "ok"
    result, = bounded
    assert_equal "PASS", result.outcome
    run = calls.find { |line| line.start_with?("run ") }
    assert_includes run, "--label cf.owner=deadline-test"
    assert_includes run, "--label cf.pid=#{Process.pid}"
    assert_includes run, "--label cf.host="
  end

  def test_a_failing_container_is_a_test_failure_not_infra
    ENV["FAKE_RUN"] = "fail"
    result, = bounded
    assert_equal "TEST_FAILURE", result.outcome
    assert_equal 3, result.exitstatus
  end

  def test_run_names_an_unnamed_container_and_bounds_it
    ENV["FAKE_RUN"] = "ok"
    out, result = ChangeDocker.run(network: nil, image: "img", args: %w[cmd])
    assert_equal "PASS", result.outcome
    assert_includes out, "done"
    assert_match(/--name cf-test-deadline-test-\d+/, calls.find { |line| line.start_with?("run ") })
  end
end
