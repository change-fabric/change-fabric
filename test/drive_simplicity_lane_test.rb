#!/usr/bin/env ruby
# frozen_string_literal: true

require "minitest/autorun"

# Pins the advisory cf:drive simplicity lane: quick mode runs the signals
# script over base..HEAD, thorough mode lists it as a QA lane, and neither
# lets it gate a push or an approval.
class DriveSimplicityLaneTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SKILL = File.read(File.join(ROOT, "skills/drive/SKILL.md"))
  COMMAND = "simplicity_signals.rb signals --base <base> --head HEAD"

  def quick_section = SKILL[/## Quick mode.*?(?=^## Thorough mode)/m]
  def thorough_section = SKILL[/## Thorough mode.*/m]

  def test_quick_mode_runs_the_signals_command_and_reports_alternative_and_saving
    step = quick_section[/^1b\..*?(?=^2\.)/m]
    refute_nil step
    assert_includes step.gsub(/\s+/, " "), COMMAND
    assert_includes step, "simpler alternative"
    assert_includes step, "saving"
  end

  def test_quick_lane_is_advisory_only
    step = quick_section[/^1b\..*?(?=^2\.)/m]
    assert_includes step.gsub(/\s+/, " "), "never gates the push or the approval"
  end

  def test_thorough_mode_lists_the_lane
    text = thorough_section.gsub(/\s+/, " ")
    assert_includes text, COMMAND
    assert_includes text, "never a merge gate"
  end

  def test_signals_script_accepts_the_documented_flags
    usage = File.read(File.join(ROOT, "scripts/simplicity_signals.rb"))
    assert_match(/'signals' => %w\[--base --head --repo\]/, usage)
  end
end
