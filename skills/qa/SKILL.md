---
name: cf:qa
group: lanes
description: "Exploratory QA from the engineer's lens. Turns free text into a charter the human confirms, then explores the running app in an ephemeral browserless Chromium container, scoped by the branch diff, and triages each finding. Writes a handoff bundle and summary.md. Advice for a human, never a gate; refuses in CI. Invocable directly."
---

# CF QA

The engineer's lens on the exploratory engine (`scripts/cf_explore.rb`, contract
in `reference/engine-contract.md`). Run it yourself after a fix or feature, so
the QA person who picks the work up knows what was tried and where the gaps are.
It never gates: no gate record, no blocked PR, and it refuses when `CI` or
`GITHUB_ACTIONS` is set (exit 2). Deterministic regression replay is
`cf:testcases`; the release gate is `cf:change`.

Doctrine: `cf:docker` applies. One ephemeral, digest-pinned browserless
container per session, never a host browser, never the Chrome extension.
Secrets come from the environment; never paste one into a charter, a value or a
finding.

Invoke with free text: a PR, a URL, a feature or a flow. Example:
`/cf:qa the coupon field on the cart page`.

## Sign-off

The charter is always confirmed once (step 3), because it sets what the engine
may touch. Past that the run acts by default: it records findings and writes
the bundle without asking. `--signoff` asks with `AskUserQuestion` before each
finding is recorded and before each stub. A literal `full auto` or `auto` as
the first or last word of the args is stripped with a one-line note that full
auto is already the default. Under away mode `--signoff` is ignored and the run
reports that it assumed the default.

## Steps

1. Scope. Read the area from the change: `git diff origin/main...HEAD --stat`
   and the touched routes, components and handlers (or the PR via `gh` when a
   PR is named). The diff sets the area; what sits near it gets the most
   attention. Find how the app boots and its real health signal; never a fixed
   sleep. Under `CI`, stop.
2. Charter. Run `ruby ~/.claude/cf/bin/cf_explore.rb charter --text "<text>"
   --lens qa`, then fill what it leaves open: area from the diff, the
   `allowed_origins` of the app under test, the environment, and an
   `off_limits` list (URL globs and selectors are enforced; free text is
   guidance). Keep `allow_writes` false unless the area needs writes. Save it
   to a file.
3. Confirm. Show the charter and ask with `AskUserQuestion`: go as is, adjust
   the area, timebox or budget, or cancel. For any environment other than
   `local`, say the engine blocks non-GET requests unless writes are allowed. A
   `production` environment needs its own explicit yes and
   `--allow-production`. Under away mode take the safe default (local, no
   writes, 20 minutes, 60 steps) and report the assumption.
4. Start. `cf_explore.rb start --charter <file>`. It returns the session id.
   `--backend` only records who drives the loop (`session`, the default, is
   this session); it launches nothing. To hand the loop to a `claude -p`
   subprocess, start that subprocess yourself with the session id and these
   steps, and pass `--backend claude-p` so the bundle says so.
5. Explore. Loop `observe`, think, `act`, until the checklist is covered or the
   budget ends. Refs are valid for one generation: on `stale_ref`, observe
   again. On `needs_approval`, ask the human; repeat the act with `--approved`
   only after a yes. Checklist, each tried on the changed area first:
   - Edge cases: empty, whitespace, very long, unicode, wrong format.
   - Regressions near the diff: the neighbouring flows the change could touch.
   - Error states: invalid input, a failing request, a missing resource; is the
     message visible, specific and recoverable?
   - Accessibility by use: reach and operate every control with the keyboard
     only (`press` Tab, Enter, Space, Escape), check focus order and focus
     visibility, and read the accessible names in the snapshot for controls
     with no name or a vague one.
   - Boundary data: zero, one, max, negative, off-by-one, duplicates.
   - Double submit: repeat the primary action quickly; look for a duplicate
     effect or an unguarded button.
   - Back and refresh: `back` and `reload` mid-flow; state, form data and URL
     stay coherent.
   - Slow network: `act --do throttle`, then the main flow; loading states,
     timeouts, double fire.
   Note console errors and failed requests the snapshot reports, even when the
   page looks fine.
6. Record. For each thing worth reporting write a finding JSON (title, triage,
   numbered `repro_steps`, `expected`, `actual`, `severity` (low, medium or high), `step_numbers`,
   `url`, `evidence` screenshot paths) and `cf_explore.rb finding <session>
   --json <file>`. A figure that differs on the first read is re-read once on a
   fresh visit before it is called a bug.
7. Triage. Give every finding exactly one state:
   - `bug`: reproduces and contradicts what the change or the product intends.
   - `by-design`: behaves as intended; say what the evidence for the intent is.
   - `cant-reproduce`: seen once and not again after a fresh retry.
   - `needs-info`: cannot be judged without a product answer or access.
   Retry anything not `bug` once before settling it.
8. Stub (optional). For each confirmed `bug` ask whether to render a Playwright
   spec proposal: `cf_explore.rb stub <session> --finding <id>`. It lands in
   the session dir, never in the repo, and is never committed; the human decides
   whether it becomes a test.
9. Stop. `cf_explore.rb stop <session>` finalizes the bundle (`handoff.md`,
   `handoff.pdf`, `findings.jsonl`, `screenshots/`, `session.webm`; secrets are
   redacted and off-limits pages are never captured, see the engine contract).
   Then write `summary.md` in the session dir
   (`~/.claude/cf/qa-sessions/<project>/<repo>/<session-id>/`): the charter in
   one line, what was covered and passed, findings by triage state with their
   ids, and the gaps and risks left for the human, never empty. Print the path
   and a short chat summary. No PR comments and no posting from this skill.

## Failure modes

- Docker unavailable or the image cannot be pulled: report it and stop; no host
  browser fallback.
- The app never becomes ready, or the area is unclear: ask; a start timeout is
  a reported finding, not a crash.
- `dead_session` or a crashed run: `cf_explore.rb recover <session>` writes the
  minimal bundle from disk; report the session as abandoned.
- Budget or timebox reached: stop, list what was not covered under gaps.
