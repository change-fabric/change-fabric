# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"
require_relative "../scripts/mutation_report"

# Paired-run reader for mutation reports. Reports are built in a temp dir with
# the shape of the Stryker JSON schema; one clean pair is also committed under
# test/fixtures/mutation_report/clean.
class MutationReportTest < Minitest::Test
  FIXTURES = File.expand_path("fixtures/mutation_report", __dir__)

  def setup
    @dir = Dir.mktmpdir
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def mutant(index, status, path: "src/a.js", replacement: "x !== y")
    { "id" => index.to_s, "mutatorName" => "EqualityOperator", "replacement" => replacement, "status" => status,
      "location" => { "start" => { "line" => index, "column" => 5 }, "end" => { "line" => index, "column" => 11 } } }
  end

  # statuses: { index => status }; paths default to src/a.js.
  def write_report(name, statuses, path: "src/a.js", drop: [], mutate: {})
    mutants = statuses.except(*drop).map do |index, status|
      entry = mutant(index, status, path: path)
      mutate.fetch(index, {}).each { |k, v| v.nil? ? entry.delete(k) : entry[k] = v }
      entry
    end
    file = File.join(@dir, name)
    File.write(file, JSON.generate("schemaVersion" => "2", "thresholds" => { "high" => 80, "low" => 60 },
                                   "files" => { path => { "language" => "javascript", "source" => "", "mutants" => mutants } }))
    file
  end

  def report(args)
    out = StringIO.new
    code = MutationReport::CLI.run([ "report", *args, "--json" ], out: out)
    assert_equal 0, code
    JSON.parse(out.string)
  end

  def text_report(args)
    out = StringIO.new
    assert_equal 0, MutationReport::CLI.run([ "report", *args ], out: out)
    out.string
  end

  BASELINES = %w[--real-baseline pass --stripped-baseline pass].freeze

  def hundred(overrides = {})
    (1..100).to_h { |i| [ i, overrides.fetch(i, i <= 60 ? "Killed" : "Survived") ] }
  end

  def test_clean_pair_gives_adjusted_score_from_assertion_kills
    full = File.join(FIXTURES, "clean/full.json")
    stripped = File.join(FIXTURES, "clean/stripped.json")
    data = report([ "--full", full, "--stripped", stripped, *BASELINES ])
    overall = data["overall"]
    assert_equal "available", data["crash_classification"]
    assert_equal 10, overall["included"]
    assert_equal 4, overall["crash_kills"]
    assert_equal 3, overall["assertion_kills"]
    assert_in_delta 0.7, overall["raw_score"], 0.0001
    assert_in_delta 3.0 / (10 - 4), overall["adjusted_score"], 0.0001
    assert_equal 3, data["survivors"].size
    assert_equal [ 8, 9, 10 ], data["survivors"].map { |s| s["line"] }
  end

  def test_text_report_lists_fields_and_survivors
    full = File.join(FIXTURES, "clean/full.json")
    stripped = File.join(FIXTURES, "clean/stripped.json")
    text = text_report([ "--full", full, "--stripped", stripped, *BASELINES ])
    assert_includes text, "crash kills: 4"
    assert_includes text, "assertion kills: 3"
    assert_includes text, "adjusted score: 50.0%"
    assert_includes text, "src/a.js:8:5 EqualityOperator"
  end

  def test_unmatched_flaky_and_timeout_are_excluded_by_reason
    status = hundred(10 => "Timeout")
    full = write_report("full.json", status)
    flaky_full = write_report("full2.json", status.merge(20 => "Survived"))
    stripped = write_report("stripped.json", status, drop: [ 99 ])
    stripped2 = write_report("stripped2.json", status, drop: [ 99 ])
    data = report([ "--full", "#{full},#{flaky_full}", "--stripped", "#{stripped},#{stripped2}", *BASELINES ])
    assert_equal "available", data["crash_classification"], data["unavailable_reason"].to_s
    excluded = data["overall"]["excluded"]
    assert_equal({ "unmatched" => 1, "flaky" => 1, "timeout" => 1 }, excluded)
    assert_equal 97, data["overall"]["included"]
  end

  def test_too_many_unmatched_makes_key_sets_differ
    status = hundred
    full = write_report("full.json", status)
    stripped = write_report("stripped.json", status, drop: [ 1, 2, 3 ])
    data = report([ "--full", full, "--stripped", stripped, *BASELINES ])
    assert_equal "unavailable", data["crash_classification"]
    assert_match(/key sets differ/, data["unavailable_reason"])
    assert_nil data["overall"]["adjusted_score"]
    assert_nil data["overall"]["crash_kills"]
    assert_in_delta 0.6, data["overall"]["raw_score"], 0.0001
  end

  def test_disjoint_key_sets_are_unavailable
    full = write_report("full.json", hundred)
    stripped = write_report("stripped.json", hundred, path: "src/other.js")
    data = report([ "--full", full, "--stripped", stripped, *BASELINES ])
    assert_equal "unavailable", data["crash_classification"]
    assert_match(/key sets differ/, data["unavailable_reason"])
  end

  def test_missing_stripped_report_is_unavailable_with_raw_score
    full = write_report("full.json", { 1 => "Killed", 2 => "Survived" })
    data = report([ "--full", full, *BASELINES ])
    assert_equal "unavailable", data["crash_classification"]
    assert_match(/no stripped report/, data["unavailable_reason"])
    assert_nil data["overall"]["adjusted_score"]
    assert_in_delta 0.5, data["overall"]["raw_score"], 0.0001
    text = text_report([ "--full", full ])
    assert_includes text, "crash classification: unavailable (no stripped report was given)"
    assert_includes text, "adjusted score: unavailable"
  end

  def test_unreadable_stripped_report_is_unavailable
    full = write_report("full.json", { 1 => "Killed" })
    data = report([ "--full", full, "--stripped", File.join(@dir, "nope.json"), *BASELINES ])
    assert_equal "unavailable", data["crash_classification"]
    assert(data["notes"].any? { |n| n.include?("unreadable") })
  end

  def test_failed_baseline_is_unavailable
    status = { 1 => "Killed", 2 => "Survived" }
    full = write_report("full.json", status)
    stripped = write_report("stripped.json", status)
    data = report([ "--full", full, "--stripped", stripped, "--real-baseline", "pass", "--stripped-baseline", "fail" ])
    assert_equal "unavailable", data["crash_classification"]
    assert_match(/stripped baseline failed/, data["unavailable_reason"])
    assert_nil data["overall"]["adjusted_score"]
  end

  def test_unreported_baseline_is_unavailable
    status = { 1 => "Killed" }
    full = write_report("full.json", status)
    stripped = write_report("stripped.json", status)
    data = report([ "--full", full, "--stripped", stripped ])
    assert_match(/baseline was not reported/, data["unavailable_reason"])
  end

  def test_zero_adjusted_denominator_prints_no_number
    status = { 1 => "Killed", 2 => "Killed" }
    full = write_report("full.json", status)
    stripped = write_report("stripped.json", status)
    data = report([ "--full", full, "--stripped", stripped, *BASELINES ])
    assert_equal "available", data["crash_classification"]
    assert_equal 2, data["overall"]["crash_kills"]
    assert_nil data["overall"]["adjusted_score"]
    assert_match(/zero mutants/, data["overall"]["adjusted_unavailable"])
    assert_includes text_report([ "--full", full, "--stripped", stripped, *BASELINES ]), "adjusted score: unavailable"
  end

  def test_report_without_replacement_cannot_classify
    status = { 1 => "Killed", 2 => "Survived" }
    full = write_report("full.json", status, mutate: { 1 => { "replacement" => nil } })
    stripped = write_report("stripped.json", status)
    data = report([ "--full", full, "--stripped", stripped, *BASELINES ])
    assert_equal "unavailable", data["crash_classification"]
    assert_match(/does not expose/, data["unavailable_reason"])
  end

  def test_excluded_files_are_counted_by_reason
    status = { 1 => "Killed", 2 => "Survived" }
    full = write_report("full.json", status)
    stripped = write_report("stripped.json", status)
    data = report([ "--full", full, "--stripped", stripped, "--exclude-files", "src/a.js", *BASELINES ])
    assert_equal({ "excluded_file" => 2 }, data["overall"]["excluded"])
    assert_equal 0, data["overall"]["included"]
  end

  def test_no_coverage_counts_as_survived
    status = { 1 => "NoCoverage", 2 => "Killed" }
    full = write_report("full.json", status)
    data = report([ "--full", full ])
    assert_equal 1, data["overall"]["survived"]
    assert_equal 1, data["survivors"].size
  end

  def test_has_no_threshold_flag_and_exits_zero_on_any_input
    source = File.read(File.expand_path("../scripts/mutation_report.rb", __dir__))
    refute_match(/threshold|--break|--min/i, source.lines.reject { |l| l.start_with?("#") }.join)
    [ [], [ "bogus" ], [ "report" ], [ "report", "--full", "/no/such" ] ].each do |argv|
      assert_equal 0, MutationReport::CLI.run(argv, out: StringIO.new)
    end
  end
end
