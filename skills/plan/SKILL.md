---
name: cf:plan
group: workflow
description: "Turns a described goal into a landed planning set: plan.md, a goal.md capped at 4000 characters, and a runnable workflow.js. Background agents research, this session grills the user with AskUserQuestion until the judgment calls settle, then the plan is written. Under merge-ready or local-only it stops at a handoff prompt; under admin-bypass or yolo it continues into the Workflow. Also runs and lists saved plans (--run)."
---

# CF Plan

Trigger: `/cf:plan <goal description>` (optionally `--area <name>`,
`--seed <file>`, `--judge`),
`/cf:plan --run [<area>/<slug>] [--only "<phase title>"]`,
`/cf:plan --export <area>/<slug>`, `/cf:plan --import <file>`, or
`/cf:plan --refresh <area>/<slug>`.

`--seed <file>` names a prior brainstorm, typically the `brainstorm.md` that
cf:brainstorm landed. cf:brainstorm invokes this skill itself with the flag after it lands, and its fallback handoff line carries the same flag. Its
text feeds the research and writing prompts through their `{{seed}}` section.

Question: is there a plan on disk detailed enough that a separate agent, with
none of this session's context, could turn it straight into real work, and are
the judgment calls in it the user's rather than yours?

`--judge` replaces the human interview at steps 5 and 6 with an LLM-as-judge
interview. Per open question, 2 to 3 background proposer agents with distinct
briefs each propose an answer with rationale, and one judge agent (critic role)
picks or merges them. Each ledger entry then carries `Answered by: judge`,
and plan.md lists those entries under `### Judged decisions (unreviewed)`
so they stay open to revisiting. This is distinct from away mode, which only
takes recommended defaults. Use `--judge` only when the caller's merge mode is
admin-bypass (for example cf:sweep stack mode after a resolve-threads
recurrence); under merge-ready the human interview always runs, and the flag
is ignored with a one-line note. The protocol is in `reference/interview.md`.

## What it produces

Three files, always all three, in one directory:

- `<root>/<area>/<slug>/plan.md` - the full technical plan. No length cap.
  Execution-ready: named files, named commands, ordered phases, and a
  "Decisions (settled)" section recording what the user actually answered.
- `<root>/<area>/<slug>/goal.md` - the short vision statement. What done looks
  like and why it matters, with implementation detail deliberately left out.
  **Hard cap 4000 characters**, enforced mechanically.
- `<root>/<area>/<slug>/workflow.js` - a runnable Workflow script whose phases
  are the plan's own phases, so the executing session runs it rather than
  hand-authoring one from the plan.

`<root>` is `$CF_PLANS_ROOT`, defaulting to `~/.claude/cf/plans`, the shim's
own store beside `ctx`, `sessions`, and `bin`. Set `CF_PLANS_ROOT` to keep
plans in your own notes tree instead.

Then one more thing, to the user only: a fenced handoff prompt. Under
merge-ready or local-only it is what the user pastes into a fresh session to
execute the plan; under admin-bypass or yolo it is a record only, because this
session starts the Workflow itself (step 11).

## Resource floors

Every `workflow.js` keeps the template's resource gate. `gate()` runs
`~/.claude/cf/bin/resource_gate.rb check --json --reclaim-safe` (run from the target repo) and returns its JSON.
It must be the statement right after Phase 0's `phase("Resource floors")`, the
first statement after `phase(spec.title)` in the PHASES loop, and the
statement before every `parallel(` (an `if (!g || !g.ok)` guard may sit
between). `FANOUT` declares the heavy ops literally, one batch per
`parallel()` block as `[{op, count}]`. A gate that is late, commented out or
after a `return` does not count. `plan_check.rb` fails the plan through
`scripts/resource_gate_lint.rb`. On `ok: false` the workflow returns
`{stopped: "resource-floor", gate}`; the executing session asks the user about
tier 2 reclaim (worktrees, DB dumps) and resumes with `only`.

## Reference files

- `reference/interview.md`: how to run the interview at steps 5 and 6. The
  core of this skill. Read it before asking anything.
- `reference/research-prompt.md`: the prompts given to the background agents.
  Read it and fill its placeholders; do not paraphrase it.
- `reference/workflow-template.js`: the annotated skeleton the writing agent
  instantiates as the plan's `workflow.js`, carrying the Workflow tool's
  authoring contract.
- `reference/handoff-prompt.md`: the run instructions for `--run`, and the
  handoff template emitted at step 10.
- `reference/visualize-prompt.md`: the brief for the step 7a diagram agent.

## Boundaries

- Planning (steps 1 to 10) writes only under `<root>`. It never edits a repo,
  never commits, never pushes.
- The interview always comes first, in every merge mode, and away mode still
  refuses to start it. Nothing executes before the plan has landed.
- The session's cf merge mode decides what happens after the plan lands.
  Under merge-ready or local-only this skill never calls `Workflow`: executing
  is a separate session's job, started by the user pasting the step-10 prompt.
  Under admin-bypass or yolo it calls `Workflow` once, at step 11, with the
  staged copy of the sealed `workflow.js`. That call is authorized by the
  merge mode plus the
  plan having just landed (`plan_check.rb` passed and the ctx pointer
  recorded); it needs no further confirmation. From there the executing work
  follows the merge mode's own rules for pushes, PRs and merges.
- `--run` does not reopen settled decisions, and a merge mode never stands in
  for a yes.
- **The interview happens here, in this session, not in a subagent.**
  `AskUserQuestion` is unavailable inside a subagent. Research agents surface
  candidate questions as structured output; you ask them.
- `cf:ctx` and this skill do not overlap: `.ctx` holds small durable notes in
  the shim store keyed by cwd; `cf:plan` writes large documents in the plans
  tree. Step 9 links the two with a one-line pointer doc.

## Workflow

1. **Resolve the destination.** Derive a 2 to 5 word kebab slug from the goal,
   except when `--seed` names a file called `brainstorm.md`: then the slug is
   the name of the seed's parent directory, and the area (unless `--area` was
   given) is the name of that directory's parent, so the plan extends the
   brainstorm's own directory. Then run:

   ```bash
   ruby ~/.claude/cf/bin/plan_paths.rb resolve --slug <slug> [--area <area>]
   ```

   It prints JSON: `root`, `area`, `area_dir`, `area_exists`, `slug`,
   `plan_dir`, `plan_dir_exists`, `plan_md`, `goal_md`, `workflow_js`,
   `suggested_slug`, `siblings`, plus a `_tilde` twin of every path field
   (`root_tilde`, `area_dir_tilde`, `plan_dir_tilde`, `plan_md_tilde`,
   `goal_md_tilde`, `workflow_js_tilde`). Use `--area` only when the
   invocation named one.

   If `--seed <file>` was given, expand a leading `~` against your own home
   and read the file now. If it is missing or unreadable, stop with a clear
   error naming the expanded path; never plan without a seed that was asked
   for. Keep its full text for steps 4 and 7.

   Use the absolute fields for real filesystem operations (mkdir, Read,
   Write) on this machine. Use the `_tilde` fields for any text you write
   into `plan.md`, `goal.md`, `workflow.js`, or the step-10 handoff prompt:
   the plan directory lives under a user's home, and a literal absolute path
   like `/Users/pxt/...` or `/home/exe/...` breaks the moment the plan is
   carried (by `rsync` or similar) to a machine where the same account has a
   different literal home path (`/Users/PST/...`). For any other absolute
   path outside this JSON, notably the repo root passed to research and
   writing agents, get its tilde form the same way:

   ```bash
   ruby ~/.claude/cf/bin/plan_paths.rb tildeize --path <absolute-path>
   ```

2. **Settle the destination.** Ask only when `area_exists` is false or
   `plan_dir_exists` is true. A new area means creating a new top-level
   directory: offer the inferred name and the nearest existing sibling. An
   existing plan directory: offer "extend the existing plan in place" and "use
   `<suggested_slug>`". Never overwrite silently, never delete. When the user
   extends, say that the changed plan will ask for one yes at its next `--run`.
   A folder holding only brainstorm files is not an existing plan. Fold this
   into the first interview batch at step 5 when nothing blocks research; ask
   it up front only when it changes what to research.

   Exception: when a seed was given and its expanded path sits inside the
   resolved `plan_dir` (compare expanded absolute paths), skip the collision
   question and extend in place, saying so in one line. The seed landing there
   is cf:brainstorm's own hand-off, not a collision.

3. **Restate and create.** State the goal in two or three sentences, the
   chosen area, slug, and all three absolute paths. Then:

   ```bash
   ruby ~/.claude/cf/bin/plan_paths.rb mkdir --area <area> --slug <slug>
   ```

   Right after `mkdir`, and before anything is written, run
   `cf plan begin <area>/<slug>` once (on a host other than Claude Code, add
   `--host <host> --session <id>`). Do not call it again later. If it refuses
   or `cf` is not available, go on planning. When it refuses for a plan the
   user did not choose to extend, tell them the plan will ask once and why.

4. **Research.** Spawn background research agents with the `Agent` tool,
   `subagent_type: general-purpose`, model {{model:worker}}, `run_in_background: true`, description starting `[role:worker]`,
   built from `reference/research-prompt.md`'s research section, with
   `{{seed}}` filled from step 1 or rendered empty. One agent by
   default. Fan out to at most four, in a single message so they run
   concurrently, only when the goal splits into genuinely independent
   questions (different subsystems, different repos, different vendors).

   Every research agent writes no files. Each returns two things: what it
   found and recommends, and a list of **candidate questions** in the
   structured shape `reference/research-prompt.md` specifies. A research agent
   that returns findings but no candidate questions has almost certainly
   assumed something; send it back once.

   **Walkthrough classifier (between steps 4 and 5).** Spawn one background
   agent (model {{model:classifier}}, description starting `[role:classifier]`)
   that reads the research findings and the goal and answers yes or no per
   phase: "does this phase produce a walkthrough video?", with a one-line
   reason each. It writes no files. On a yes, the interview in step 5 also
   runs the walkthrough round (`reference/interview.md`, Walkthrough round) and
   the story lands as `story.json` beside `plan.md` (one walkthrough) or
   `story/<slug>.json` (several); the writing agent adds a
   `walkthrough: <slug>` line to that phase's section of plan.md. In away mode
   the classifier still runs; on a yes the story is drafted from the docs with
   every filled field listed in `story.assumptions`, and nothing is asked.
   `cf:walkthrough --plan <dir> [--story <slug>]` later seeds from that file.

5. **Interview, round one.** Read `reference/interview.md` and follow it. In
   short: merge the agents' candidate questions with your own, drop the ones
   you can settle from evidence, then call `AskUserQuestion` directly with up
   to four real decisions per call. Every question carries your own
   recommendation, labelled as such. Record each answer verbatim in a
   decisions ledger. Under `--judge` (admin-bypass only), run the judge
   protocol from `reference/interview.md` instead of `AskUserQuestion`.

   Grill, do not survey. A question exists because the answer changes the
   plan. If both options produce the same plan, decide it yourself and say so.

6. **Iterate.** Answers open new questions; that is the point. Feed the ledger
   back to the research agent with `SendMessage` for a focused second pass
   scoped to what the answers changed, then interview again. Up to three
   rounds. Stop when a round surfaces no question whose answer would change
   the plan. Say which round settled it.

7. **Write.** Spawn one writing agent (model {{model:author}}, description starting `[role:author]`) from
   `reference/research-prompt.md`'s writing section, with the full ledger and
   every research finding pasted in verbatim, and `{{seed}}` filled the same
   way as at step 4. It writes all three files. Never
   two writers. It must reproduce the ledger in plan.md under
   "Decisions (settled, do not re-litigate)", each decision naming the answer
   it came from, so the executing session does not reopen a settled call.
   It ends plan.md with a `## Visuals` section listing the visuals the
   scale rule below calls for, one line each, without drawing them, in the
   pending form `- diagrams/<name>.svg (pending), <type>, <purpose>`.
   `plan_check.rb` does not check a `(pending)` path; 7a removes the marker
   once the SVG is drawn, and from then on the path must exist. With none,
   the section reads "None (single-PR, single-subsystem plan)." When the
   scale rule calls for visuals that will not be drawn, the section carries
   one `visuals deferred: <reason>` line instead, which passes the check.
   Keep the writing agent's id for 7a and 7b.

   Scale rule (deterministic):

   - 0 visuals for a single-PR plan that touches one subsystem.
   - 1 visual for a multi-phase plan, normally a flow or an architecture
     diagram.
   - Up to 3 diagrams when the plan crosses subsystems or services
     (architecture plus sequence or state). Add a cf:diagram timeline or a
     cf:chart schedule when the plan has 4 or more phases.
   - A data chart only when plan.md carries a real numeric table, such as
     load targets, cost, or sizes.

7a. **Visualize.** Skipped when the `## Visuals` list is empty. Otherwise
   spawn one background diagram agent (model {{model:worker}}, description starting `[role:worker]`) from
   `reference/visualize-prompt.md`. It authors diagrams per cf:diagram and
   charts per cf:chart into `<plan_dir>/diagrams/`, reads the palette with
   `--repo <target repo>`, lints for up to 3 rounds (retrying with
   `--no-measure` on exit 3), renders light and dark PNGs with
   `diagram_render.rb` (skipping on exit 3), and never edits the three plan
   files. It returns each SVG with type, purpose, and measured yes or no.
   Then `SendMessage` the writing agent to rewrite `## Visuals` from that
   return, dropping every `(pending)` marker: each SVG's relative path, type,
   purpose with its
   `(phases: all)` or `(phases: N[,N])` tag, and "text measured" or
   "text not measured (no Docker)", plus a note that diagrams are
   illustrative and plan.md wins on any conflict. A visual still failing
   lint after 3 rounds is dropped and noted there; a picture never blocks
   the plan. Only once `## Visuals` lists the `diagrams/<name>.svg` paths,
   write `diagrams/manifest.json` here with `ruby
   ~/.claude/cf/bin/plan_visuals.rb manifest <plan_dir>` (each SVG's sha256
   and phase tag, the plan.md digest, the workflow.js phase count), which is
   what later lets a settled PR be checked against the diagram before it is
   posted. Written earlier, the manifest would resolve the agent's bare
   filenames against the plan dir and silently skip every SVG.

7b. **Roast.** Always runs, here in the main session, estimate first. Cap:
   at most 2 rounds and 0.50 USD in total. Never raise the cap. The ledger
   debits every roast round at its upper bound,
   or at its actual cost when the provider reports usage; `remaining` is
   0.50 minus the debits so far.

   1. Inputs: `--brief <plan_dir>/goal.md --text plan.md --text goal.md`,
      one `--shot` for every
      `-light.png` and `-dark.png` under `diagrams/`, `--kind arch` when an
      architecture diagram exists (else `--kind doc`),
      `--audience "the engineer executing this plan in a fresh session"`,
      `--purpose` set to goal.md's outcomes, and
      `--out-dir <plan_dir>/roast`. The script is
      `ruby ~/.claude/cf/bin/roast.rb`.
   2. Lenses. Run `ruby ~/.claude/cf/bin/plan_lenses.rb --plan-dir
      <plan_dir> --repo <target repo> --cull`. It prints `plan lenses
      always: cf:simplicity`, the ranked `plan lenses candidates:` with
      reasons (paths named in the plan, `lens: keywords:`, `detect:`
      markers), then culls them in one host `claude -p --model {{model:classifier}}
      --max-turns 1` call with every tool off and the plan, goal and
      candidate rubrics on stdin. That call runs on the Claude Code
      subscription and is not debited. Read `plan lenses final:`
      (cf:simplicity plus at most 3, in rank order). If `claude` is missing
      or fails, or plan text matches a sensitive term (nothing is sent),
      it prints a one-line `plan lenses cull skipped` note and
      keeps the rule-based candidates under the cap; record the note.
   3. Before each round, run `ruby ~/.claude/cf/bin/plan_lenses.rb fit
      --remaining <usd> --keep <final routed names> -- <the step 1 args>`.
      It drops routed lenses lowest rank first, then images (every
      `-dark.png`, then every `-light.png`, in name order) until the bound
      fits; goal.md, the complete plan.md and cf:simplicity always stay.
      Use its `plan lenses fit:` flags for the `--estimate-only` call and
      the real call, with `--max-usd` equal to `remaining`, and debit its
      `plan lenses bound:`. On `roast skipped` (exit 3), record "roast
      skipped" in `## Roast` and do not call the critic.
   4. Accept or rebut each P0, P1, and P2 finding yourself. `SendMessage`
      the writing agent to apply accepted text fixes, and resume the diagram
      agent to apply accepted visual fixes, re-lint, and re-render both
      themes with `diagram_render.rb` so round 2 sees the fixed PNGs before
      its estimate. Write `roast/round-N.response.json` for every round run,
      one row per issue in `round-N.json` order, an empty response list when
      it has no findings:

      ```json
      { "responses": [
        { "where": "Phase 2", "problem": "<short>", "verdict": "accept", "change": "<what changed>" },
        { "where": "goal.md", "problem": "<short>", "verdict": "rebut", "reason": "<why>" } ] }
      ```

      `verdict` is `accept` (needs `change`), `rebut`, or `contested` (each
      needs `reason`). `ruby ~/.claude/cf/bin/roast.rb respond --out-dir
      <plan_dir>/roast --round N --accept-all` writes it with every issue
      accepted at the critic's fix; `--verdicts FILE` takes a JSON array of
      `{ "verdict", "change" or "reason" }`, one per issue in order.
      `plan_check.rb` fails a round whose response is missing, of another
      shape, or a different length. Contested calls go to
      `AskUserQuestion`; under `--judge`, through the judge protocol in
      `reference/interview.md`, recorded as `Answered by: judge (roast)`.
   5. Round 2 runs only if
      `ruby ~/.claude/cf/bin/roast.rb decide --out-dir <plan_dir>/roast`
      says continue and its own `fit` against what remains does not print
      `roast skipped`. There is never a round 3. After the last round that
      ran (round 2, or round 1 when the budget ends the loop), run
      `roast.rb decide --out-dir <plan_dir>/roast --cap <rounds completed>`,
      so the plan's own cap counts as the stop and its open P1s are written
      to `followups`. When `decide` stops and prints `followups:`, run the local pass in `skills/roast/SKILL.md` under
      "Open P1s at the stop" over `roast/round-N.response.json` (no further
      paid round) and list each `unresolved` or `escalated` follow-up under
      `## Roast`.
   6. The writing agent appends `## Roast` to plan.md: rounds run, lenses
      applied, open P0/P1 per round (score advisory) and spend (the debits), each finding with its verdict
      (accepted, rebutted, or contested) and resolution, any open P0 or P1,
      and any skip reason.
   7. On a sensitive-term refusal (exit 1), scrub and retry once. Exit 4 (no
      usable key): load the installed cf:enroll with its `cf_enroll` line
      verbatim, then retry the round once. A deferral there, a second exit 4,
      or a second refusal records "roast skipped: <reason>" in `## Roast` and
      continues. Without Docker, roast the text only and
      record "visuals not rendered, text-only roast."

8. **Verify what landed, then seal it.** First read `workflow.js` against the
   final plan.md: step 7b may have changed the plan after the script was
   written. Have the writing agent fix a wrong verification command, a missing
   phase dependency or a phase the roast changed, and say what changed. A fix
   after sealing would ask again. Then run:

   ```bash
   ruby ~/.claude/cf/bin/plan_check.rb <plan_dir>
   ```

   It fails on a missing or empty file, a `goal.md` over 4000 characters, an
   AI-slop glyph, or a `workflow.js` that is missing its literal
   `export const meta = {` header, has no `phase()` call, calls
   `Date.now()`, `Math.random()`, or `new Date()`, or lacks the resource gate
   (see "Resource floors" below). When the plan has a
   `diagrams/` directory or a `## Visuals` section, it also fails on a listed
   SVG that is missing (a `(pending)` line is not checked, and a
   `visuals deferred: <reason>` line settles the section), an SVG with a
   glyph, a home path, or no `data-diagram-type`/`data-chart-type`, and a
   `roast/round-N.json` without a valid `round-N.response.json`. It also fails on a `story.json` or
   `story/*.json` that breaks story-only validation, and on a
   `walkthrough: <slug>` line whose story file is missing. Do not report success until it exits zero.

   On failure, `SendMessage` the writing agent the checker's exact output and
   have it fix and re-run. Up to two rounds. If `goal.md` is still over cap
   after that, trim it yourself (cut implementation detail, which belongs in
   `plan.md`) and say so in the final report.

   After the check exits zero, run `cf plan land <area>/<slug>` (with the same
   flags as step 3's `begin`) and keep its `digest`. Show the user its
   `files`; when `approved` is true, say these are the files it approved. When
   `approved` is false, say in the step-10 message that the first start will
   ask for a yes, and why (`why`). This is the only step that lands. Nothing
   may write to the plan folder afterwards; a later change is landed again and
   that does not approve it. If landing is refused or `cf` is not available,
   stop before the handoff and say why.

9. **Record a pointer.** One short `active`-class `.ctx` doc so a later
   session finds this plan:

   ```bash
   printf '%s' "Plan, goal, and workflow for <slug>: <plan_dir>" | \
     ruby ~/.claude/cf/bin/ctx_store.rb capture \
       --name plan-<slug> --class active \
       --desc "Planning set for <one-line goal>, in flight."
   ```

10. **Emit the handoff.** Fill `reference/handoff-prompt.md`'s block and print
    it as one fenced block, ready to copy. It works in any fresh session on
    this Mac. Report how many interview rounds ran and
    which decisions the user's answers changed, how many visuals landed, and
    the roast rounds, open P0/P1 per round, and spend. The visuals line also says where
    they will post: on the single PR once it settles, or for a multi-PR
    plan on each phase's PR at cf:sweep stack step 4b (`all`,
    architecture, and timelines on the first PR).

    Under merge-ready or local-only, say plainly that this skill has not run anything and that
    pasting the block into a fresh session is what starts execution, then stop here. Under
    admin-bypass or yolo, say the block is a record only and go on to step 11.

    Chat delivery. After the fenced block, never inside it, send the light
    PNGs (`diagrams/<name>-light.png`) in `## Visuals` order with the
    harness `SendUserFile` tool: one call, the files array, display
    `render`, status `normal`. When the tool is absent or no PNG was
    rendered (no Docker at 7a), print `visuals not sent: <reason>` instead.
    The paste block itself never changes.

    Stack landing is the default for a multi-PR plan. When the plan has more than one PR phase,
    the handoff ends with "When the phases are open as PRs, run `/cf:sweep stack <plan_dir>`.",
    so it lands the PRs strictly one at a time by merge mode. A single-PR plan omits the line.

11. **Execute (admin-bypass or yolo only).** Read the session's merge mode
    from the `[cf]` context line. Under merge-ready or local-only this step
    does not run; the skill ended at step 10. Otherwise run
    `cf plan stage <area>/<slug> --landed <digest> --out <scratchpad>` with
    step 8's `digest`, then follow "Run instructions" in
    `reference/handoff-prompt.md` from step 3, starting Phase 1 at once. A
    resume runs `stage --resume`, not `--landed`. On exit 1 launch nothing:
    show the message and the fix. On exit 3 show what changed and the approve
    command, and stop. Do not ask first: the merge mode and the plan just
    landing are the authorization. Step 11 never calls `land`.

## --run

Starts a saved plan from its sealed copy. No research, interview or roast.

1. With no `<area>/<slug>`, run `cf plan list` (`--area <name>` when it asks),
   show the list and ask which plan.
2. Read `reference/handoff-prompt.md` and follow its "Run instructions". Read
   the options from the first line of the request only; the ground rules under
   it hold for this session.
3. Open none of the plan's files until `cf plan stage` returns `ok: true`. Never
   approve a plan, and never call `land`.

## --refresh

Rewrites an older plan's `workflow.js` so it can run from a sealed copy. No
research, interview or roast, and no other step here.

1. `cf plan refresh-begin <area>/<slug>` (other hosts add `--host <host>
   --session <id>`). Show a refusal and stop. On `needed: false`, say so, stop.
   `changed` or `current_backup` means an earlier refresh was left unfinished:
   show them and say that undo returns to `backup`, the script before it.
2. Spawn one agent (model {{model:author}}, description starting `[role:author]`)
   from "Refresh agent" in `reference/research-prompt.md`.
3. `cf plan refresh-finish <area>/<slug>`. On a refusal, send the agent the
   exact message back once and finish again; then stop, with its undo command.
4. Show the diff and every copied file in full, then the undo and approve
   commands it printed, and stop. Never approve, land or run the plan here.

## --export

Writes a saved plan to one file for another machine. Nothing is run. Run it in
the plan's own project, whose sensitive terms are then the ones checked.

`cf plan export <area>/<slug> [--out FILE] [--from TEXT]`, where `--from` is
only what the user asks for. Show its output, warnings in full. Warnings never
stop the file: add no confirmation step. On a refusal, show the message, the
lines and the fix, and stop.

## --import

`cf plan import <file> [--as <area>/<slug>]` unpacks an exported plan with no
approval. On a refusal, show the message, lines and fix, and stop: the user picks
any `--as` name. Show the notices and `old_folder` in full. End with "Nothing has
been run. Start it with `/cf:plan --run <area>/<slug>`", which will ask. When
`needs_refresh` is true, end with the `next` command instead.

## Failure modes

- **Assuming instead of asking.** The failure this skill exists to prevent. If
  you wrote a decision into the plan that the user never saw, and a reasonable
  person could have gone the other way, that is a defect regardless of how
  good the plan reads.
- **Asking instead of deciding.** The opposite failure. Anything settled by
  reading the repo is yours to settle. Do not spend a question on it.
- Ambiguous or one-line goal with nothing to research: ask for the missing
  detail rather than spawning an agent to guess.
- A research agent returns nothing useful: report which question went
  unanswered. Put it to the user at step 5 rather than letting the writing
  agent invent an answer.
- A research agent tries to call `AskUserQuestion` and errors: expected, the
  tool is not available to subagents. Take its candidate questions and ask
  them yourself.
- `plan_check.rb` still failing after two rounds: handled inline at step 8.
- `plan_paths.rb` cannot resolve an area (cwd outside any project, no
  `--area`): ask for the area explicitly.
- The writing agent errors or never reports: say so explicitly and stop. Do
  not silently hand-write the plan yourself.
- No Docker at 7a or 7b: lint with `--no-measure`, skip rendering, roast the
  text only, and record the gap in `## Visuals` and the report.
- No roast key (exit 4): run cf:enroll with the `cf_enroll` line, then
  retry once. Still exit 4 after that, or a second sensitive-term refusal:
  record "roast skipped: <reason>" in `## Roast` and continue.
- Roast exit 5 (openai deferred for this project): record "roast skipped:
  <the [cf] deferred note>" in `## Roast` and continue.
