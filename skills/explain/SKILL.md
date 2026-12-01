---
name: cf:explain
group: workflow
description: Explainer deck command. Turns a cf:plan directory, a pull request or a commit range into a short self-contained HTML deck plus a 16:9 PDF, where every claim cites a plan line or a code line, facts are separated from assumptions, and a deterministic check gates the deck before it renders. Two audiences, technical and stakeholder. Invoked by name.
---

# CF explain

cf:explain makes a short deck from a source of truth. The scripts do the parts that must be exact: provenance, the check, the render. You write the one part that is judgment: the claims in `explainer.json`.

## When to use

Use it when someone needs the gist of a plan, a PR or a range without reading it: a reviewer, a stakeholder, a teammate joining mid-stream.

Do not use it for narrated video (cf:walkthrough), a single diagram (cf:diagram), or a chart (cf:chart). Decks inline those SVGs as they are.

## Inputs

`/cf:explain <plan-dir | --pr N | --range A..B> [--audience technical|stakeholder] [--html-only] [--quiz] [--cards] [--roast]`

1. Exactly one source: a plan directory (holds `plan.md`), `--pr N`, or `--range BASE..HEAD`. For `--pr` and `--range`, `--repo DIR` names the checkout (default: the current directory).
2. `--audience technical` (default) or `stakeholder`. It is the deck's `audience` field; read `reference/audiences.md` first. A stakeholder deck covers the problem, the changes, the risks and the open questions.
3. The PDF is rendered by default. `--pdf` states that default explicitly; `--html-only` skips it.
4. `--quiz` runs `ruby ~/.claude/cf/bin/explainer_quiz.rb OUT` after the render: 5 questions from the deck's `quiz`, answered by a no-tools `claude -p` from the slide text alone, 4 of 5 to pass, written to `OUT/quiz.json`. Exit 3 means the local claude CLI is missing or cannot run isolated: say the quiz is unavailable and continue; never write a quiz result by hand. The quiz is for plan sources only: with `--pr` or `--range` stop with "quiz needs a plan source".
5. A deck with a `quiz` gets a self-check after the slides in `explainer.html`: one question at a time, right or wrong, the item's one-line `explain` and a link to its `slide`. It is hidden in print, so the PDF is the slides alone. `--cards` passes through to the render and writes `OUT/cards.csv` (front, back, source) for a spaced-repetition app. Cells a spreadsheet would read as formulas get a leading quote, and a deck with no quiz warns on stderr and writes no file.
6. `--roast` is opt-in and paid: one round of `roast.rb --kind doc`, capped at `--max-usd 0.50`, over the deck's text. Run it only when asked.

## Procedure

Scripts live in `~/.claude/cf/bin/`. `OUT` is the output dir: `<plan-dir>/explainer/` for a plan, else `~/.claude/cf/explainers/<repo-slug>/pr-<N>/` or `range-<base8>-<head8>/` (the sources script prints where it wrote).

1. Sources: `ruby ~/.claude/cf/bin/explainer_sources.rb (--plan DIR | --pr N | --range A..B) [--repo DIR] [--out OUT]`. It writes `OUT/sources.json`: for a plan, every heading with its slug and line span; for a PR or range, every changed file with its added and deleted line spans and the base and head shas (a PR diffs from the merge base). It has no prose. Exit 2 names the problem.
2. Read the source itself, not only `sources.json`: the plan, or the diff. Read `reference/authoring.md` and `reference/audiences.md` in full.
3. Author `OUT/explainer.json` (shape in `reference/authoring.md`). Copy `source` from `sources.json`. At most 10 slides, the last is the one sources slide.
4. Check: `ruby ~/.claude/cf/bin/explainer_check.rb OUT/explainer.json`. Exit 0 clean, 1 with findings printed as `slide <id>: <problem>`, 2 usage. Fix every finding and rerun until clean. Never edit `sources.json` to make a trace pass.
5. Render: `ruby ~/.claude/cf/bin/explainer_render.rb OUT/explainer.json [--repo <target repo>] [--pdf | --html-only] [--cards]`. It refuses a deck that fails the check. It writes `explainer.html` and, by default, `explainer.pdf` through the pinned browserless container. Exit 5 means the HTML was kept but the PDF failed (no Docker, or a slide overflowed its box): report the deck as incomplete, never done, and name the slide.
6. Staleness: `ruby ~/.claude/cf/bin/explainer_render.rb check OUT` reports whether the deck still matches its source. When it is stale, rerun from step 1; nothing rewrites claims for you.
7. Report the paths of the HTML and PDF, the slide count, and anything left as an assumption.

## What the gate does and does not prove

The check proves citation structure and membership: every claim has a kind and a trace, every trace parses and lands inside a span in `sources.json`, the deck fits the slide bounds, the audience is valid. It does not prove the cited text supports the claim. You own that; reread each claim against its line before rendering. The 600-word read limit (180 s at 200 words a minute) is a length budget, not evidence that anyone understood the deck.

## Quiz and roast

The quiz, when run, is a model proxy that tests whether the slide text alone supports the answer key. It is one sample and not evidence that a human understood the change. A fail is reported as a fail; do not rerun until it passes.

The roast is a model critic over the deck; accept or rebut each finding, edit `explainer.json`, and rerun the check and render. It never replaces the check.

## Never

- Invent a trace or edit `sources.json` to fit a claim.
- Tag a deck as sponsored, funded or client work, or name a client in it.
- Fetch external assets: the deck is one self-contained file, and the PDF container has no network.
