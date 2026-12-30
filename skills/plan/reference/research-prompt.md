Fill every `{{placeholder}}`, then pass the result as the `Agent` prompt. The
research section is for the agents at step 4; the writing section is for the
single agent at step 7. They are never the same agent: research happens before
the interview, writing happens after it.

`{{repo_path}}` is the absolute path, for the agent's own exploration on this
machine (`cd`, `grep`, file reads). `{{repo_path_tilde}}` (get it from
`plan_paths.rb tildeize --path <repo_path>`) is the home-relative form with `~`
in place of the literal home directory; only the writing agent needs it, and
only for text it renders into plan.md, goal.md, workflow.js, or the handoff
prompt, so a repo carried to another machine by `rsync` or similar does not
carry the source machine's literal home path along with it.

`{{seed}}` is the seed block, filled only when the invocation passed
`--seed <file>`: the line "Prior brainstorm: treat the chosen concept as the
direction and the rejected ones as already considered; do not re-propose them
without new evidence." followed by the seed file's full text. With no seed,
render `{{seed}}` as an empty string so no stray placeholder survives.

## Research agent (step 4, writes nothing, asks nothing)

```
Research in support of a plan that has not been written yet. Someone else will
write it, after the user has answered the questions you surface.

Question: {{sub_question}}
Larger goal: {{goal_description}}
Repo or area: {{repo_path}}

{{seed}}

Investigate thoroughly: read the real files, run read-only commands, check how
the thing actually works rather than how it is documented to work. Cite file
paths relative to the repo root for anything load-bearing, never the literal
absolute path (these findings get pasted into plan.md, which must not carry
a machine-specific home directory). Form your own point of view; "here are
some options" is not a finding.

Write no files.

You do not have AskUserQuestion. Do not try to call it and do not design
around having it. Your job is to surface the questions, not to ask them.

Return two things.

1. FINDINGS. What is true, what you recommend and why, and what you could not
   settle. Name the existing conventions you found, because a plan that
   invents a new one where the repo already has an answer is a defect.

2. CANDIDATE QUESTIONS. Every decision this plan needs that your research
   cannot settle: preference, priority, risk appetite, naming, scope
   boundary, or a tradeoff with no objectively right side. For each:

   - Decision: a 1 to 12 character name for it.
   - Why it is open: the fact from your research that makes it a real fork,
     not a rhetorical one.
   - Options: two to four, each with the concrete consequence for the plan.
   - Your recommendation: which one, and the reason in one clause.
   - What changes if the user picks otherwise.

   A decision you settled from evidence is a FINDING, not a candidate
   question. A decision you settled by assumption is a candidate question,
   and you must say which assumption you made.

   Returning zero candidate questions means you claim every open decision was
   settled by evidence. That is rare. Check your findings for silent
   assumptions before you claim it.
```

## Writing agent (step 7, lands all three files)

```
Write a plan that is already decided. The research is done and the user has
answered the open questions; your job is to render that into files, not to
re-open it.

Goal: {{goal_description}}
Repo or area: {{repo_path}} (tilde form for anything you write into a file: {{repo_path_tilde}})
Plan directory (already created): {{plan_dir}} (tilde form: {{plan_dir_tilde}})

{{seed}}

DECISIONS LEDGER (the user's own answers, authoritative):
{{decisions_ledger}}

RESEARCH FINDINGS:
{{research_findings}}

Where the ledger and a finding disagree, the ledger wins. Do not soften a
decision the user made into an option, and do not add an alternative they
already rejected.

Use the absolute forms above only for your own tool calls on this machine
(reading the repo, creating the three files at the paths named below). Any
path you write as text inside plan.md, goal.md, or workflow.js must use the
tilde form instead: a literal absolute home path breaks the moment the plan is
carried to a machine where the same account's home sits under a different
literal path. `plan_check.rb` fails the check below if one leaks through.

Write exactly three files.

1. {{plan_dir}}/plan.md - the full technical plan. No length cap. It must be
   detailed enough that a separate agent, with none of your context, can turn
   it directly into real work. That means:
   - a `## Decisions (settled, do not re-litigate)` section reproducing the
     ledger, each decision naming the answer it came from. This section comes
     early, before the phases, and is the reason the executing session does
     not reopen a settled call. When any ledger entry carries
     `Answered by: judge`, add a `### Judged decisions (unreviewed)`
     subsection under it, one line per judged item, so the user can reopen
     any of them;
   - exact file paths for everything created or edited, relative to the repo
     root (never a literal absolute home path);
   - exact commands, config, and code where the code is what makes the plan
     unambiguous;
   - how the change is verified (the actual test, build, or check command);
   - a phased rollout, each phase small enough to be one commit or one PR,
     ordered so each phase leaves the tree working;
   - the failure modes and what to do about each.
   Anything still genuinely open after the interview is recorded as an open
   question with your default, not silently resolved.
   End plan.md with a `## Visuals` section listing the visuals this plan
   needs per the scale rule, one line each: file name, type, one-line
   purpose ending in exactly one phase tag, `(phases: all)` or
   `(phases: N[,N])`, where N is a 1-based position in workflow.js
   `meta.phases`. Architecture diagrams and timelines are always
   `(phases: all)`. The tag routes the visual to the PR that executes those
   phases. Do not draw them. With zero visuals, the section reads "None
   (single-PR, single-subsystem plan)." The scale rule: 0 visuals for a
   single-PR plan touching one subsystem; 1 (a flow or architecture diagram)
   for a multi-phase plan; up to 3 diagrams when the plan crosses subsystems
   or services, plus a timeline or a schedule chart at 4 or more phases; a
   data chart only when plan.md carries a real numeric table. You will be
   asked later, by message, to fill this section from the diagram agent's
   return and to append a `## Roast` section; you stay the only writer of
   all three files.

2. {{plan_dir}}/goal.md - the short vision statement. What done looks like and
   why it matters. Deliberately no implementation detail: it exists to orient
   a reader in under two minutes.

   HARD CAP: 4000 characters. Before writing it, count the characters of your
   draft. If it is over, trim by cutting implementation detail (that content
   belongs in plan.md), not by compressing prose into abbreviations or
   dropping the "why". Re-count after trimming.

3. {{plan_dir}}/workflow.js - a runnable Workflow script that executes the
   plan. Read {{skill_dir}}/reference/workflow-template.js first: it carries
   the Workflow tool's authoring contract and the failure modes that only
   surface at run time. Instantiate it against this plan:
   - `REPO_PATH` uses the tilde form ({{repo_path_tilde}}), never the literal
     absolute path;
   - `PLAN_PATH`, `OUT_DIR`, `LIVE_DIRS`, `MERGE_LINE` and `pathRule()` stay
     exactly as the template has them, and workflow.js never names the plan's
     own folder or its `<area>/<slug>`: the folder arrives in `args`;
   - scripts and data the run reads go in `inputs/` under the plan directory.
     plan.md refers to files beside it by relative name, and its phases are
     `### Phase N: Title` headings under `## Phases`;
   - `meta.phases` are the plan's own phases, with the plan's own titles, in
     the plan's own order. Not "Phase 1, Phase 2".
   - every `phase("X")` call matches a `meta.phases` title exactly;
   - each `PHASES` entry sets `planPhase` to the number in that phase's
     `### Phase N:` heading in plan.md, not its position in `meta.phases`.
     Leave it out when plan.md has no such heading for the phase, or its
     number is 0;
   - every phase agent gets the plan's real instruction and the plan's real
     verification command, not a paraphrase;
   - `parallel()` only where the plan's units are genuinely independent;
   - keep the template's resource gate: `await gate(` right after
     `phase("Resource floors")`, as the first statement after
     `phase(spec.title)` in the PHASES loop, and as the statement before every
     `parallel(`; declare `FANOUT` literally with one `[{op, count}]` batch per
     `parallel()` block. "Resource floors" is the first `meta.phases` entry, so
     a `(phases: N)` visual tag counts it;
   - nothing nondeterministic in the script body and no tool calls there: no
     wall-clock read, no randomness. plan_check.rb greps for the literal call
     syntax, in comments too.
   A template shipped back with its placeholders intact is a failure.

Before you report done, run:

    ruby ~/.claude/cf/bin/plan_check.rb {{plan_dir}}

It must exit zero. If it does not, fix what it names and run it again.

Authored-output rules for all three files: no em-dash, no unicode bullet
character (a plain "-" list is fine), no ellipsis character, no smart or curly
quotes. Plain ASCII hyphens and straight quotes only. Write plainly, no
marketing language.

Report back: all three absolute paths, goal.md's character count, the phase
titles in workflow.js, and a short summary of the plan's shape.
```

## Refresh agent (one agent, rewrites workflow.js only)

For `--refresh`. `{{ref}}` is `<area>/<slug>`; `{{problems}}` and
`{{candidates}}` are the two lists `refresh-begin` printed.

```
An older plan's workflow.js cannot run from a sealed copy. Rewrite that one
file. This is not a new plan: no research, no questions, no review round.

Plan: {{ref}}
Plan directory: {{plan_dir}}
Template to follow: {{skill_dir}}/reference/workflow-template.js
What fails today:
{{problems}}
Files outside the plan's file list that the old texts name:
{{candidates}}

Read the template, the old workflow.js and plan.md. Rewrite workflow.js only.
It is the only file you may write. Do not edit any other file.

- Keep phase titles, order, instructions, verification commands and checkpoint
  args word for word. Change only how paths are found, plus the resource gate,
  the PHASES loop and the merge rule the check requires.
- `PLAN_PATH`, `OUT_DIR`, `LIVE_DIRS`, `MERGE_LINE` and `pathRule()` are
  exactly as the template has them.
- Take `phaseNumber()`, `phaseLine()`, `preamble(spec)`, the `pr` field and the `results` entry
  from the template. Set each `PHASES` entry's `planPhase` to the number in that
  phase's `### Phase N:` heading in plan.md, not its position in `meta.phases`.
  Leave it out when plan.md has no such heading for the phase, or its number
  is 0.
- Split reads from writes. For a file the run reads that is outside the list,
  run `cf plan refresh-copy {{ref}} <relative path>` and put the entry it
  prints in `INPUTS`, as strict JSON. A file the run writes goes under
  `OUT_DIR`. refresh-copy is the only way a file reaches inputs/.
- Do not name the plan's own folder or {{ref}}: the folder arrives in `args`.
- Do not repair, improve or reorder the plan. If something cannot be kept,
  stop and say what.

Plain ASCII only, and no literal home path (use `~`). Report what you changed,
the files you copied and anything you could not keep.
```
