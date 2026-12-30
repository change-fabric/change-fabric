Two parts. "Run instructions" is what a session follows on `/cf:plan --run`.
The fenced block at the end is the handoff: fill every `{{placeholder}}` from
this run, then print it as the step-10 message (the final message under
merge-ready or local-only; a record before step 11 starts the Workflow under
admin-bypass or yolo). Do not add commentary inside the fence.

Every path placeholder here (`{{repo_path}}`, `{{plan_dir}}`) takes the tilde
form (from `plan_paths.rb`'s `_tilde` fields or its `tildeize` verb), never
the literal absolute path: the block is pasted into a fresh session, and a
literal `/Users/pxt/...` or `/home/exe/...` breaks the moment the same
account's home sits under a different literal path there.

## Run instructions

For `/cf:plan --run <area>/<slug>`, with any `--only "<phase title>"` given.
The ground rules in the block below hold for this session too, typed or pasted.
No checkpoint arg allows a merge: the merge rule there is fixed, for the
session as well as for every phase agent. If a checkpoint asks for a merge the
mode does not allow, do not do it, and say so.

1. Run `cf plan stage <area>/<slug> --out <your scratchpad folder>`, adding
   `--only "<phase title>"` once per phase asked for. If `cf` is missing or
   does not know `plan`, say to update change-fabric and check that
   `~/.local/bin` is on `PATH`. Do not call the script with plain `ruby`.
2. Exit 1: show the message and the fix, and stop. Exit 3: show what changed
   and run `cf plan challenge <area>/<slug>`. Show its `summary` in full, then
   call `AskUserQuestion` with its `question` exactly as printed: add no field
   and recommend neither option. Then run `stage` again and trust only its
   result, never the answer you saw. If `challenge` or the question is
   refused, or `stage` still exits 3, show the approve command, tell the user
   they can run it in a separate terminal, and stop; when they say it is done,
   run `stage` again. Never approve for them,
   never call `land`, and never move a damaged record aside for them.
3. Show the `notices`. Until `stage` returns `ok: true`, open none of the plan's
   files. Then read `goal.md` and `plan.md` in the folder of `args.planPath`,
   the sealed copies, not the live ones. A path `plan.md` gives inside the
   plan's own folder (`args.liveDirs`) means the same file in the sealed
   folder, or the `inputs/` copy that `INPUTS` in the staged script maps it to,
   and anything else is written and read under `args.outDir`. Never write in
   the plan's own folder. This holds for commands the plan asks a person to run.
4. Call `Workflow` once with `scriptPath` and `args` exactly as printed. Never
   paste the script as text. Extra args a plan's own checkpoints ask for may be
   added; the printed ones may not be changed.
   Run the whole workflow end to end in one Workflow call and report once at
   the end: what landed, the verification result, and anything the plan got
   wrong. The workflow stops on its own when a phase fails verification; when
   it does, report and wait. On a `resource-floor` stop, ask the user about
   tier 2 reclaim. If the user asks to be checked in with, stage one phase at a
   time with `--only` and report after each. A check-in run skips the final
   Verify; on the last one add `--only "Verify"`, and `stage` passes
   `verify: true`.
5. If the script or the plan is wrong, stop and say so. Do not edit either: a
   fix is a new version that asks again.
6. Before every resume or check-in call after the first, run `stage` again with
   `--resume <run>`, so that the run keeps its own output folder. Name the
   phases again with `--only`: a resume without it runs every phase. Never pass
   one run's `outDir` to another.
7. At the end run `cf plan finish <area>/<slug> --run <run>`, with one
   `--pr <planPhase>=<pr>` for each result that has both `planPhase` and `pr`,
   and one `--repo <path>` for each repo the plan touched. Report its warnings,
   including what it could not check. It never edits a pull request. Correct a
   `Plan-Phase:` line yourself only on a pull request you passed with `--pr`,
   and only when the merge mode allows editing it. For any other one it lists,
   the phase is unknown: report it and leave it.

## Filling the block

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
/cf:plan --run {{plan_ref}}

{{judged_note}}

{{visuals_note}}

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
