# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
require "json"
require "time"
require_relative "../scripts/tap_ledger"

class TapLedgerTest < Minitest::Test
  REPO = "repo:github.com/acme/widgets"
  OTHER = "repo:github.com/acme/other"

  def setup
    @dir = Dir.mktmpdir
    @seq = 0
  end

  def teardown = FileUtils.remove_entry(@dir)

  def t(text) = Time.iso8601(text)

  def ledger(repo = REPO) = TapLedger.new(repo_id: repo, change_dir: @dir)

  def row(event, id, type: "carve-out", at: "2026-12-01T09:00:00Z", approved_at: nil, repo: REPO)
    TapLedger.append(repo_id: repo, event: event, type: type, request_id: id, now: t(at), approved_at: approved_at, change_dir: @dir)
  end

  # A receipt file the way the recorder writes one, in the store for its type.
  def receipt(type, at, repo: REPO, id: nil, expires: nil, recorded_at: nil, dir: nil)
    @seq += 1
    id ||= "req-#{@seq}"
    body = { "type" => type, "repo" => repo, "request_id" => id }
    body["autopilot_expires_at"] = expires if expires
    json = JSON.generate(body)
    record = { "repo" => repo, "proof" => { "body" => json, "receipt" => { "payload" => JSON.generate("accepted_at" => at, "request_id" => id) } },
               "recorded_at" => recorded_at || at }
    store = dir || { "carve-out" => "carve_outs", "release" => "releases", "run-script" => "run-scripts", "autopilot" => "autopilot" }.fetch(type)
    FileUtils.mkdir_p(File.join(@dir, store))
    File.write(File.join(@dir, store, "#{id}.json"), JSON.generate(record))
    [ id, ApprovalConsole::Canonical.body_sha256(json) ]
  end

  def window_report(**opts) = ledger.report(**opts)["windows"]

  def test_rows_append_and_parse
    row("requested", "a")
    row("approved", "a", approved_at: "2026-12-01T09:01:00Z")
    rows = ledger.rows
    assert_equal %w[requested approved], rows.map { |r| r["event"] }
    assert_equal({ "v" => 1, "source" => "console", "repo" => "acme/widgets", "request_id" => "a" }, rows.first.slice("v", "source", "repo", "request_id"))
    assert_equal "2026-12-01T09:01:00Z", rows.last["approved_at"]
  end

  def test_an_unknown_event_is_refused
    assert_raises(ArgumentError) { row("bogus", "a") }
  end

  def test_concurrent_appends_both_land
    threads = Array.new(8) { |i| Thread.new { 10.times { |j| row("requested", "r#{i}-#{j}") } } }
    threads.each(&:join)
    assert_equal 80, ledger.rows.size
  end

  def test_unparsable_lines_are_skipped
    row("requested", "a")
    File.open(TapLedger.ledger_file(REPO, @dir), "a") { |f| f.puts "{not json" }
    assert_equal 1, ledger.rows.size
  end

  def test_report_counts_by_type_and_day_from_receipts_and_rows
    id1, = receipt("carve-out", "2026-12-01T10:00:00Z")
    id2, = receipt("release", "2026-12-02T10:00:00Z")
    row("approved", id1, approved_at: "2026-12-01T10:00:00Z")
    row("approved", id2, type: "release", approved_at: "2026-12-02T10:00:00Z")
    taps = ledger.report["taps"]
    assert_equal({ "carve-out" => 1, "release" => 1 }, taps.map(&:type).tally)
    assert_equal %w[2026-12-01 2026-12-02], taps.map { |tap| tap.at.utc.strftime("%F") }.sort
  end

  def test_repeated_record_calls_for_one_approval_count_once
    id, = receipt("carve-out", "2026-12-01T10:00:00Z")
    3.times { row("approved", id, approved_at: "2026-12-01T10:00:00Z") }
    report = ledger.report
    assert_equal 1, report["taps"].size
    assert_empty report["flags"]["unlogged"]
  end

  def test_other_repos_are_left_out
    receipt("carve-out", "2026-12-01T10:00:00Z", repo: OTHER)
    assert_empty ledger.report["taps"]
  end

  def test_a_receipt_with_no_row_is_unlogged_and_a_row_with_no_receipt_is_unreconciled
    id, = receipt("carve-out", "2026-12-01T10:00:00Z")
    row("approved", "ghost", approved_at: "2026-12-01T11:00:00Z")
    report = ledger.report
    assert_equal [ id ], report["flags"]["unlogged"]
    assert_equal [ "ghost" ], report["flags"]["unreconciled"]
    assert_equal 2, report["taps"].size
  end

  def test_a_window_with_one_tap_inside_counts_two
    row("requested", "seed", at: "2026-11-30T00:00:00Z")
    row("denied", "seed", at: "2026-11-30T00:01:00Z")
    own, = receipt("autopilot", "2026-12-01T10:00:00Z", expires: "2026-12-01T20:00:00Z")
    row("approved", own, type: "autopilot", at: "2026-12-01T10:00:00Z", approved_at: "2026-12-01T10:00:00Z")
    tap, = receipt("carve-out", "2026-12-01T12:00:00Z")
    row("approved", tap, approved_at: "2026-12-01T12:00:00Z")
    windows = window_report
    assert_equal 1, windows.size
    assert_equal 2, windows.first["count"]
    refute windows.first["incomplete"]
  end

  def test_a_window_with_an_unlogged_receipt_is_incomplete_with_no_count
    row("denied", "seed", at: "2026-11-30T00:00:00Z")
    own, = receipt("autopilot", "2026-12-01T10:00:00Z", expires: "2026-12-01T20:00:00Z")
    row("approved", own, type: "autopilot", approved_at: "2026-12-01T10:00:00Z")
    receipt("carve-out", "2026-12-01T12:00:00Z")
    window = window_report.first
    assert window["incomplete"]
    assert_nil window["count"]
    assert_includes window["reasons"].join, "unlogged"
  end

  def test_window_boundary_is_inclusive_at_the_signed_start_and_exclusive_before
    row("denied", "seed", at: "2026-11-30T00:00:00Z")
    own, = receipt("autopilot", "2026-12-01T10:00:00Z", expires: "2026-12-01T20:00:00Z")
    row("approved", own, type: "autopilot", approved_at: "2026-12-01T10:00:00Z")
    before, = receipt("carve-out", "2026-12-01T09:59:59Z")
    at_start, = receipt("carve-out", "2026-12-01T10:00:00Z")
    [ before, at_start ].each { |id| row("approved", id, approved_at: "x") }
    assert_equal 2, window_report.first["count"]
  end

  def test_a_windows_own_approval_inside_an_earlier_window_counts_only_for_itself
    row("denied", "seed", at: "2026-11-30T00:00:00Z")
    first, = receipt("autopilot", "2026-12-01T10:00:00Z", expires: "2026-12-01T20:00:00Z")
    second, = receipt("autopilot", "2026-12-01T12:00:00Z", expires: "2026-12-01T22:00:00Z")
    [ first, second ].each { |id| row("approved", id, type: "autopilot", approved_at: "x") }
    assert_equal [ 1, 1 ], window_report.map { |w| w["count"] }
  end

  def test_an_ended_window_stops_at_its_tombstone
    row("denied", "seed", at: "2026-11-30T00:00:00Z")
    own, sha = receipt("autopilot", "2026-12-01T10:00:00Z", expires: "2026-12-01T20:00:00Z")
    row("approved", own, type: "autopilot", approved_at: "x")
    File.write(File.join(@dir, "autopilot", "#{sha}.ended"), JSON.generate("ended_at" => "2026-12-01T11:00:00Z"))
    late, = receipt("carve-out", "2026-12-01T12:00:00Z")
    row("approved", late, approved_at: "x")
    assert_equal 1, window_report.first["count"]
  end

  def test_a_requested_row_with_no_outcome_marks_the_window_incomplete
    row("denied", "seed", at: "2026-11-30T00:00:00Z")
    own, = receipt("autopilot", "2026-12-01T10:00:00Z", expires: "2026-12-01T20:00:00Z")
    row("approved", own, type: "autopilot", approved_at: "x")
    row("requested", "dead", at: "2026-12-01T13:00:00Z")
    window = window_report.first
    assert window["incomplete"]
    assert_nil window["count"]
    assert_includes window["reasons"].join, "no final outcome"
  end

  def test_a_ledger_that_starts_after_the_window_began_is_a_gap
    own, = receipt("autopilot", "2026-12-01T10:00:00Z", expires: "2026-12-01T20:00:00Z")
    row("approved", own, type: "autopilot", at: "2026-12-01T10:30:00Z", approved_at: "2026-12-01T10:00:00Z")
    assert_includes window_report.first["reasons"].join, "ledger starts after"
  end

  def test_a_period_never_clips_a_window
    row("denied", "seed", at: "2026-11-30T00:00:00Z")
    own, = receipt("autopilot", "2026-12-01T10:00:00Z", expires: "2026-12-01T20:00:00Z")
    row("approved", own, type: "autopilot", approved_at: "x")
    late, = receipt("carve-out", "2026-12-01T18:00:00Z")
    row("approved", late, approved_at: "x")
    assert_equal 2, window_report(until_time: t("2026-12-01T12:00:00Z")).first["count"]
  end

  def test_an_autopilot_approval_with_no_receipt_is_flagged_and_the_report_still_runs
    row("approved", "ghost", type: "autopilot", approved_at: "2026-12-01T10:00:00Z")
    report = ledger.report
    assert_equal [ "ghost" ], report["flags"]["unreconciled"]
    assert_empty report["windows"]
  end

  def test_baseline_leaves_out_overrides_other_repos_and_dates
    receipt("carve-out", "2026-11-20T10:00:00Z")
    receipt("release", "2026-12-01T23:00:00Z")
    receipt("run-script", "2026-12-02T00:00:00Z")
    receipt("carve-out", "2026-11-20T10:00:00Z", repo: OTHER)
    FileUtils.mkdir_p(File.join(@dir, "carve_outs"))
    File.write(File.join(@dir, "carve_outs", "x.override"), JSON.generate("repo" => REPO, "recorded_at" => "2026-11-21T00:00:00Z"))
    data = TapBaseline.new(change_dir: @dir).run(repo_slug: "acme/widgets", from: "2026-11-20", to: "2026-12-01")
    assert_equal 2, data["total"]
    assert_equal({ "carve-out" => 1, "release" => 1 }, data["by_type"])
  end

  def test_cli_prints_two_for_a_window_and_incomplete_for_an_unlogged_one
    row("denied", "seed", at: "2026-11-30T00:00:00Z")
    own, = receipt("autopilot", "2026-12-01T10:00:00Z", expires: "2026-12-01T20:00:00Z")
    row("approved", own, type: "autopilot", approved_at: "x")
    tap, = receipt("carve-out", "2026-12-01T12:00:00Z")
    row("approved", tap, approved_at: "x")
    own2, = receipt("autopilot", "2026-12-03T10:00:00Z", expires: "2026-12-03T20:00:00Z")
    row("approved", own2, type: "autopilot", approved_at: "x")
    receipt("carve-out", "2026-12-03T12:00:00Z")
    out = StringIO.new
    Dir.chdir(Dir.mktmpdir) do
      system("git", "init", "-q")
      system("git", "remote", "add", "origin", "git@github.com:acme/widgets.git")
      assert_equal 0, TapLedgerCLI.run(%w[report --by window], out: out, change_dir: @dir)
    end
    lines = out.string.lines
    assert_match(/: 2\z/, lines[0].strip)
    assert_match(/: incomplete \(unlogged receipt/, lines[1])
  end

  def test_baseline_cli_needs_its_flags
    assert_equal 2, TapLedgerCLI.run(%w[baseline], out: StringIO.new, err: StringIO.new, change_dir: @dir)
  end
end
