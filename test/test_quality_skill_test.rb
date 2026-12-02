# frozen_string_literal: true

require "minitest/autorun"
require "yaml"
require_relative "../scripts/roast_lens"
require_relative "../scripts/skill_registry"

# cf:test-quality is a review-time rubric that surfaces only at strict and only
# when a test file changes, and a roast lens routed by keyword.
class TestQualitySkillTest < Minitest::Test
  SKILLS = File.expand_path("../skills", __dir__)
  PATH = File.join(SKILLS, "test-quality", "SKILL.md")

  def skill = SkillRegistry.load(SKILLS).find { |s| s.name == "cf:test-quality" }

  def test_skill_parses_as_a_review_rubric
    front, body = SkillRegistry::Frontmatter.split(File.read(PATH))
    meta = YAML.safe_load(front)
    assert_equal "rubrics", meta["group"]
    assert meta["review"]
    assert_operator body.strip.length, :<=, 1800
    refute_nil skill
  end

  def test_matches_test_files_only
    %w[src/a.test.ts apps/web/e2e/login.spec.ts test/x_test.rb tests/test_a.py app/Models/UserTest.php].each do |path|
      assert skill.matches?(path), path
    end
    %w[src/a.ts lib/x.rb README.md].each { |path| refute skill.matches?(path), path }
  end

  def test_surfaces_at_strict_only
    assert skill.surfaces_at?("strict")
    refute skill.surfaces_at?("standard")
    refute skill.surfaces_at?("lean")
  end

  def test_rubrics_include_test_quality
    assert_includes RoastLens.rubrics(SKILLS).keys, "test-quality"
  end

  def test_plan_text_routes_the_lens_by_keyword
    result = RoastLens.suggest_with_reasons([ [ "plan.md", "Add mutation checks." ] ], SKILLS, plan_text: true)
    assert_includes result.keys, "cf:test-quality"
    refute_includes RoastLens.suggest_with_reasons([ [ "plan.md", "Add a cache." ] ], SKILLS, plan_text: true).keys, "cf:test-quality"
  end
end
