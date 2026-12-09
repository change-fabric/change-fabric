# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require_relative "../scripts/test_shards"

# verify against shard reports that carry a run report: each way a shard can
# look green without having run its files fails with a named reason.
class TestShardsVerifyTest < Minitest::Test
  FILES = %w[test/a_test.rb test/b_test.rb test/c_test.rb test/d_test.rb].freeze
  ALLOWED = [ [ "test/a_test.rb", "test_opt_in" ] ].freeze

  def entry(file, runs: 5, skips: [], outcome: "PASS")
    { "file" => file, "runs" => runs, "skips" => skips, "outcome" => outcome }
  end

  def reports
    FILES.each_slice(2).with_index(1).map do |files, i|
      { "shard" => "#{i}/2", "files" => files, "runs" => 1500, "loaded" => files.map { |f| entry(f) } }
    end
  end

  def problems(list) = TestShards.problems(list, FILES, allowed: ALLOWED)

  def test_complete_loaded_reports_pass
    assert_empty problems(reports)
  end

  def test_a_planned_file_that_did_not_load_fails
    list = reports
    list[0]["loaded"].pop
    assert_includes problems(list), "shard 1/2 planned but did not load: test/b_test.rb"
  end

  def test_a_file_loaded_in_two_shards_fails
    list = reports
    list[1]["files"] << "test/a_test.rb"
    list[1]["loaded"] << entry("test/a_test.rb")
    assert_includes problems(list), "ran in more than one shard: test/a_test.rb"
  end

  def test_a_file_with_zero_runs_fails
    list = reports
    list[1]["loaded"][0]["runs"] = 0
    assert_includes problems(list), "shard 2/2 loaded test/c_test.rb with 0 runs"
  end

  def test_a_shard_under_the_floor_fails
    list = reports
    list[0]["runs"] = 999
    list[1]["runs"] = 5000
    assert_includes problems(list), "shard 1/2 ran 999 tests, under the per-shard floor 1000"
  end

  def test_an_unlisted_skip_fails_and_a_listed_one_passes
    list = reports
    list[0]["loaded"][0]["skips"] = [ { "name" => "test_opt_in", "message" => "set X" } ]
    assert_empty problems(list)
    list[1]["loaded"][0]["skips"] = [ { "name" => "test_needs_docker", "message" => "docker not available" } ]
    assert_includes problems(list),
                    "shard 2/2 skip not on the allowlist: test/c_test.rb test_needs_docker (docker not available)"
  end

  def test_an_incomplete_or_infra_outcome_fails
    list = reports
    list[0]["loaded"][1]["outcome"] = "INCOMPLETE"
    list[1]["loaded"][1]["outcome"] = "INFRA_FAILURE"
    errors = problems(list)
    assert_includes errors, "shard 1/2 test/b_test.rb ended INCOMPLETE"
    assert_includes errors, "shard 2/2 test/d_test.rb ended INFRA_FAILURE"
  end

  def test_require_run_report_fails_a_report_without_one
    list = reports
    list[1].delete("loaded")
    assert_empty problems(list)
    assert_includes TestShards.problems(list, FILES, allowed: ALLOWED, require_run_report: true),
                    "shard 2/2 carries no run report"
  end

  def test_report_reads_a_run_report_and_a_missing_one_loads_nothing
    Dir.mktmpdir do |dir|
      log = File.join(dir, "log")
      File.write(log, "1500 runs, 9000 assertions, 0 failures, 0 errors, 0 skips\n")
      run_report = File.join(dir, "run.jsonl")
      File.write(run_report, "#{JSON.generate(entry('test/x_test.rb'))}\n")
      dest = File.join(dir, "out.json")
      TestShards.cli([ "report", "1/4", log, dest, "--run-report", run_report ], out: StringIO.new)
      assert_equal [ "test/x_test.rb" ], JSON.parse(File.read(dest))["loaded"].map { |e| e["file"] }
      TestShards.cli([ "report", "1/4", log, dest, "--run-report", File.join(dir, "absent.jsonl") ], out: StringIO.new)
      assert_equal [], JSON.parse(File.read(dest))["loaded"]
      assert_equal 2, TestShards.cli([ "report", "1/4", log, dest, run_report ], out: StringIO.new, err: StringIO.new)
    end
  end
end
