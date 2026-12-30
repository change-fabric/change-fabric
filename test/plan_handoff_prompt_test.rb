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

  def run_instructions
    PROMPT[/^## Run instructions$.*?(?=^## )/m].to_s.gsub(/\s+/, " ")
  end

  def test_the_block_starts_with_the_run_command_and_carries_no_script_or_args
    assert_equal "/cf:plan --run {{plan_ref}}", fenced_block.lines.first.strip
    %w[{{run_args}} {{plan_path}} {{workflow_path}} {{digest}}].each { |gone| refute_includes PROMPT, gone }
    refute_includes fenced_block, "Workflow"
    assert_equal 1, PROMPT.scan("Ground rules:").size
    assert_equal 1, PROMPT.scan("never turn on auto-merge").size
  end

  def test_the_run_instructions_stage_before_the_workflow_and_never_fix_or_approve
    text = run_instructions
    refute_includes PROMPT, "fix the script first"
    assert_operator text.index("cf plan stage"), :<, text.index("Call `Workflow`")
    assert_includes text, "stop and say so. Do not edit either"
    assert_includes text, "Never approve for them, never call `land`"
    assert_includes text, "`--resume <run>`"
    assert_includes text, "cf plan finish"
  end

  def test_exit_3_offers_the_question_first_and_then_trusts_only_stage
    text = run_instructions
    assert_operator text.index("cf plan challenge"), :<, text.index("show the approve command")
    assert_includes text, "exactly as printed"
    assert_includes text, "Show its `summary` in full"
    assert_includes text, "add no field and recommend neither option"
    assert_includes text, "run `stage` again and trust only its result, never the answer you saw"
    assert_includes text, "If `challenge` or the question is refused, or `stage` still exits 3, show the approve command"
  end

  def test_no_checkpoint_arg_allows_a_merge
    assert_includes run_instructions, "No checkpoint arg allows a merge"
  end

  def test_a_resume_is_told_to_name_its_phases_again
    assert_includes PROMPT.gsub(/\s+/, " "), "Name the phases again with `--only`: a resume without it runs every phase."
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
    assert_includes step(11).gsub(/\s+/, " "), "cf plan stage <area>/<slug> --landed <digest> --out <scratchpad>"
    assert_includes step(11), "Step 11 never calls `land`"
    refute_includes step(11), "Fix a wrong verification command"
  end
  def test_the_skill_run_section_points_to_the_instructions_and_lists_on_a_bare_run
    section = SKILL[/^## --run$.*?(?=^## )/m].to_s.gsub(/\s+/, " ")
    assert_includes section, "cf plan list"
    assert_includes section, "Run instructions"
    assert_includes SKILL.gsub(/\s+/, " "), "a merge mode never stands in for a yes"
  end

  RESEARCH = File.read(File.join(REFERENCE, "research-prompt.md"))

  def test_the_refresh_prompt_names_the_only_file_it_may_write
    prompt = RESEARCH[/^## Refresh agent \(one agent, rewrites workflow\.js only\).*?```\n(.*?)```/m, 1]
    flat = prompt.to_s.gsub(/\s+/, " ")
    assert_includes flat, "Rewrite workflow.js only. It is the only file you may write. Do not edit any other file."
    assert_includes flat, "cf plan refresh-copy {{ref}}"
  end

  def test_both_workflow_prompts_set_plan_phase_from_the_heading
    [ "Writing agent", "Refresh agent" ].each do |agent|
      prompt = RESEARCH[/^## #{agent}.*?```\n(.*?)```/m, 1].to_s.gsub(/\s+/, " ")
      assert_includes prompt, "`planPhase`", agent
      assert_includes prompt, "`### Phase N:` heading in plan.md, not its position", agent
      assert_includes prompt, "Leave it out when plan.md has no such heading for the phase, or its number is 0", agent
    end
  end

  def test_the_run_instructions_check_each_reported_pull_request
    text = run_instructions
    assert_includes text, "`--pr <planPhase>=<pr>`"
    assert_includes text, "`--repo <path>`"
    assert_includes text, "only on a pull request you passed with `--pr`"
    assert_includes text, "when the merge mode allows editing it"
    assert_includes text, "For any other one it lists, the phase is unknown: report it and leave it."
  end

  def test_the_skill_refresh_section_finishes_and_never_approves
    section = SKILL[/^## --refresh$.*?(?=^## )/m].to_s.gsub(/\s+/, " ")
    assert_operator section.index("refresh-begin"), :<, section.index("refresh-finish")
    assert_includes section, "No research, interview or roast"
    assert_includes section, "Never approve, land or run the plan here."
    assert_includes SKILL, "`/cf:plan --refresh <area>/<slug>`."
  end
end
