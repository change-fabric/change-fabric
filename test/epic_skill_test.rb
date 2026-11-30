#!/usr/bin/env ruby
# frozen_string_literal: true

require "minitest/autorun"

# cf:epic is a thin skill over the epic scripts. These checks pin its
# frontmatter and that every verb and script it names exists.
class EpicSkillTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SKILL = File.read(File.join(ROOT, "skills/epic/SKILL.md"))

  def flat = SKILL.gsub(/\s+/, " ")

  def test_frontmatter
    assert_match(/\A---\nname: cf:epic\ngroup: workflow\ndescription: .+\n---\n/, SKILL)
    description = SKILL[/^description: (.+)$/, 1]
    assert_operator description.length, :<, 450
  end

  def test_names_every_verb
    %w[define check status drift replan].each { |verb| assert_includes SKILL, "/cf:epic #{verb} " }
    assert_includes SKILL, "--order"
  end

  def test_every_script_it_calls_exists
    scripts = SKILL.scan(/bin\/(\w+\.rb)/).flatten.uniq
    refute_empty scripts
    scripts.each { |name| assert File.file?(File.join(ROOT, "scripts", name)), name }
    assert_includes scripts, "epic_check.rb"
    assert_includes scripts, "epic_status.rb"
    assert_includes scripts, "epic_drift.rb"
    assert_includes scripts, "epic_replan.rb"
    assert_includes flat, "EpicStore.write_atomic(EpicStore.path_for"
  end

  def test_store_api_it_calls_exists
    store = File.read(File.join(ROOT, "scripts/epic_store.rb"))
    assert_match(/def self\.path_for/, store)
    assert_match(/def self\.write_atomic/, store)
  end

  # Every flag the skill names for a script must be one that script parses.
  def test_every_flag_it_names_exists_in_its_script
    SKILL.scan(%r{bin/(\w+\.rb)((?:(?!\n\n).)*)}m).each do |name, rest|
      source = File.read(File.join(ROOT, "scripts", name))
      rest.scan(/(?<![\w-])--[a-z][a-z-]*/).uniq.each do |flag|
        assert_includes source, "'#{flag}'", "#{name} does not parse #{flag}"
      end
    end
  end

  def test_replan_apply_is_gated_on_the_human
    assert_includes flat, "epic_replan.rb apply --approved"
    assert_includes flat, "`AskUserQuestion` whether to apply"
    assert_includes flat, "Never pass `--approved` on your own judgment"
    assert_includes flat, "epic_replan.rb propose"
  end

  def test_replan_apply_flag_is_the_scripts_confirmation
    source = File.read(File.join(ROOT, "scripts/epic_replan.rb"))
    assert_match(/when '--approved' then flags\[:confirmed\] = true/, source)
  end
end
