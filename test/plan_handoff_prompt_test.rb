# frozen_string_literal: true

require_relative "test_helpers"

class PlanHandoffPromptTest < Minitest::Test
  REFERENCE = File.expand_path("../skills/plan/reference", __dir__)
  PROMPT = File.read(File.join(REFERENCE, "handoff-prompt.md"))
  TEMPLATE = File.read(File.join(REFERENCE, "workflow-template.js"))

  def test_prompt_runs_end_to_end_by_default
    refute_includes PROMPT, "Do not run the whole workflow end to end unsupervised"
    assert_includes PROMPT, "Run the whole workflow end to end in one Workflow call"
  end

  def test_prompt_keeps_failure_stop_and_only_opt_in
    assert_includes PROMPT, "stops on its own when a phase fails verification"
    assert_includes PROMPT, "only"
  end

  def test_template_accepts_only_arg
    assert_match(/const only = Array\.isArray\(input\.only\)/, TEMPLATE)
    assert_includes TEMPLATE, "!only.includes(spec.title)"
  end

  # Final verification runs only on a full run that landed every phase, or
  # when explicitly requested. Each partial-run variant must skip it.
  def test_template_gates_verify_on_partial_runs
    assert_includes TEMPLATE, "const fullRun = only.length === 0 && landed.length === PHASES.length"
    assert_includes TEMPLATE, "if (fullRun || input.verify === true) {"
    verify_at = TEMPLATE.index('phase("Verify")')
    gate_at = TEMPLATE.index("if (fullRun || input.verify === true) {")
    assert gate_at < verify_at, "Verify phase must sit inside the partial-run gate"
    assert_includes PROMPT, "verify: true"
  end

  VISUALS_NOTE = "Visuals in diagrams/ are illustrative; plan.md wins on any conflict. " \
                 "Open roast findings (P0/P1; the score is advisory) are in plan.md's ## Roast section."

  def fenced_block
    PROMPT[/```markdown\n(.*?)```/m, 1]
  end

  def test_visuals_note_renders_empty
    rendered = fenced_block.gsub("{{visuals_note}}", "")
    refute_includes rendered, "{{visuals_note}}"
    refute_includes rendered, "Visuals in diagrams/"
  end

  def test_visuals_note_renders_filled
    assert_includes fenced_block, "{{visuals_note}}"
    assert_includes PROMPT.gsub(/\s+/, " "), VISUALS_NOTE
    assert_includes fenced_block.gsub("{{visuals_note}}", VISUALS_NOTE), VISUALS_NOTE
  end
  SKILL = File.read(File.expand_path("../skills/plan/SKILL.md", __dir__))

  def step(number)
    SKILL[/^#{number}\. \*\*.*?(?=^\d+[ab]?\. \*\*|^## )/m]
  end

  def test_the_block_passes_the_run_args_and_never_fixes_the_script
    refute_includes PROMPT, "fix the script first"
    assert_includes fenced_block, "{{run_args}}"
    assert_includes fenced_block.gsub(/\s+/, " "), "stop and say so. Do not edit either"
  end

  # The template stops without planPath, so a check-in run must keep the args.
  def test_a_check_in_run_adds_to_the_run_args_instead_of_replacing_them
    refute_match(/args \{\s*only:/, fenced_block)
    assert_includes fenced_block.gsub(/\s+/, " "), 'keep every arg above, add only: ["<phase title>"]'
  end

  def test_the_block_checks_the_plan_before_it_starts
    check_at = fenced_block.index("cf plan check {{plan_ref}}")
    assert check_at, "the block must run cf plan check"
    assert_operator check_at, :<, fenced_block.index("call `Workflow`")
    assert_includes fenced_block, "{{digest}}"
  end

  def test_the_block_carries_the_merge_rule_of_the_template
    rule = TEMPLATE[/^const MERGE_LINE =.*?(?=\n\n)/m].scan(/"((?:[^"\\]|\\.)*)"/).join.sub("\\n\\n", "")
    assert_includes fenced_block.gsub(/\s+/, " "), rule.strip
  end

  def test_the_skill_begins_after_mkdir_and_lands_once_after_the_check
    assert_operator step(3).index("plan_paths.rb mkdir"), :<, step(3).index("cf plan begin")
    assert_operator step(8).index("plan_check.rb <plan_dir>"), :<, step(8).index("cf plan land")
    assert_equal 1, SKILL.scan("cf plan land").size
    assert_equal 1, SKILL.scan("cf plan begin").size
    assert_includes step(3), "--host <host> --session <id>"
    assert_includes step(8).gsub(/\s+/, " "), "(with the same flags as step 3's `begin`)"
    assert_includes step(11), "cf plan check"
    refute_includes step(11), "Fix a wrong verification command"
  end
  RESEARCH = File.read(File.join(REFERENCE, "research-prompt.md"))

  def test_the_refresh_prompt_names_the_only_file_it_may_write
    prompt = RESEARCH[/^## Refresh agent \(one agent, rewrites workflow\.js only\).*?```\n(.*?)```/m, 1]
    flat = prompt.to_s.gsub(/\s+/, " ")
    assert_includes flat, "Rewrite workflow.js only. It is the only file you may write. Do not edit any other file."
    assert_includes flat, "cf plan refresh-copy {{ref}}"
  end

  def test_the_skill_refresh_section_finishes_and_never_approves
    section = SKILL[/^## --refresh$.*?(?=^## )/m].to_s.gsub(/\s+/, " ")
    assert_operator section.index("refresh-begin"), :<, section.index("refresh-finish")
    assert_includes section, "No research, interview or roast"
    assert_includes section, "Never approve, land or run the plan here."
    assert_includes SKILL, "`/cf:plan --refresh <area>/<slug>`."
  end
end
