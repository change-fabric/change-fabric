# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require_relative "../scripts/roast"

# The canonical round-N.response.json shape and the `roast.rb respond` helper
# that writes one from round-N.json.
class RoastResponseTest < Minitest::Test
  CRITIC = {
    "score" => 6,
    "issues" => [
      { "priority" => "P1", "where" => "Phase 2", "problem" => "No rollback", "fix" => "Add a rollback step" },
      { "priority" => "P2", "screen" => "goal", "problem" => "Vague outcome", "fix" => "Name the metric" }
    ]
  }.freeze

  def setup
    @dir = Dir.mktmpdir
    @out = StringIO.new
    File.write(File.join(@dir, "round-1.json"), JSON.generate(CRITIC))
  end

  def teardown = FileUtils.rm_rf(@dir)

  def respond(*args) = Roast::Cli.run([ "respond", "--out-dir", @dir, "--round", "1", *args ], out: @out)

  def written = JSON.parse(File.read(File.join(@dir, "round-1.response.json")))

  def verdicts(rows)
    path = File.join(@dir, "v.json")
    File.write(path, JSON.generate(rows))
    path
  end

  def test_accept_all_writes_a_valid_response_per_issue
    assert_equal 0, respond("--accept-all"), @out.string
    rows = written["responses"]
    assert_equal [ "Phase 2", "goal" ], rows.map { |r| r["where"] }
    assert_equal %w[accept accept], rows.map { |r| r["verdict"] }
    assert_equal "Add a rollback step", rows.first["change"]
    assert_empty RoastResponse.problems(written, CRITIC)
  end

  def test_respond_keeps_the_followups_ledger_already_in_the_file
    path = File.join(@dir, "round-1.response.json")
    File.write(path, JSON.generate("responses" => [], "followups" => [ { "id" => "f1", "outcome" => "mitigated" } ]))
    assert_equal 0, respond("--accept-all"), @out.string
    assert_equal [ { "id" => "f1", "outcome" => "mitigated" } ], written["followups"]
    assert_equal 2, written["responses"].size
  end

  def test_verdicts_file_maps_one_verdict_per_issue_in_order
    file = verdicts([ { "verdict" => "accept", "change" => "Added rollback" },
                      { "verdict" => "rebut", "reason" => "goal.md names it" } ])
    assert_equal 0, respond("--verdicts", file), @out.string
    assert_equal "Added rollback", written["responses"].first["change"]
    assert_equal "rebut", written["responses"].last["verdict"]
    assert_equal "goal.md names it", written["responses"].last["reason"]
  end

  def test_verdicts_file_with_a_wrong_count_is_refused
    assert_equal 1, respond("--verdicts", verdicts([ { "verdict" => "accept" } ]))
    refute File.exist?(File.join(@dir, "round-1.response.json"))
  end

  def test_rebut_without_reason_is_refused
    assert_equal 1, respond("--verdicts", verdicts([ { "verdict" => "accept" }, { "verdict" => "rebut" } ]))
    assert_match "reason", @out.string
  end

  def test_needs_exactly_one_mode_and_a_round_file
    assert_equal 2, respond("--accept-all", "--verdicts", "x.json")
    assert_equal 2, Roast::Cli.run([ "respond", "--out-dir", @dir, "--accept-all" ], out: @out)
    assert_equal 1, Roast::Cli.run([ "respond", "--out-dir", @dir, "--round", "9", "--accept-all" ], out: @out)
  end

  def test_a_round_with_no_issues_gets_an_empty_list
    File.write(File.join(@dir, "round-1.json"), JSON.generate("score" => 9, "issues" => []))
    assert_equal 0, respond("--accept-all")
    assert_equal({ "responses" => [] }, written)
  end

  def test_problems_name_each_shape_fault
    assert_match "responses", RoastResponse.problems({}, CRITIC).first
    bad = { "responses" => [ { "problem" => "x", "verdict" => "maybe" } ] }
    found = RoastResponse.problems(bad, CRITIC).join("\n")
    assert_match "verdict", found
    assert_match "2 issue", found
  end

  def test_legacy_screen_key_is_accepted
    ok = { "responses" => CRITIC["issues"].map { |i| { "screen" => "x", "problem" => i["problem"], "verdict" => "accept", "change" => "c" } } }
    assert_empty RoastResponse.problems(ok, CRITIC)
  end

  def test_respond_video_is_dispatched_before_the_video_review_handler
    File.write(File.join(@dir, "round-1.video.json"), JSON.generate("score" => 5, "summary" => "s", "issues" => [ { "priority" => "P1", "where" => "intro", "problem" => "p", "fix" => "f" } ]))
    assert_equal 0, Roast::Cli.run([ "respond", "--out-dir", @dir, "--video" ], out: @out)
    assert File.file?(File.join(@dir, "round-1.video.response.json"))
  end

  def test_a_filled_scaffold_passes_the_response_validator
    critic = { "issues" => [ { "priority" => "P1", "where" => "intro", "problem" => "Caption hides nav", "fix" => "Move it" },
                             { "priority" => "P2", "where" => "map", "problem" => "Tab missing", "fix" => "Retime" } ] }
    rows = Roast.response_scaffold(critic, 1)
    rows["responses"][0].merge!("verdict" => "accept", "change" => "Moved the caption")
    rows["responses"][1].merge!("verdict" => "rebut", "reason" => "Product UI")
    assert_empty RoastResponse.problems(rows, critic)
  end

  # The evidence bar reads `reproduced` from the row to verify a test citation.
  def test_build_keeps_a_reproduced_test_citation_and_drops_anything_but_true
    critic = { "issues" => [ { "priority" => "P1", "where" => "a", "problem" => "p1", "fix" => "f" },
                             { "priority" => "P1", "where" => "b", "problem" => "p2", "fix" => "f" },
                             { "priority" => "P1", "where" => "c", "problem" => "p3", "fix" => "f" } ] }
    verdicts = [ { "verdict" => "accept", "reproduced" => true }, { "verdict" => "accept", "reproduced" => "yes" }, { "verdict" => "accept" } ]
    rows = RoastResponse.build(critic, verdicts)["responses"]
    assert_equal [ true, nil, nil ], rows.map { |r| r["reproduced"] }
  end
  def test_verdict_rows_carry_their_issue_ids
    file = verdicts([ { "verdict" => "accept", "change" => "Added rollback" },
                      { "verdict" => "rebut", "reason" => "goal.md names it" } ])
    assert_equal 0, respond("--verdicts", file), @out.string
    assert_equal %w[R1-P1-1 R1-P2-1], written["responses"].map { |row| row["id"] }
  end

  # The documented path: a reproduced test citation given through --verdicts
  # must verify, so the P1 it backs still blocks.
  def test_a_reproduced_verdict_verifies_its_test_citation_at_decide
    critic = { "score" => 6, "issues" => [
      { "priority" => "P1", "where" => "x", "problem" => "Breaks on empty input", "fix" => "Guard it",
        "evidence" => { "kind" => "test", "quote" => "test_empty_input", "ref" => "test/x_test.rb" } }
    ] }
    File.write(File.join(@dir, "round-1.json"), JSON.generate(critic))
    assert_equal 0, respond("--verdicts", verdicts([ { "verdict" => "accept", "change" => "Guarded", "reproduced" => true } ])), @out.string
    history = [ { round: 1, critic: critic, response: written } ]
    verified = Roast.evidence_split(history.last, ->(_path) { })
    assert_equal [ %w[R1-P1-1], [] ], [ verified.first.map { |issue| issue["id"] }, verified.last ]
  end
end
