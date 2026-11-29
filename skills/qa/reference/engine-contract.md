# Exploratory engine contract

The engine behind `cf:qa` (and later `cf:uat` and `cf:test`). It is advice for a
human, never a gate: it refuses when `CI` or `GITHUB_ACTIONS` is set (exit 2),
is never referenced from the gate path or a workflow, and never writes a gate
record (PRINCIPLES.md, "Exploratory QA never gates"; enforced by
`test/cf_explore_never_in_ci_test.rb`).

The contract is host-neutral. A caller supplies a charter and drives
observe and act turns; the engine returns findings and evidence. The same
shape is what a later cloud runner would take (charter JSON in, findings JSONL
plus an evidence directory out, the stdin and JSON pattern of
`CF_ACCEPTANCE_GRADER`). No cloud runner exists and none is built here.

## Commands

`scripts/cf_explore.rb`, JSON on stdout, exit 0 on success, 1 on an error
(`{"ok":false,"error":{"code","message"}}`), 2 when refused in CI.

| Command | Does |
| --- | --- |
| `charter --text "<free text>" [--lens qa\|uat]` | Prints a draft charter for the human to approve. No model call. |
| `start --charter <file> [--backend ...] [--max-usd N] [--allow-production]` | Validates, reaps stranded sessions, creates the session dir, starts one ephemeral browserless container and its daemon, returns when `ready`. |
| `observe <session>` | Compact snapshot: URL, title, interactive accessibility nodes with refs, console errors, failed requests, screenshot path. Returns a `generation`. |
| `act <session> --do <op> [--ref R] [--value V] [--approved]` | One action on the persistent page; appends to `steps.jsonl`. Ops: `click`, `fill`, `press`, `goto`, `back`, `reload`, `throttle`. |
| `finding <session> --json <file>` | Appends a finding to `findings.jsonl`. |
| `stub <session> --finding <id>` | Renders a Playwright `.spec.ts` proposal for a confirmed bug into the session dir. Never into the repo, never committed. |
| `stop <session>` | Finalizes through the daemon, writes the bundle, removes the container. Idempotent. |
| `status`, `kill`, `recover <session>` | Inspect, terminate, or read-only recover an abandoned session. |

A `<session>` is an id (looked up under the repo's store, then the whole store)
or a session directory.

## Charter (in)

```json
{
  "lens": "qa",
  "mission": "Probe the coupon field for bad input",
  "persona": "an engineer probing edge cases near the change",
  "area": "/cart",
  "timebox_min": 20,
  "step_budget": 60,
  "off_limits": ["url:*/admin/*", "selector:[data-testid=billing]", "do not email real customers"],
  "allowed_origins": ["http://localhost:3000"],
  "environment": "local",
  "allow_writes": false,
  "start_url": "http://localhost:3000/cart"
}
```

A human writes free text; `charter` expands it and the human approves the
result before `start`. `timebox_min` is 1 to 240, `step_budget` 1 to 500.
`allowed_origins` are bare origins (scheme, host, port). `start_url` is
optional and must sit inside them.

Safety, enforced by the daemon on the page's own requests:

- Origins. Navigation and every request to an origin outside `allowed_origins`
  is blocked and recorded as a `blocked` step. `localhost`, `127.0.0.1` and
  `[::1]` are rewritten to `host.docker.internal`, the route the container uses
  to reach the host, in both the list and `goto` values.
- One page. Links with `target` and `window.open` open in place, so the guard
  covers them; any other new browser target is auto-attached paused and closed
  (a popup) or given the same interception (a worker) before it runs.
- WebSockets. Interception does not see them, so the page's `WebSocket` constructor
  refuses origins outside the list (best effort, inside the page).
- Environment. `local`, `preview`, `staging` or `production`. `production` is
  refused at `start` unless `--allow-production` is passed, which the skill
  does only after the human confirms it with `AskUserQuestion`.
- Writes. Outside `local`, every request that is not GET, HEAD or OPTIONS is
  blocked unless the charter sets `allow_writes: true`; each block is a step.
  This is the boundary, at the network. Where writes are open (local, or
  `allow_writes`), a `click` on an element whose accessible name matches
  delete, remove, pay, purchase, buy, send, invite or publish is refused with
  `needs_approval` until the caller repeats it with `--approved` after the
  human agrees. A `press` with no ref is guarded the same way against the
  focused element (Enter and Space for the prompt, every key but Tab, Escape,
  arrows, Home, End and paging for off-limits selectors). The verb list is an extra prompt, not the boundary.
- Off limits. `url:<glob>` entries block matching requests; `selector:<css>`
  entries refuse an act on a matching element or its descendants; while the
  page matches a `url:` entry `observe` returns no snapshot and no screenshot.
  Any other entry is free-text guidance, echoed in every snapshot and listed
  in the handoff as unverifiable.
- Budget. `act` is refused with `budget_exhausted` past `step_budget` actions
  and `timebox_exceeded` past `timebox_min`. Observes, blocks and the initial
  navigation do not spend the budget. The CLI checks before it calls the
  daemon and the daemon checks again.

## Session dir (out)

`~/.claude/cf/qa-sessions/<project>/<repo>/<session-id>/`, directory 0700, files
0600 (`CF_QA_SESSIONS_DIR` overrides the root). Project and repo come from the
git remote, else the checkout path.

| File | Holds |
| --- | --- |
| `charter.json` | The approved charter. |
| `session.json` | State, pid, container name, deadline, backend, cost ceiling, terminal status, finalization stages. |
| `steps.jsonl` | One row per action, observe, block and dialog: `n`, `ts`, `op`, target role and name, value, URL. Secret-named fields are redacted and URL query values for `token`, `code`, `key`, `secret`, `session` and `sig` are replaced. |
| `findings.jsonl` | One finding per line (below). |
| `screenshots/NNN-observe.png` | One per observe. |
| `handoff.md` | The bundle: charter, what was tested, findings with repro steps, gaps and risks for the human (never empty), evidence list. |
| `stubs/<finding>.spec.ts` | Optional spec proposals. |
| `daemon.sock`, `daemon.log` | The daemon's socket and log. |

The evidence directory is the session dir: `screenshots/` plus `steps.jsonl`.

### Findings

```json
{
  "id": "F-001",
  "title": "Coupon field crashes on a trailing space",
  "triage": "bug",
  "repro_steps": ["Open /cart", "Enter 'SAVE10 ' in Coupon", "Press Apply"],
  "expected": "an inline error",
  "actual": "a blank page",
  "severity": "high",
  "step_numbers": [4, 5, 6],
  "url": "http://localhost:3000/cart",
  "evidence": ["screenshots/003-observe.png"]
}
```

`triage` is one of `bug`, `by-design`, `cant-reproduce`, `needs-info`.
`title`, `triage` and a non-empty `repro_steps` are required; `id` and
`created_at` are assigned on append. Only a `bug` can be stubbed. A finding
accepted while the session is finalizing waits for it, and one accepted after
it ended rebuilds `handoff.md`, so the bundle never omits a recorded finding.

## Session daemon protocol

`start` launches `scripts/cf_explore_cdp.js` as one detached daemon per session.
It alone owns the CDP connection and the page, over a Unix socket at
`<session dir>/daemon.sock` (bound by relative name, since socket paths are
short) carrying newline-delimited JSON:

- Request `{id, op, args, generation}`, response `{id, ok, result}` or
  `{id, ok:false, error:{code, message}}`. Ids are monotonic per client and
  echoed.
- Mutations (`observe`, `act`) run through one queue; a second one waits and
  never interleaves.
- Every `observe` returns a `generation`; a ref is `<generation>.<n>`. A ref from
  an older generation, or one whose node is gone, is rejected with `stale_ref`
  and the caller observes again. Navigation starts a new generation.
- `start` returns only after the daemon has loaded `start_url` and written
  `ready` and its pid to `session.json`. `stop` sends `shutdown`; the daemon replies `closing`,
  finalizes, and exits.
- A missing socket or dead pid is `dead_session` with the session dir, and a
  silent daemon is `timeout`; nothing hangs.

States in `session.json`: `starting`, `ready`, `finalizing`, `closed`, `failed`,
`abandoned`.

## Finalization and supervision

The daemon owns finalization, idempotent and recorded stage by stage in
`session.json`: stop accepting actions (`finalizing`), drain the action already running (a queued one is refused), flush evidence, persist
the terminal status, build the bundle through `scripts/cf_explore_handoff.rb`,
then remove the container. Deadlines: a watchdog finalizes at `timebox_min`
plus 5 minutes; an idle reaper finalizes after 15 minutes without a request.

An external supervisor does not depend on the daemon. Each container is labeled
`cf.explore.session`, `cf.explore.deadline` (start plus timebox plus 5 minutes,
unix epoch) and `cf.explore.dir`. Every `start`, and the `change_docker` label
sweep, remove containers past their deadline or whose session dir is gone;
`start` also runs `recover` on each stranded session. `recover` never touches
the browser: it marks the session `abandoned` and writes the minimal bundle
from what is on disk.

## Backend and cost

`--backend session|claude-p|api` records who drives the loop. `session` (the
default) is the calling Claude Code session; `claude-p` is a `claude -p`
subprocess; both run on the subscription and are bounded by the charter's
step and minute budgets. `api` is opt-in and requires `--max-usd N`, the cost
ceiling the roast scripts use, stored as `cost_ceiling_usd` in `session.json`;
`--max-usd` with any other backend is rejected. This phase ships only the flag
and ceiling plumbing. There is no cloud runner.
