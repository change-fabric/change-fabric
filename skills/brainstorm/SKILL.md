---
name: cf:brainstorm
group: workflow
description: Divergent step that runs before cf:plan and feeds it. Frames the problem, launches four background agents to generate options from fixed lenses, clusters them into named concepts, culls a shortlist with one cf:roast round, and lets the user pick with AskUserQuestion. Lands brainstorm.md, then chains straight into cf:plan in the same session with the seeded goal; --no-plan keeps a paste-ready cf:plan line instead. It never writes plan.md itself.
---

# CF Brainstorm

Source: own procedure. The parallel fixed-lens fan-out is borrowed from cf:design steps 3 and 4, the question-first framing from cf:prototype, and the plain hand-placed clarity ethos from cf:diagram (which is not invoked).

Trigger: `/cf:brainstorm <problem>` (optionally `--area <a>`, `--slug <s>`, `--no-plan`). `--no-plan` stops after landing brainstorm.md and prints the handoff line instead of chaining into cf:plan.

Question: before anyone plans, have several genuinely different directions been put on the table, and has the user, not the agent, picked the one to plan?

## What it produces

- `<plan_dir>/brainstorm.md`: framing, lenses used, every concept with its source lenses, the roast verdict, the chosen concept, the shortlist and why the rest lost, the seeded goal, and the chain or fallback outcome.
- `<plan_dir>/brainstorm-comparison.md`: the shortlist comparison doc cf:roast reviews.
- `<plan_dir>/roast/`: the roast round log, when the roast ran.

`<plan_dir>` is `<plans_root>/<area>/<slug>`, the same directory cf:plan will use for that slug. When cf:plan runs with `--seed` pointing at this brainstorm.md, which step 9 does by default, it extends that directory in place.

## Reference files

- `reference/lens-prompt.md`: the prompt each generator agent receives.
- `reference/lenses.md`: the three fixed lens briefs and how to choose the topic lens.
- `reference/comparison-doc.md`: template for the shortlist comparison doc.
- `reference/brainstorm-template.md`: template for the landed brainstorm.md.

## Procedure

1. **Resolve location.** Pick a short kebab-case slug from the problem unless `--slug` is given. Run:

   ```
   ruby ~/.claude/cf/bin/plan_paths.rb resolve --slug <slug> [--area <area>]
   ruby ~/.claude/cf/bin/plan_paths.rb mkdir --area <area> --slug <slug>
   ```

   Keep `plan_dir` and its `_tilde` form. If `brainstorm.md` already exists there, AskUserQuestion: overwrite, or stop. If the area cannot be resolved, ask for `--area`.

2. **Frame.** Restate the problem in at most five sentences: who it is for, what hurts, what success looks like, and the hard constraints. Read `reference/lenses.md` and pick a topic lens. Ask one AskUserQuestion that confirms the framing and offers two or three topic lens candidates, the recommended one first. Use the answer; do not ask again.

3. **Diverge.** Render `reference/lens-prompt.md` once per lens (`{{framing}}`, `{{lens_name}}`, `{{lens_brief}}`). Launch four background agents (model {{model:author}}, description starting `[role:author]`) with the Agent tool, all four in a single message so they run in parallel: user-value, simplest-thing, risk-and-ops, and the topic lens. They are read-only researchers: they may read the repo for grounding but write nothing. Never send them as separate messages.

4. **Cluster.** When all four return, merge their options into three to six named concepts. Each concept records which lenses produced it; a concept several lenses reached independently is a signal worth saying out loud. Drop exact duplicates and keep a short "also considered" list for options that did not become concepts.

5. **Shortlist.** Pick two to four concepts for the cull and state in one line why each made it.

6. **Cull.** Write `<plan_dir>/brainstorm-comparison.md` from `reference/comparison-doc.md`. Keep it generic: no client or customer names, since roast runs a sensitive-terms scan. Write `<plan_dir>/brainstorm-brief.md` with the framing from step 2 and the ask: pick the one concept to plan and name the fatal flaw in each other. roast requires `--brief` on every call, the estimate included. Then:

   ```
   ruby ~/.claude/cf/bin/roast.rb --brief <plan_dir>/brainstorm-brief.md \
     --text <plan_dir>/brainstorm-comparison.md --kind doc \
     --audience "the engineer who will plan this" --purpose "pick one concept to plan" \
     --out-dir <plan_dir>/roast --estimate-only
   ```

   Show the `roast estimate:` line. Then run the same command once without `--estimate-only` and with `--max-usd 0.5`. One round only, no regenerate loop. Then run `ruby ~/.claude/cf/bin/roast.rb decide --out-dir <plan_dir>/roast --cap 1`, which treats the single round as the stop and writes its open P1s into the `followups` key of `round-1.response.json` (this makes no paid call). Those `followups` go through the local pass in cf:roast's "Open P1s at the stop" section before step 7, with no second paid round. If the estimate exceeds 0.5 USD, shorten the doc; never raise the cap. If the sensitive-terms scan refuses, scrub the doc and retry once. On exit 4 (no usable key), load the installed cf:enroll with its `cf_enroll` line verbatim, then retry once. If roast still cannot run (a second exit 4, refusal after the retry), say so in one line and continue to step 7 without a verdict. Exit 5 means openai is deferred for this project: relay its one-line note the same way and continue.

7. **Pick.** AskUserQuestion with the shortlisted concepts as options, the roast's leading concept first and marked recommended, each option carrying its one-line tradeoff. Ask a follow-up only for a contested call the roast raised. Under away mode take the recommended concept and report the assumption.

8. **Land.** Write `<plan_dir>/brainstorm.md` from `reference/brainstorm-template.md`. Write the seeded goal as one or two sentences naming the chosen concept. Record a ctx pointer `brainstorm-<slug>` (class active) through cf:ctx pointing at the brainstorm.md tilde path.


9. **Chain into cf:plan.** Unless `--no-plan` was passed, invoke cf:plan yourself in this same session, with the seeded goal, the same `--area`, and the seed:

   ```
   /cf:plan <seeded goal> --area <area> --seed <tilde path to brainstorm.md>
   ```

   cf:plan takes its slug from the seed's parent directory, so the plan lands in the same `plan_dir` beside brainstorm.md even when the seeded goal or a custom `--slug` would derive a different one. From here cf:plan owns everything: it follows the session merge mode exactly as it does when invoked by hand. Under admin-bypass or yolo it continues past its handoff into the Workflow, so the plan auto-executes. Under merge-ready or local-only it stops at its own handoff prompt. This skill adds no second execution path and never calls `Workflow` itself.

   Away mode: the chain still starts cf:plan, and cf:plan applies its own away rule. That rule is that its interview refuses to start while away is on (see cf:plan Boundaries and cf:away), so under away mode the chain cannot proceed. When cf:plan refuses, use the fallback below and name that reason. Nothing else about away mode changes here: brainstorm.md has already landed with the recommended concept, and no question is asked.

   **Fallback.** Print the line below, fenced and paste-ready, with a one-line reason, and stop, only when one of these holds: the user rejected every shortlisted concept (see Failure modes), cf:plan cannot be invoked or refuses to start (including under away mode), or `--no-plan` was passed.

   ```
   /cf:plan <seeded goal> --area <area> --seed <tilde path to brainstorm.md>
   ```

## Rules

- cf:brainstorm never writes plan.md, goal.md, or workflow.js itself; cf:plan writes those. It invokes cf:plan once, at step 9, unless `--no-plan` or a fallback case applies.
- At most four generator agents, one per lens, in one message.
- One divergent pass and one cull. No second round.
- The roast never spends more than 0.5 USD.
- No AI-slop glyphs in brainstorm.md or the comparison doc.

## Failure modes

- Agents return overlapping options: that is clustering's job; do not re-launch.
- An agent fails: cluster from the three that returned and say which lens is missing.
- Roast unavailable: land without a verdict and note it in brainstorm.md.
- The user rejects every shortlisted concept: ask what was missing, record it in brainstorm.md, and stop without chaining. Print the fallback line from step 9 with that reason.
