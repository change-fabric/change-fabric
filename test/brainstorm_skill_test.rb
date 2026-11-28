# frozen_string_literal: true

require "minitest/autorun"

# Drift check: cf:brainstorm chains into cf:plan after landing brainstorm.md,
# and the handoff line survives only as a fallback behind --no-plan.
class BrainstormSkillTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  TEXT = File.read(File.join(ROOT, "skills/brainstorm/SKILL.md")).tr("\n", " ").squeeze(" ")

  def test_chains_into_cf_plan_with_the_seed_and_same_plan_dir
    assert_includes TEXT, "**Chain into cf:plan.**"
    assert_includes TEXT, "/cf:plan <seeded goal> --area <area> --seed <tilde path to brainstorm.md>"
    assert_includes TEXT, "the plan lands in the same `plan_dir`"
    assert_includes TEXT, "follows the session merge mode"
    assert_includes TEXT, "no second execution path"
    assert_match(/description: .*chains straight into cf:plan/, TEXT)
  end

  def test_no_plan_and_the_other_fallbacks_print_the_handoff_line
    assert_includes TEXT, "`--no-plan`"
    assert_includes TEXT, "the user rejected every shortlisted concept"
    assert_includes TEXT, "cf:plan cannot be invoked or refuses to start (including under away mode)"
  end

  def test_rules_drop_never_invokes_but_keep_never_writes_the_plan
    refute_includes TEXT, "never invokes cf:plan"
    assert_includes TEXT, "never writes plan.md, goal.md, or workflow.js itself"
  end
end
