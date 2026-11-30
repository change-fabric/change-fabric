---
name: cf:uat
group: lanes
description: "Exploratory UAT from the business lens. Takes a story and its acceptance criteria, confirms a charter with the human, walks each criterion as the real persona in an ephemeral browserless Chromium container, and records one verdict per criterion (met, not-met, unclear) with evidence. Writes handoff.md, handoff.pdf, screenshots and session.webm. Advice, never a gate; refuses in CI."
---

# CF UAT

The business lens on the exploratory engine (`scripts/cf_explore.rb`, contract
in `skills/qa/reference/engine-contract.md`). Same engine as `cf:qa`; a
different question. `cf:qa` asks where the change breaks. `cf:uat` asks whether
the real user can do what the story promised, and proves each answer so a
product owner or QA lead can read it without running anything.

It never gates: no gate record, no blocked PR, and it refuses when `CI` or
`GITHUB_ACTIONS` is set (exit 2). Deterministic regression replay is
`cf:testcases`; the release gate is `cf:change`.

Doctrine: `cf:docker` applies. One ephemeral, digest-pinned browserless
container per session, never a host browser, never the Chrome extension.
Secrets come from the environment; never paste one into a charter, a value, a
note or a verdict.

Invoke with a story: a PR, an issue, or free text. Example:
`/cf:uat PR 412, a shopper applies a coupon at checkout`.

## Sign-off

The charter is always confirmed once (step 3), because it sets what the engine
may touch. Past that the run acts by default: it records verdicts and findings
and writes the bundle without asking. `--signoff` asks with `AskUserQuestion`
before each verdict is recorded. A literal `full auto` or `auto` as the first or
last word of the args is stripped with a one-line note that full auto is
already the default. Under away mode `--signoff` is ignored and the run reports
that it assumed the default.

## Steps

1. Gather the story. Read the PR body (`gh pr view`), the linked issue, or the
   text given. Pull out the persona (the "as a ..." line, else the user the
   story names) and every acceptance criterion as one plain sentence each. If
   the source has none, derive them from the story and show them for the
   human to correct; never walk criteria nobody agreed to. Find how the app
   boots and its real health signal; never a fixed sleep. Under `CI`, stop.
2. Charter. Run `ruby ~/.claude/cf/bin/cf_explore.rb charter --text "<story>"
   --lens uat`, then fill what it leaves open: `criteria` (the numbered
   sentences from step 1, in order), `persona`, the `allowed_origins` of the app
   under test, the environment, and an `off_limits` list (URL globs and
   selectors are enforced; free text is guidance). Keep `allow_writes` false
   unless a criterion needs a write, and then only on `local` or a preview with
   test data. Add `redact_params` for any app-specific secret query parameter.
   Save it to a file.
3. Confirm. Show the charter and ask with `AskUserQuestion`: go as is, adjust
   the criteria, persona, timebox or budget, or cancel. For any environment
   other than `local`, say the engine blocks non-GET requests unless writes are
   allowed. A `production` environment needs its own explicit yes and
   `--allow-production`. Under away mode take the safe default (local, no
   writes, 30 minutes, 80 steps) and report the assumption.
4. Start. `cf_explore.rb start --charter <file>`. It returns the session id.
   Credentials for the persona come from the environment or the app's seeded
   test account, never from the charter text.
5. Walk each criterion, in order, as the persona. Use only what that user could
   see and reach: follow the links and controls the page shows, do not guess
   URLs or read the code to find a shortcut. Loop `observe`, think, `act`
   until the criterion's outcome is on screen or cannot be reached. Refs are
   valid for one generation: on `stale_ref`, observe again. On
   `needs_approval`, ask the human; repeat the act with `--approved` only after
   a yes. Finish each criterion with an `observe` so a screenshot shows the
   outcome.
6. Judge and record. One verdict per criterion, written to a JSON file and
   recorded with `cf_explore.rb verdict <session> --json <file>`:
   `{"criterion": 2, "verdict": "met", "evidence": ["screenshots/007-observe.png"],
   "step_numbers": [11, 12], "notes": "Total showed 90.00 after SAVE10"}`.
   `criterion` is the 1-based number from the charter; evidence is required.
   - `met`: the screen shows exactly what the criterion says, in the words a
     user would read. A figure that differs on the first read is re-read once
     on a fresh visit before it counts.
   - `not-met`: the app shows something that contradicts or lacks it, and it
     held after one fresh retry. Also write a finding (below).
   - `unclear`: it cannot be judged: missing test data, no access, or the
     criterion is ambiguous. Say which in `notes`. Never guess a `met`.
   The latest verdict for a criterion wins, so a corrected one is a new record.
7. Findings. Anything wrong the walk exposed that is not a criterion (a broken
   state, a confusing message, a console error the page hid) is a finding
   exactly as in `cf:qa`: title, triage (`bug`, `by-design`, `cant-reproduce`,
   `needs-info`), numbered `repro_steps`, `expected`, `actual`, `severity`,
   `step_numbers`, `url`, `evidence`; recorded with `cf_explore.rb finding
   <session> --json <file>`. Retry anything not `bug` once before settling it.
8. Stop. `cf_explore.rb stop <session>` finalizes the bundle in
   `~/.claude/cf/qa-sessions/<project>/<repo>/<session-id>/`: `handoff.md` (the
   acceptance-criteria table, what passed, findings with repro steps, the
   redacted console errors and failed requests, the gaps and risks), `handoff.pdf`,
   `screenshots/` and `session.webm`. Then write `summary.md` beside it: the
   persona and story in one line, one line per criterion with its verdict, the
   findings by id, and the gaps left for the human, never empty. Print the path
   and a short chat summary. No PR comments and no posting from this skill.

## Evidence policy

The bundle is meant to be shared, so the engine removes what must not travel:
values of password, token, card and SSN-shaped fields (and `autocomplete=cc-*`)
in snapshots and step logs, those fields blurred in screenshots and the video,
secret query parameters (`token`, `code`, `key`, `secret`, `session`, `sig` and
the charter's `redact_params`), and, in console errors and failed requests,
every header, cookie, bearer token and body. Nothing is captured while the page
matches a `url:` off-limits pattern. The bundle is private to the user (0700 and
0600) and bundles older than 30 days are deleted at the next `start`
(`CF_QA_RETENTION_DAYS` changes the window). Secrets a page prints as plain text
outside a field are not blurred; the gaps list says so.

## Failure modes

- Docker unavailable or the image cannot be pulled: report it and stop; no host
  browser fallback.
- The app never becomes ready, or a criterion is ambiguous: ask; a start
  timeout is a reported finding, not a crash.
- `dead_session` or a crashed run: `cf_explore.rb recover <session>` writes the
  bundle from disk; report the session as abandoned. Criteria never walked show
  as `not walked` in the table and as gaps.
- Budget or timebox reached: stop, and the unwalked criteria are listed under
  gaps.
- Video or PDF failed: the bundle still ships the markdown and screenshots with
  a note under "Bundle notes".
