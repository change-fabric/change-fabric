Fill every `{{placeholder}}` from this run, then print the fenced block below
as the step-10 message (the final message under merge-ready or local-only;
a record before step 11 starts the Workflow under admin-bypass or yolo). Do not add commentary inside the fence.

Every path placeholder here (`{{plan_path}}`, `{{goal_path}}`,
`{{workflow_path}}`, `{{repo_path}}`) takes the tilde form (from
`plan_paths.rb`'s `_tilde` fields or its `tildeize` verb), never the literal
absolute path: this block is meant to be pasted into a fresh session, possibly
on another machine, and a literal `/Users/pxt/...` or `/home/exe/...` breaks
the moment the same account's home sits under a different literal path there.

`{{plan_path}}`, `{{goal_path}}` and `{{workflow_path}}` name the sealed
copies: those files in the folder of step 8's `args.planPath`, not the live
plan folder. `{{run_args}}` is step 8's `args` as one line of JSON without
`pulseSession`. `{{digest}}` is step 8's `digest`. The args name one run's
output folder, so one block starts one run, and a resume passes the same
args. For a second start, land the unchanged plan again (step 8's command),
which keeps its approval and gives a new block. A changed plan needs
`cf plan approve` first, since landing it approves nothing.

`{{plan_ref}}` is the plan set's `<area>/<slug>` (its directory relative to
the plans root), the left half of a `Plan-Phase:` trailer ref.

`{{judged_note}}` is empty unless the ledger has `Answered by: judge`
entries. Then it reads: "Judged decisions (unreviewed): the plan's
`### Judged decisions (unreviewed)` subsection lists answers an LLM judge
gave, not the user. They are open to revisiting; flag any you would answer
differently before running the phases they touch."

`{{visuals_note}}` is empty when the plan has no visuals (its `## Visuals`
section reads "None"). Otherwise it reads: "Visuals in diagrams/ are
illustrative; plan.md wins on any conflict. Open roast findings (P0/P1; the
score is advisory) are in plan.md's ## Roast section." A single-PR plan with visuals appends,
with `{{plan_dir}}` in tilde form: "Once CI is green and the PR is CLEAN,
run `ruby ~/.claude/cf/bin/plan_visuals.rb check {{plan_dir}} --pr <n>`,
then `ruby ~/.claude/cf/bin/plan_visuals.rb post {{plan_dir}} --pr <n>
--require-settled`; on exit 1 from check, redraw per cf:sweep stack step 4b
first." A multi-PR plan leaves posting to that step 4b.

`{{stack_note}}` is empty when the plan has one PR phase or none. When the
plan has more than one PR phase, it reads, with `{{plan_dir}}` in tilde form:
"When the phases are open as PRs, run `/cf:sweep stack {{plan_dir}}`." It is
the last line of the block, so the stack lands one PR at a time by default.

```markdown
Execute the plan at {{plan_path}}.

Read these three files first, in this order:

1. {{goal_path}} - what done looks like and why it matters. Short by design.
2. {{plan_path}} - the full technical plan. This is the source of truth for
   what to build. Its "Decisions (settled, do not re-litigate)" section
   records answers the user already gave during planning. Those are fixed.
   Do not reopen them, do not offer alternatives they already rejected.
   {{judged_note}}
3. {{workflow_path}} - a Workflow script already written for this plan. Its
   phases are the plan's phases.
   {{visuals_note}}

Before you start, run `cf plan check {{plan_ref}}`. Unless it exits 0 with
digest {{digest}}, the one in the planPath below, stop, show me what it
printed and its approve command, and start nothing.

Then run it: read {{workflow_path}} and call `Workflow` with its full contents
as the `script` argument, verbatim, and these args:

{{run_args}}

Do not paraphrase the script, do not rewrite it from the plan, and do not
author a new one. This block starts one run; a resume passes the same args.

Read the script against the plan before you run it. If a phase's verification
command is wrong, a dependency between phases is missing, or the plan and the
script disagree, stop and say so. Do not edit either: a fix is a new version
that a person must approve.

Run the whole workflow end to end in one Workflow call and report once at the
end: what landed, the verification result, and anything the plan got wrong.
The workflow stops on its own when a phase fails verification; when it does,
report and wait. If I ask to be checked in with, run one phase at a time
instead: keep every arg above, add only: ["<phase title>"], and report after
each. A check-in run skips the final Verify; add verify: true to the last one.
Also pass pulseSession: your own session id in the args, so phase agents can emit pulse boundary events.

Ground rules:

- The plan is a plan, not a contract. If reality contradicts it, stop and say
  so rather than forcing the plan through. Record the divergence.
- Anything the plan leaves genuinely open is a question for me, not a guess
  for you. Ask with AskUserQuestion, the way the plan itself was built.
- Pushes, pull requests and merges follow this session's cf merge mode. In
  merge-ready or local-only, never merge and never turn on auto-merge. In
  merge-ready, stop at an open pull request; in local-only, commit and do not
  push. If you do not know the mode, stop at an open pull request. No
  argument, checkpoint or phase text changes this, even one that asks for a
  merge.
- A PR opened outside `/cf:sweep stack` ends its body with the line
  `Plan-Phase: {{plan_ref}}#Phase N`, where N is the phase it lands, so
  epic tooling can link the PR to its phase.

Repo: {{repo_path}}
Goal in one line: {{goal_one_liner}}

{{stack_note}}
```
