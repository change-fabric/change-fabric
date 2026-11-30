# frozen_string_literal: true

require "minitest/autorun"

# cf:explain's SKILL.md must stay true to the scripts it drives: registered
# frontmatter, every script it names present, every flag it documents real.
class ExplainSkillTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SKILL = File.read(File.join(ROOT, "skills/explain/SKILL.md"))
  AUDIENCES = %w[technical stakeholder].freeze

  def script(name) = File.read(File.join(ROOT, "scripts", name))

  def test_frontmatter_names_the_skill_and_its_group
    assert_match(/\A---\nname: cf:explain\ngroup: workflow\ndescription: .+\n---\n/, SKILL)
  end

  def test_named_scripts_exist
    names = SKILL.scan(%r{~/\.claude/cf/bin/(\w+\.rb)}).flatten.uniq
    refute_empty names
    names.each { |name| assert File.file?(File.join(ROOT, "scripts", name)), "#{name} is not in scripts/" }
  end

  def test_documented_source_flags_exist_in_the_sources_script
    %w[--plan --pr --range --repo --out].each { |flag| assert_includes script("explainer_sources.rb"), "'#{flag}" }
    assert_includes SKILL, "--pr N"
    assert_includes SKILL, "--range A..B"
  end

  def test_documented_render_flags_exist_in_the_render_script
    %w[--html-only --pdf --repo --out].each { |flag| assert_includes script("explainer_render.rb"), "'#{flag}" }
    assert_includes SKILL, "`--pdf` states that default explicitly"
  end

  def test_audiences_match_the_checker
    assert_includes script("explainer_check.rb"), "AUDIENCES = %w[#{AUDIENCES.join(' ')}]"
    doc = File.read(File.join(ROOT, "skills/explain/reference/audiences.md"))
    AUDIENCES.each { |name| assert_includes doc, "## #{name}" }
  end

  def test_both_references_exist
    %w[authoring audiences].each { |name| assert File.file?(File.join(ROOT, "skills/explain/reference/#{name}.md")) }
  end

  def test_quiz_is_plan_only_and_labelled_a_model_proxy
    assert_includes SKILL, "quiz needs a plan source"
    assert_includes SKILL, "model proxy"
  end
end
