# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "digest"
require_relative "test_helpers"
require_relative "#{SKILL_SCRIPTS}/epic_replan"

class EpicReplanTest < Minitest::Test
  CLEAN = File.expand_path("fixtures/epic/clean", __dir__)
  PLAN_DIRS = { "P1" => "demo/shared-token-client", "P2" => "demo/api-token-issue",
                "P3" => "demo/web-sso", "P4" => "demo/api-audit-log" }.freeze

  def setup
    @root = File.realpath(Dir.mktmpdir)
    FileUtils.cp_r(File.join(CLEAN, "plans", "."), @root)
    FileUtils.mkdir_p(File.join(@root, "epics/sample"))
    FileUtils.cp(File.join(CLEAN, "epic.md"), epic_path)
    @work = File.join(@root, "work")
    FileUtils.mkdir_p(@work)
  end

  def teardown = FileUtils.rm_rf(@root)

  def epic_path = File.join(@root, "epics/sample/epic.md")

  def plan_path(id) = File.join(@root, PLAN_DIRS.fetch(id), "plan.md")

  def epic = EpicStore.load(epic_path, plans_root: @root)

  def sha(path) = Digest::SHA256.file(path).hexdigest

  # A candidate file: the live plan with one extra paragraph.
  def candidate(id, extra = "Replanned: tokens now carry an audience claim.\n")
    path = File.join(@work, "#{id}.md")
    File.write(path, File.read(plan_path(id)) + "\n#{extra}")
    path
  end

  def propose(changed: [ "P2" ], plans: { "P2" => candidate("P2") }, epic_file: nil)
    EpicReplan.propose(epic, reason: "audience claim added", changed:,
                             candidates: { "epic" => epic_file, "plans" => plans })
  end

  def snapshot = PLAN_DIRS.keys.to_h { |id| [ id, [ File.read(plan_path(id)), File.mtime(plan_path(id)) ] ] }

  def test_propose_writes_a_reviewable_diff_and_changes_nothing
    before = snapshot
    epic_before = File.read(epic_path)
    result = propose

    assert_predicate result, :ok?, result.lines.inspect
    assert_equal 1, result.number
    assert_equal before, snapshot
    assert_equal epic_before, File.read(epic_path)
    diff = File.read(File.join(@root, "epics/sample/replan-1.diff"))

    assert_includes diff, "--- a/demo/api-token-issue/plan.md"
    assert_includes diff, "+Replanned: tokens now carry an audience claim."
    meta = YAML.safe_load(File.read(File.join(@root, "epics/sample/replan-1.md"))[/\A---\n(.*?)\n---\n/m, 1])

    assert_equal %w[P2 P3], meta["affected"]
    assert_equal false, meta["applied"]
    assert_equal sha(plan_path("P2")), meta["base"]["demo/api-token-issue/plan.md"]
  end

  def test_propose_numbers_increase
    propose
    result = propose(plans: { "P2" => candidate("P2", "Second change.\n") })

    assert_equal 2, result.number
  end

  def test_propose_refuses_a_candidate_outside_the_affected_set
    result = propose(plans: { "P2" => candidate("P2"), "P4" => candidate("P4") })

    refute_predicate result, :ok?
    assert_match(/out_of_scope_candidate: P4/, result.lines.join)
    refute_path_exists File.join(@root, "epics/sample/replan-1.md")
  end

  def test_propose_refuses_an_unchanged_candidate_and_leaves_no_proposal
    same = File.join(@work, "same.md")
    FileUtils.cp(plan_path("P2"), same)
    result = propose(plans: { "P2" => same })

    refute_predicate result, :ok?
    assert_match(/identical/, result.lines.join)
    assert_empty EpicReplan.proposal_numbers(File.join(@root, "epics/sample"))
  end

  def test_a_stale_digest_is_the_default_changed_input
    File.write(plan_path("P1"), "#{File.read(plan_path('P1'))}\nEdited after the epic was accepted.\n")
    result = propose(changed: [], plans: { "P1" => candidate("P1") })

    assert_predicate result, :ok?, result.lines.inspect
    meta = YAML.safe_load(File.read(File.join(@root, "epics/sample/replan-1.md"))[/\A---\n(.*?)\n---\n/m, 1])

    assert_equal %w[P1 P2 P3], meta["affected"]
    assert_equal [ "P1" ], meta["changed"]
  end

  def test_unknown_change_is_reported
    result = propose(changed: [ "P9" ])

    assert_match(/unknown_change: P9/, result.lines.join)
  end

  def test_apply_refuses_without_confirmation
    propose
    before = snapshot
    result = EpicReplan.apply(epic, 1)

    refute_predicate result, :ok?
    assert_match(/not_confirmed/, result.lines.join)
    assert_equal before, snapshot
    assert_equal 1, epic.epic_rev
  end

  def test_apply_touches_only_the_approved_plan_and_bumps_the_epic
    other_digests = epic.digests.reject { |id, _| id == "P2" }
    propose
    before = snapshot
    result = EpicReplan.apply(epic, 1, confirmed: true)

    assert_predicate result, :ok?, result.lines.inspect
    after = snapshot

    refute_equal before["P2"], after["P2"]
    assert_equal sha(File.join(@root, "epics/sample/replan-1/candidates/demo/api-token-issue/plan.md")), sha(plan_path("P2"))
    %w[P1 P3 P4].each { |id| assert_equal before[id], after[id], "#{id} must be untouched" }
    applied = epic

    assert_equal 2, applied.epic_rev
    assert_equal sha(plan_path("P2")), applied.digests["P2"]
    assert_equal other_digests, applied.digests.reject { |id, _| id == "P2" }
    assert_empty EpicCheck.run(applied).problems
    assert_match(/^applied: true$/, File.read(File.join(@root, "epics/sample/replan-1.md")))
    assert_match(/already_applied/, EpicReplan.apply(epic, 1, confirmed: true).lines.join)
  end

  def test_apply_takes_an_approved_epic_candidate
    text = File.read(epic_path).sub("constraints:\n", "constraints:\n  - Tokens carry an audience claim.\n")
    file = File.join(@work, "epic.md")
    File.write(file, text)
    propose(epic_file: file)

    assert_predicate EpicReplan.apply(epic, 1, confirmed: true), :ok?
    assert_includes epic.constraints, "Tokens carry an audience claim."
    assert_equal 2, epic.epic_rev
  end

  def test_a_failure_on_the_second_write_restores_every_original
    propose
    before = snapshot
    epic_before = File.read(epic_path)
    calls = 0
    writer = lambda do |path, bytes|
      calls += 1
      File.write(path, bytes)
      raise IOError, "disk full" if calls == 2
    end
    result = EpicReplan.apply(epic, 1, confirmed: true, writer:)

    refute_predicate result, :ok?
    assert_match(/write_failed/, result.lines.join)
    assert_equal before.transform_values(&:first), snapshot.transform_values(&:first)
    assert_equal epic_before, File.read(epic_path)
    assert_match(/^applied: false$/, File.read(File.join(@root, "epics/sample/replan-1.md")))
  end

  def test_a_failed_validation_leaves_every_original_in_place
    bad = candidate("P2", "A banned glyph \u2014 here.\n")
    propose(plans: { "P2" => bad })
    before = snapshot
    result = EpicReplan.apply(epic, 1, confirmed: true)

    refute_predicate result, :ok?
    assert_match(/plan_check: demo\/api-token-issue\/plan.md/, result.lines.join)
    assert_equal before, snapshot
    assert_equal 1, epic.epic_rev
  end

  def test_a_candidate_epic_that_breaks_the_epic_is_refused
    text = File.read(epic_path).sub("to: \"P2#Phase 1\"", "to: \"P9#Phase 1\"")
    file = File.join(@work, "epic.md")
    File.write(file, text)
    propose(epic_file: file)
    result = EpicReplan.apply(epic, 1, confirmed: true)

    assert_match(/epic_check: unknown_plan/, result.lines.join)
    assert_equal 1, epic.epic_rev
  end

  def test_an_edit_to_a_base_file_after_proposal_makes_apply_refuse
    propose
    File.write(plan_path("P2"), "#{File.read(plan_path('P2'))}\nA late human edit.\n")
    result = EpicReplan.apply(epic, 1, confirmed: true)

    assert_match(/stale_base: demo\/api-token-issue\/plan.md/, result.lines.join)
    assert_includes File.read(plan_path("P2")), "A late human edit."
  end

  def test_an_edit_to_a_candidate_after_proposal_makes_apply_refuse
    propose
    kept = File.join(@root, "epics/sample/replan-1/candidates/demo/api-token-issue/plan.md")
    File.write(kept, "#{File.read(kept)}\nSwapped in after review.\n")
    before = snapshot
    result = EpicReplan.apply(epic, 1, confirmed: true)

    assert_match(/stale_candidate: demo\/api-token-issue\/plan.md/, result.lines.join)
    assert_equal before, snapshot
  end

  def test_a_plan_only_proposal_binds_the_epic_hash
    propose
    File.write(epic_path, "#{File.read(epic_path)}\nA late edit to the epic.\n")
    result = EpicReplan.apply(epic, 1, confirmed: true)

    refute_predicate result, :ok?
    assert_match(/stale_base: epic.md/, result.lines.join)
  end

  def test_apply_stages_plans_the_candidate_epic_newly_references
    FileUtils.cp_r(File.join(@root, PLAN_DIRS.fetch("P4")), File.join(@root, "demo/extra-plan"))
    extra = "  - {id: P5, repo: sample-org/api, dir: demo/extra-plan}\n"
    candidate_epic = File.join(@work, "epic.md")
    File.write(candidate_epic, File.read(epic_path).sub(/^edges:/, "#{extra}edges:"))
    result = propose(epic_file: candidate_epic)

    assert_predicate result, :ok?, result.lines.inspect
    applied = EpicReplan.apply(epic, 1, confirmed: true)

    assert_predicate applied, :ok?, applied.lines.inspect
    assert_includes epic.plans.map { |plan| plan["id"] }, "P5"
    assert_equal sha(File.join(@root, "demo/extra-plan/plan.md")), epic.digests["P5"].to_s
    File.write(File.join(@root, "demo/extra-plan/plan.md"), "#{File.read(File.join(@root, 'demo/extra-plan/plan.md'))}\nMoved.\n")

    assert_includes EpicReplan.stale_plans(epic), "P5"
  end

  def test_editing_a_newly_referenced_plan_before_apply_refuses
    FileUtils.cp_r(File.join(@root, PLAN_DIRS.fetch("P4")), File.join(@root, "demo/extra-plan"))
    extra = "  - {id: P5, repo: sample-org/api, dir: demo/extra-plan}\n"
    candidate_epic = File.join(@work, "epic.md")
    File.write(candidate_epic, File.read(epic_path).sub(/^edges:/, "#{extra}edges:"))

    assert_predicate propose(epic_file: candidate_epic), :ok?
    extra_plan = File.join(@root, "demo/extra-plan/plan.md")
    File.write(extra_plan, "#{File.read(extra_plan)}\nEdited after propose.\n")
    before = snapshot
    result = EpicReplan.apply(epic, 1, confirmed: true)

    refute_predicate result, :ok?
    assert_match(/stale_base: demo\/extra-plan\/plan.md/, result.lines.join)
    assert_equal before, snapshot
  end

  def test_baseline_records_initial_digests_and_enables_stale_detection
    fresh = File.join(@root, "epics/fresh/epic.md")
    FileUtils.mkdir_p(File.dirname(fresh))
    File.write(fresh, File.read(epic_path).sub(/^digests:\n(  P\d: \w+\n)+/, ""))
    loaded = EpicStore.load(fresh, plans_root: @root)

    assert_empty loaded.digests
    result = EpicReplan.baseline(loaded)

    assert_predicate result, :ok?, result.lines.inspect
    after = EpicStore.load(fresh, plans_root: @root)

    assert_equal %w[P1 P2 P3 P4], after.digests.keys.sort
    assert_equal sha(plan_path("P2")), after.digests["P2"].to_s
    assert_empty EpicReplan.stale_plans(after)
    File.write(plan_path("P1"), "#{File.read(plan_path('P1'))}\nMoved.\n")

    assert_equal [ "P1" ], EpicReplan.stale_plans(after)
    again = EpicReplan.baseline(after)

    assert_match(/already has a digest/, again.lines.join)
  end

  def test_cli_round_trip
    out = StringIO.new
    err = StringIO.new
    base = [ "--plans-root", @root, "sample" ]
    code = EpicReplan::CLI.run([ "propose", "--reason", "audience claim", "--changed", "P2",
                                 "--candidate-plan", "P2=#{candidate('P2')}", *base ], out:, err:)

    assert_equal 0, code, out.string + err.string
    assert_equal 1, EpicReplan::CLI.run([ "apply", *base, "1" ], out: StringIO.new, err:)
    assert_equal 1, epic.epic_rev
    assert_equal 0, EpicReplan::CLI.run([ "apply", "--approved", *base, "1" ], out: StringIO.new, err:)
    assert_equal 2, epic.epic_rev
    assert_equal 2, EpicReplan::CLI.run([ "bogus" ], out:, err:)
  end

  def test_no_tsort_or_patch_binary
    source = File.read(File.join(SKILL_SCRIPTS, "epic_replan.rb"))

    refute_match(/tsort|'patch'/, source)
  end
end
