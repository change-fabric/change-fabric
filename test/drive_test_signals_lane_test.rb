#!/usr/bin/env ruby
# frozen_string_literal: true

require "minitest/autorun"

# Pins the advisory cf:drive test-signals lane: quick mode runs the signals
# and reasons commands over base..HEAD and asks for a `## Test changes`
# block, thorough mode lists the lane, and neither lets it gate a push or an
# approval.
class DriveTestSignalsLaneTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SKILL = File.read(File.join(ROOT, "skills/drive/SKILL.md"))
  SIGNALS = "test_signals.rb signals --base <base> --head HEAD --json"
  REASONS = "test_signals.rb reasons --base <base> --head HEAD --body <body file>"

  def quick_section = SKILL[/## Quick mode.*?(?=^## Thorough mode)/m]
  def thorough_section = SKILL[/## Thorough mode.*/m]
  def step = quick_section[/^1c\..*?(?=^2\.)/m]

  def squash(text) = text.gsub(/\s+/, " ")

  def test_quick_mode_runs_signals_and_reasons_and_reads_the_rubric
    refute_nil step
    assert_includes squash(step), SIGNALS
    assert_includes squash(step), REASONS
    assert_includes step, "skills/test-quality/SKILL.md"
  end

  def test_quick_lane_asks_for_the_test_changes_block_and_one_reviewer_comment
    text = squash(step)
    assert_includes text, "`## Test changes` block"
    assert_includes text, "<path> :: <test title> :: <spec or requirement that justifies it>"
    assert_includes text, "one PR comment addressed to the reviewer"
    assert_includes text, "assertion_removed"
    assert_includes text, "expected_changed"
  end

  def test_quick_lane_is_advisory_only
    assert_includes squash(step), "never gates the push or the approval"
  end

  def test_thorough_mode_lists_the_lane
    text = squash(thorough_section)
    assert_includes text, "test_signals.rb signals --base <base> --head HEAD --json"
    assert_includes text, "never a merge gate"
  end

  def test_the_script_accepts_the_documented_commands
    usage = File.read(File.join(ROOT, "scripts/test_signals.rb"))
    assert_includes usage, "test_signals.rb reasons --base REF --body FILE"
  end

  def test_the_skill_stays_under_the_line_cap
    assert_operator SKILL.lines.size, :<, 500
  end
end
