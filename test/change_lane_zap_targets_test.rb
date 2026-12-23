# frozen_string_literal: true

require "minitest/autorun"
require_relative "../scripts/change_config"
require_relative "../scripts/change_lane_zap"
require "json"
require "tmpdir"

# The zap lane's own #targets must delegate to ChangeConfig::LaneConfig#targets
# rather than resolve the list itself, so the lane and `doctor`'s resolved
# -target report can never disagree about what a scan is actually about to hit.
class ChangeLaneZapTargetsTest < Minitest::Test
  Ctx = Struct.new(:network, :target_url, :health_url) do
    def browserless = nil
    def log(_message) = nil
  end

  def lane(config_hash, target_url: "http://app:3000")
    config = ChangeConfig::LaneConfig.new("zap", config_hash, "/repo")
    ChangeLaneZap.new(config, Ctx.new("net", target_url))
  end

  def killed = ChangeProcess::Result.new(status: :fail, exit_code: nil, timed_out: true, outcome: "INFRA_FAILURE",
                              output: "INFRA_FAILURE: deadline 3600s (size eternal) passed\n")

  # A scan killed at its deadline never finished: no report means a failing
  # finding, never "no alerts", and a partial report keeps its alerts but
  # still fails.
  def test_a_killed_scan_without_a_report_fails
    Dir.mktmpdir do |dir|
      rows = lane({}).send(:alerts_findings, "http://app:3000", File.join(dir, "report.json"), killed, killed.output)
      assert_equal [ "fail" ], rows.map(&:status)
      assert_match(/did not finish: INFRA_FAILURE/, rows.first.detail)
    end
  end

  def test_a_killed_scan_with_a_partial_report_still_fails
    Dir.mktmpdir do |dir|
      report = File.join(dir, "report.json")
      File.write(report, JSON.generate("site" => [ { "alerts" => [ { "riskcode" => "1", "alert" => "x", "name" => "x" } ] } ]))
      rows = lane({}).send(:alerts_findings, "http://app:3000", report, killed, killed.output)
      assert_equal %w[fail warn], rows.map(&:status)
      assert_equal [ "x", "low" ], [ rows.last.detail, rows.last.severity ]
    end
  end

  # Through the public run: the Result from ChangeDocker.run reaches the
  # findings. One target is killed, one scans clean; the lane fails and the
  # clean target's row is still there.
  def test_run_fails_a_killed_target_and_keeps_the_clean_one
    original = ChangeDocker.method(:run)
    dead = killed
    ChangeDocker.define_singleton_method(:run) do |args:, mounts:, **|
      target = args[args.index("-t") + 1]
      next [ dead.output, dead ] if target.include?("slow")

      File.write(File.join(mounts.keys.first, "report.json"), '{"site":[]}')
      [ "done", ChangeProcess::Result.new(status: :pass, exit_code: 0, outcome: "PASS", output: "done") ]
    end
    rows = lane({ "targets" => %w[http://slow:3000 http://fast:3000] }).run
    assert_equal [ [ "http://slow:3000", "fail" ], [ "http://fast:3000", "pass" ] ], rows.map { |r| [ r.target, r.status ] }
    assert_equal "no alerts", rows.last.detail
  ensure
    ChangeDocker.define_singleton_method(:run, original)
  end

  def test_targets_delegates_to_the_config
    zap = lane({ "targets" => [ "/admin" ] }, target_url: "http://app:3000")
    assert_equal [ "http://app:3000/admin" ], zap.send(:targets)
  end

  def test_absent_targets_defaults_to_the_context_target_url
    zap = lane({}, target_url: "http://app:3000")
    assert_equal [ "http://app:3000" ], zap.send(:targets)
  end

  def test_mode_defaults_to_baseline
    assert_equal "baseline", lane({}).mode
  end

  # An active scan is refused before any container starts: the lane returns
  # one failing finding and never reaches ChangeDocker.run.
  def test_full_mode_is_refused_without_a_docker_call
    zap = lane({ "mode" => "full" })
    called = false
    original = ChangeDocker.method(:run)
    ChangeDocker.define_singleton_method(:run) { |**| called = true }
    findings = zap.run
    assert_equal 1, findings.size
    assert_equal "fail", findings.first.status
    assert_match(/refused mode 'full'/, findings.first.detail)
    refute called, "an active scan must never reach docker here"
  ensure
    ChangeDocker.define_singleton_method(:run, original) if original
  end
end
