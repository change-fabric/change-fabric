# frozen_string_literal: true

require "json"
require "fileutils"
require "tmpdir"
require_relative "test_helpers"
require_relative "#{SKILL_SCRIPTS}/epic_drift"

class EpicDriftTest < Minitest::Test
  FIXTURES = File.expand_path("fixtures/epic", __dir__)
  DRIFT = File.join(FIXTURES, "drift")
  CLEAN = File.join(FIXTURES, "clean/epic.md")
  PLANS = File.join(FIXTURES, "clean/plans")

  def setup
    @home = Dir.mktmpdir
    @prev_home = ENV["HOME"]
    ENV["HOME"] = @home
  end

  def teardown
    ENV["HOME"] = @prev_home
    FileUtils.remove_entry(@home)
  end

  def drift(epic_path = CLEAN, gh_case = nil, plans: PLANS)
    dir = gh_case ? File.join(DRIFT, gh_case) : File.join(@home, "no-gh")
    EpicDrift.run(EpicStore.load(epic_path, plans_root: plans), EpicGh::Fake.new(dir))
  end

  def kinds(result) = result.findings.map { |line| line.split(":").first }

  def test_clean_fixture_has_zero_findings
    result = drift

    assert_empty result.findings
    assert_empty result.unknown
    assert_predicate result, :ok?
  end

  def test_untouched_leaf_reports_nothing
    result = drift(CLEAN, "untouched_leaf")

    assert_empty result.findings
  end

  def test_edge_violated_when_dependent_merged_and_prerequisite_open
    result = drift(CLEAN, "edge_open_prereq")

    assert_equal [ "edge_violated: P2#Phase 1 is merged but its prerequisite P1#Phase 1 is not" ], result.findings
  end

  def test_edge_violated_when_both_merged_in_the_wrong_order
    result = drift(CLEAN, "edge_merge_order")

    assert_equal %w[edge_violated], kinds(result)
    assert_match(/P2#Phase 1 merged \(2026-01-01.*before its prerequisite P1#Phase 1/, result.findings.first)
  end

  def test_unavailable_prerequisite_evidence_is_unknown_not_a_violation
    result = drift(CLEAN, "edge_unknown_prereq")

    assert_empty result.findings
    assert_equal 1, result.unknown.size
    assert_match(/\Aunknown_evidence: P1#Phase 1 \(gh:/, result.unknown.first)
    refute_predicate result, :ok?
  end

  def test_missing_work_names_a_skipped_prerequisite
    result = drift(CLEAN, "missing_work")

    assert_includes kinds(result), "missing_work"
    assert_includes result.findings, "missing_work: P1#Phase 1 has no PR but P2#Phase 1 already merged"
  end

  def test_stale_digest
    result = drift(File.join(DRIFT, "epics/stale_digest.md"))

    assert_equal [ "stale_digest: P2 plan.md changed since the epic was agreed" ], result.findings
  end

  def test_orphan_criterion_reuses_epic_check
    result = drift(File.join(FIXTURES, "defects/orphan_criterion.md"))

    assert_equal %w[orphan_criterion], kinds(result)
  end

  def test_unowned_criterion_is_reported
    text = File.read(CLEAN).sub("owner: demo/web-sso", "owner: ''")
    path = File.join(@home, "epic.md")
    File.write(path, text)

    assert_equal [ "orphan_criterion: SC1 has no owner" ], drift(path).findings
  end

  def test_merged_without_pr_when_plan_marks_a_phase_done
    root = File.join(DRIFT, "status_done")
    result = drift(File.join(root, "epic.md"), plans: File.join(root, "plans"))

    assert_equal [ "merged_without_pr: P1#Phase 1 is marked Status: done in plan.md but has no linked PR" ],
                 result.findings
  end

  def test_path_overlap_when_two_plans_claim_one_changed_file
    result = drift(File.join(DRIFT, "epics/path_overlap.md"), "path_overlap")

    assert_equal [ "path_overlap: P2 and P4 in sample-org/api both claim app/auth/token.rb" ], result.findings
  end

  def test_disjoint_paths_do_not_overlap
    assert_empty drift(CLEAN, "path_disjoint").findings
  end

  def test_out_of_scope_repo_from_a_stack_record
    write_stack("third-org/stray", [ { "number" => 9, "phase" => "demo/web-sso#Phase 1" } ])
    write_stack("sample-org/web", [ { "number" => 10, "phase" => "demo/web-sso#Phase 1" } ], file: "ok.json")
    write_stack("third-org/other", [ { "number" => 11, "phase" => "demo/unrelated#Phase 1" } ], file: "other.json")

    assert_equal [ "out_of_scope_repo: PR 9 in third-org/stray is linked to demo/web-sso#Phase 1 but " \
                   "third-org/stray is not in repos" ], drift.findings
  end

  def test_cli_exit_codes_and_output
    out = StringIO.new
    code = EpicDrift::CLI.run([ "--fake-gh", File.join(DRIFT, "edge_open_prereq"), "--plans-root", PLANS, CLEAN ],
                              out:, err: StringIO.new)

    assert_equal 1, code
    assert_match(/\Aedge_violated: /, out.string)
    assert_includes out.string, EpicDrift::NOTE
  end

  def test_cli_clean_exits_zero
    out = StringIO.new
    code = EpicDrift::CLI.run([ "--json", "--fake-gh", File.join(@home, "none"), "--plans-root", PLANS, CLEAN ],
                              out:, err: StringIO.new)

    assert_equal 0, code
    assert_empty JSON.parse(out.string)["findings"]
  end

  def test_cli_usage_error
    err = StringIO.new

    assert_equal 2, EpicDrift::CLI.run([ "--bogus" ], out: StringIO.new, err:)
    assert_match(/usage/, err.string)
  end

  private

  def write_stack(repo, prs, file: "demo.json")
    dir = File.join(StackStore.root, StackStore.repo_dir(EpicStatus.repo_id(repo)))
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, file), JSON.generate({ "repo" => repo, "prs" => prs }))
  end
end
