# CHANGE.md frontmatter specification

Schema version: 0.41.0

Status: stable. This is the golden reference for authoring a repo's
`CHANGE.md` frontmatter. A maintainer or an AI agent creating a new repo's
`CHANGE.md` reads this to get every field right without reverse-engineering
the parser. The field set and version here are kept honest by
`test/change_schema_spec_test.rb`, which fails if this document and the
parsing code (`scripts/change_schema.rb`) drift.

## What CHANGE.md is

`CHANGE.md` is a repo's answer to "how do changes get made here." It sits in the
same lineage as the emerging class of well-known, root-level project convention
files that a tool or a newcomer reads to operate correctly in a specific repo:

- `AGENTS.md` answers "how does a coding agent work in this repo."
- `CLAUDE.md` answers "what does Claude need to know to work here."
- `design.md` answers "how is this project designed."
- `CHANGE.md` answers "how do changes get made and promoted here."

Like those, it is a single conventionally-named root file, kept concise and
current, treated as a first-class part of the repo rather than an afterthought,
and written so a newcomer (human or agent) gets correct behavior from reading it.
It must also be self-contained: it must not cite or depend on another tool's own
internal conventions (a coding harness's config vocabulary, an unrelated
CLAUDE.md table), since change-fabric reads only this file.
Its substance is the concrete governance FAQ (promotion rules, self-review
policy, admin-bypass conditions) in the prose body, plus the two machine-readable
frontmatter blocks this spec covers.

## Structure

`CHANGE.md` opens with a single YAML frontmatter block fenced by `---`, carrying
two required top-level keys plus two optional ones, followed by the prose
governance FAQ:

```
---
spec_version: "0.9.0"   # optional: the schema version this file was authored against
change_config:
  ...        # mechanical target-app details the audit lanes read
change_policy:
  ...        # machine-checkable governance the merge gate enforces
contributors_team:
  ...        # optional: the team this repo belongs to, and where its artifacts publish
---

# Change management for <repo>
...prose FAQ...
```

There is no separate config file. A repo can carry only `CHANGE.md`, with none
of the audit tools installed as its own dependencies; the platform supplies each
runner as an ephemeral, digest-pinned container.

`reference/CHANGE.template.md` is a complete, copyable starting point. This spec
is the field-by-field authority behind it.

### spec_version (0.3.0): pinning a file to the schema it was authored against

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `spec_version` | string | no | The schema version (this document's "Schema version" line) `CHANGE.md` was authored against. Compared against the installed toolkit's `ChangeSchema::VERSION` at every config load; a mismatch never blocks a run, but surfaces a named warning (`doctor`, and at the top of a real sweep) rather than letting a field the installed toolkit does not understand yet (or no longer emits) fail silently. Omit it and nothing is checked. |

### inbox_root (0.12.0): where cf:inbox's agent-handoff state lives

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `inbox_root` | string | no | Overrides where this repo's `cf:inbox` agent-handoff state (roster, per-role inboxes, `LEDGER.md`) lives, e.g. `~/notes/team-handoff` to share one inbox across several repos on one team. A leading `~/` expands against the home directory; a relative path resolves against the repo root. Read directly from `CHANGE.md`'s frontmatter by `InboxPaths`, never through the `ChangeConfig` validator, so a malformed `change_config:` or `change_policy:` block never affects it and a repo with no `CHANGE.md` at all still resolves a default. `ENV["INBOX_ROOT"]` overrides this field in turn. Omit it and `cf:inbox` falls back to a zero-config default keyed off this repo's working directory. See `skills/inbox/SKILL.md`. |

### scheduled_lanes (0.35.0): lanes that run on a cadence or on request

A top-level list, read directly from `CHANGE.md`'s frontmatter by
`scripts/scheduled_lane.rb` (never through the `ChangeConfig` validator, so a
malformed `change_config:` block does not affect it). Each entry is one lane a
CI schedule or a manual dispatch runs; the driver runs its command under a
timeout, grades it only from a result file, optionally walks a feature-flag
matrix through repo-declared adapter commands, and reports to sinks.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `scheduled_lanes[].id` | string | yes | Lane id, `[a-z0-9-]`, unique in the list. Keys the stable sink label `scheduled-lane:<id>`. |
| `scheduled_lanes[].run` | string | yes | Command run through `/bin/sh -c`. Exit 0 passes, nonzero fails. It must write the result file (see the result contract below). |
| `scheduled_lanes[].result_file` | string | yes | Path of the JSON the run writes. Each run gets its own copy of it, `<stem>.<iteration>.json`, passed in `CF_LANE_RESULT_FILE`, so one iteration never reads another's file. |
| `scheduled_lanes[].deployed_sha_cmd` | string | no | Prints the SHA deployed to `{env}`. Run immediately before and after each lane run; a changed value marks the run `infra` with `sha_moved`. Needed to label or fail a release-diligence run whose deployed SHA is not the tag's. |
| `scheduled_lanes[].cadence` | `nightly`, `weekly` or `dispatch-only` | yes | When the repo's workflow runs the lane. A label for the workflow author and reports; the driver never schedules anything itself. |
| `scheduled_lanes[].timeout_minutes` | integer 1 to 360 | yes | Limit on one run of `run`. A timeout is an `infra` failure. |
| `scheduled_lanes[].dispatch_inputs` | list | no | The workflow_dispatch inputs the lane honors, from `ref`, `lanes`, `matrix`, `release_tag`, `approved_keys`. Documentation for the workflow author. |
| `scheduled_lanes[].matrix.mode` | `off` or `touched-one-at-a-time` | yes (with `matrix`) | `touched-one-at-a-time` turns on each listed flag alone, runs the lane, and restores it. |
| `scheduled_lanes[].matrix.touched_cmd` | string | with `touched-one-at-a-time` | Prints one flag key per line. Used by whoever prepares the dispatch and by `--dry-run`; a matrix run never recomputes keys from it. |
| `scheduled_lanes[].matrix.flip_cmd` | string | with `touched-one-at-a-time` | Sets `{flag}` on in `{env}`; exit 0 when applied. Must contain `{flag}`. |
| `scheduled_lanes[].matrix.revert_cmd` | string | with `touched-one-at-a-time` | Sets `{flag}` off in `{env}`; exit 0 when applied. Must contain `{flag}`. |
| `scheduled_lanes[].matrix.read_cmd` | string | with `touched-one-at-a-time` | Prints `on` or `off` for `{flag}` in `{env}`. |
| `scheduled_lanes[].matrix.list_on_cmd` | string | with `touched-one-at-a-time` | Prints every key effective on in `{env}` beyond the seeded defaults, one per line. Empty means clean. |
| `scheduled_lanes[].matrix.ledger_cmd` | string | with `touched-one-at-a-time` | Gets or puts the revert ledger in durable storage the repo chooses, never runner-local disk. Called as `<ledger_cmd> get` (prints the JSON, or nothing when there is none) and `<ledger_cmd> put` (JSON on stdin). |
| `scheduled_lanes[].matrix.ledger_credential_env` | string | no | Name of the env var holding the write-scoped credential `ledger_cmd` uses. The driver hands it to `ledger_cmd` only and refuses a matrix run when it is unset; every other command, `run` included, runs without it. |
| `scheduled_lanes[].matrix.lock_group` | string | with `touched-one-at-a-time` | The concurrency group every workflow that flips flags in the env must share. |
| `scheduled_lanes[].matrix.max_flags` | integer 1 to 50 | no (default 5) | More keys than this refuse the run. |
| `scheduled_lanes[].matrix.revert_headroom_seconds` | integer 0 to 3600 | no (default 300) | Time reserved per key for adapter commands and the revert, at least 80 seconds. Each adapter command runs under a timeout of a sixteenth of it (at least 5 seconds), so a stalled adapter ends in a classified failure and the restore step still runs. |
| `scheduled_lanes[].matrix.settle_seconds` | integer 0 to 3600 | no (default 90) | Wait between a confirmed flip and the lane run. |
| `scheduled_lanes[].matrix.forbid_envs` | list of strings | no (default `[production]`) | Envs the driver refuses. `production` cannot be removed. |
| `scheduled_lanes[].sinks[].type` | `github_issue`, `release_comment` or `chat_dm` | yes (per sink) | `github_issue` upserts one open issue per lane; `release_comment` posts diligence results when a release tag is given; `chat_dm` pipes the report to a repo command. |
| `scheduled_lanes[].sinks[].labels` | list of strings | no | Extra labels on the lane's issue (`github_issue`). |
| `scheduled_lanes[].sinks[].assignee_on_app_failure` | string | no | Login assigned when the failure class is `app` (`github_issue`). |
| `scheduled_lanes[].sinks[].assignee_on_infra_failure` | string | no | Login assigned when the failure class is `infra` (`github_issue`). |
| `scheduled_lanes[].sinks[].cmd` | string | yes for `chat_dm` | Repo command that sends the message. The body arrives on stdin; the driver posts nowhere itself. |

Result contract. Before `run` the driver exports `CF_LANE_RUN_ID` (the GitHub
run id and attempt, or a generated id locally, plus `-<iteration>`),
`CF_LANE_RESULT_FILE`, `CF_LANE_REF` and `CF_LANE_ENV`. The run writes
`CF_LANE_RESULT_FILE` as JSON:

```json
{ "schema": "cf-lane-result/1", "run_id": "<CF_LANE_RUN_ID>", "status": "pass",
  "cases": [ { "name": "switch-view", "grade": "pass", "step_ms": 1200, "reason": null } ] }
```

The verdict comes only from that file. A missing, unparseable, invalid or stale
file (another run id), a timeout, a spawn error or an adapter error is class
`infra`. A valid file saying `fail` is class `app`. The verdict is fail
whenever the exit code is nonzero, even if the file says `pass`; that case is an
`app` fail noted `exit/status disagree`.

Matrix rules. Strictly one flag on at a time. Before anything else the driver
sweeps the revert ledger and restores every unreverted key to its recorded seed
state, then for each key in `--keys` (the set the dispatch's recorded decision
bound): reads `list_on_cmd` (anything printed aborts as `infra`), reads the
key's seed state, writes the ledger row, flips, confirms with `read_cmd`, waits
`settle_seconds`, runs the lane, and restores the seed state and confirms it,
on a lane failure, an exception, a timeout, or a trapped TERM or INT alike. A
revert that does not confirm stops the matrix, classes it `infra` and names the
stuck flag. A revert needs authority: a decided matrix dispatch
(`--receipt <id>`) or `scheduled_lane.rb recover --env <env> --receipt <id>`
under a standing `revert-to-seed` receipt; a scheduled run with `--matrix off`
only detects (unreverted ledger rows, stray on flags) and reports. The required
time, `keys * (settle + timeout_minutes * 60 + headroom)` plus 120 seconds per key when
`deployed_sha_cmd` is declared (two reads, each limited to 60 seconds), must fit the workflow
job's `timeout-minutes` (`--job-timeout-minutes`) minus 10 minutes. The driver
checks that a receipt id is present, not that it is valid; the workflow gates
the dispatch on the decision that issued it.

A workflow for a lane looks like this, and every workflow that flips flags in an
env sets `concurrency.group` to that env's `lock_group`:

```yaml
on:
  schedule: [{ cron: "0 7 * * *" }]
  workflow_dispatch:
    inputs:
      ref: { type: string, default: main }
      lanes: { type: string, default: all }
      matrix: { type: choice, options: ["off", touched], default: "off" }
jobs:
  lane:
    runs-on: ubuntu-latest
    timeout-minutes: 60
    steps:
      - run: >-
          ruby ~/.local/share/change-fabric/bin/scheduled_lane.rb run --config CHANGE.md
          --lane app-smoke-timing --ref "${{ inputs.ref || 'main' }}"
          --matrix "${{ inputs.matrix || 'off' }}" --release-tag "${{ inputs.release_tag }}"
```

`--env` defaults to `staging`; `--dry-run` prints the plan and runs nothing (with
`--matrix touched` it also runs `touched_cmd`). Exit codes: 0 pass, 1 fail,
2 usage or config error, 3 pass whose sinks failed.

`report-infra --lane <id> --reason <text>` reports class `infra` to the sinks
without running the lane, for an outer failure job. A run writes
`scheduled-lane-result.json` (override with `--out`) with the ref, matrix mode,
release tag, deployed SHA, run id and one row per matrix key. With
`--release-tag`, a deployed SHA that differs from the tag's labels every sink
body `staging at <sha>, not <tag>`, sets `ref_mismatch: true` and fails the
diligence run; an unverifiable deployed SHA fails it too.

## Conventions in the field tables

Field paths are dotted. Placeholder segments are literal and mean:

- `<lane>`: any of the six lanes: the five dockerized audit lanes `k6`, `a11y`,
  `zap`, `browserless`, `testcases`, plus the host-run `command` lane (0.17.0),
  which accepts only `enabled` and `commands` (see its own section).
- `<ref>`: a promotion target (0.9.0; formerly `<branch>`, since only
  branches were promotion targets before this version). An unprefixed key (or
  `branch:<name>`) is a git branch, gated at merge time. A `tag:<glob>` key is
  a tag pattern, gated at tag-push time. See "change_policy tag rules" below.
- `<profile>`: any name under `change_config.profiles` (a deploy target such as `staging`).
- `<app>`: any name under `change_config.apps` (an app in a monorepo, 0.4.0).
- `<adapter>`, `<channel>`, `<tracker>`, `<event>`, `<state>` (0.19.0): see
  "execution, outbound, trackers" and "change_policy.trackers" below.
- `<flags>`, `<metrics>`, `<cohort>`, `<verdict_source>`, `<rollout>` (0.24.0):
  see "change_config.delivery" and "change_policy.delivery" below.
- `<runner>`, `<backup>`, `<window>`, `<op>`, `<param>` (0.29.0): see "Bounded
  prod runner" below.
- `[]`: a field on each item of a list.

Required means the platform cannot run without it. Almost everything is optional
with a sensible default; the one hard requirement is that at least one lane is
present and enabled.

## change_config fields

The mechanical block the audit lanes read. `boot` describes how to stand the app
up and confirm it is ready; `lanes` describes what to audit.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_config.project` | string | no (default `project`) | Label used in the Desktop report filename. |
| `change_config.boot.up` | string | no | Command that brings the app up, run from the repo root. Omit to assume the app is already running. Must return promptly and leave the app running in the background: a foreground command (`pnpm dev`) has to be self-detached (`nohup ... & echo $! >pidfile`, with `down` killing the recorded pid), since the run never proceeds past a command that blocks. |
| `change_config.boot.down` | string | no | Teardown command, always run after the sweep. `docker compose down` alone leaves named volumes intact across runs; add `-v` when the app's seed data is not fully idempotent, at the cost of a slower next boot. |
| `change_config.boot.network` | string | no | An existing docker network the runners join to reach app services by name. Omit to create an ephemeral network and reach the app via `host.docker.internal`. |
| `change_config.boot.target_url` | string | no | In-network base url the lanes default to (service-name form on a compose network). A per-lane `base_url` overrides it. |
| `change_config.boot.health.url` | string | no | Host-reachable url polled from the host (via curl, so a local-CA dev cert is trusted). Omit to skip the health wait. Prefer a published host port (created by the same `boot.up`) over a named host routed through a separately-running reverse proxy: the proxy is not part of this run's compose project, so a fresh ephemeral boot's container is never wired into it and the poll gets no response even though the app itself is healthy. |
| `change_config.boot.health.expect_status` | integer | no (default 200) | HTTP status that means healthy. |
| `change_config.boot.health.timeout_seconds` | integer | no (default 120) | How long to wait for health before failing the run. |
| `change_config.boot.env_file` | string or list of string | no | Repo-relative path(s) of env file(s) (simple `KEY=VALUE` lines, not shell `source`), later files winning over earlier ones. Since 0.17.0 a value source only: a key reaches `boot.up` or `boot.down` only when `boot.env` declares its name, and the environment wins over the file. Lets a compose `build.args:` entry's `${VAR}` interpolation resolve (Compose reads `build.args` from the shell/`.env`, never from a service's own `env_file:`) without pre-exporting anything. A missing declared file fails the run by name. |
| `change_config.boot.env` | list of string | no (default none) | (0.17.0) The variable names `boot.up` and `boot.down` may see beyond the minimal environment (`PATH`, `HOME`, `DOCKER_HOST`, `TERM`, plus `CF_CHANGE_RUN_ID`, `CF_CHANGE_TARGET_URL`, `CF_CHANGE_HEALTH_URL`). Each value comes from the environment first, then `boot.env_file`. A name that resolves to nothing stops the run, naming every missing variable. Values are masked in captured output, reports and published media. Names must match `[A-Z_][A-Z0-9_]*` and may not repeat a base or `CF_CHANGE_*` name. |
| `change_config.boot.timeout_seconds` | integer | no (default none) | (0.17.0) Limit for `boot.up` and for `boot.down`, from 1 to 21600. On expiry the step's whole process group is killed (TERM, then KILL after 10s) and the run fails naming the timeout. Absent means no limit, so a long first build is never cut short. |
| `change_config.boot.add_hosts` | list of string | no | (0.15.0) `HOST:TARGET` docker `--add-host` mappings for the browser container, which cannot read the host's `/etc/hosts`. `TARGET` is an IP or `host-gateway` (the host). Lets a lane or a cf:qa flow reach a local dev hostname served by a reverse proxy on the host. |
| `change_config.boot.ignore_https_errors` | boolean | no (default false) | (0.15.0) Ignore certificate errors for a local dev CA the browser container lacks. Refused unless `boot.target_url` is local: `localhost`, `*.localhost`, `*.local`, `*.test`, `*.internal`, a private IP, or a name `boot.add_hosts` maps to `host-gateway` or a private IP. While on, the browser aborts every HTTPS request to a host outside that local set, so no public certificate is ever skipped. |
| `change_config.lanes.<lane>.enabled` | boolean | no (default true) | Whether this lane runs. Set false, or omit the lane, to skip it. |
| `change_config.lanes.<lane>.base_url` | string | no | Per-lane override of `boot.target_url`. |
| `change_config.lanes.<lane>.basic_auth.username_env` | string | no | Name of the environment variable holding the real HTTP Basic Auth username for a browser lane (`a11y`, `browserless`) hitting a target gated by it. The value is never written into `CHANGE.md`, the same rule `browserless.auth.email_env` already follows. Answered via `page.authenticate()`, never embedded in a url (see the 0.3.0 changelog entry for why). |
| `change_config.lanes.<lane>.basic_auth.password_env` | string | no | Name of the environment variable holding the real password paired with `basic_auth.username_env`. |
| `change_config.lanes.<lane>.wait_for.selector` | string | no (default `body`) | (0.10.0) The readiness contract a browser lane (`a11y`, `browserless`, `testcases`) waits on after a navigation, before it grades the page: a selector that must exist. Written as a bare string (`wait_for: "[data-test=ready]"`) this is the field it fills. It replaces the old bare `networkidle2`, a timing heuristic that passes early on a page still hydrating and hangs on one holding an open socket. The wait condition is the contract; the timeout below is only the failure mode. |
| `change_config.lanes.<lane>.wait_for.load_state` | enum `load` `domcontentloaded` `networkidle0` `networkidle2` | no (default `domcontentloaded`) | (0.10.0) The Puppeteer load state the navigation itself waits for. An unrecognized value falls back to the default rather than being handed to Puppeteer, which would read as a navigation error on every route. |
| `change_config.lanes.<lane>.wait_for.url_contains` | string | no | (0.10.0) A fragment the browser's final url must contain before the page is graded, for a route that is only ready once a client-side redirect has settled. |
| `change_config.lanes.<lane>.wait_for.url_matches` | string | no | (0.10.0) A regular expression the browser's final url must match, for the same reason as `url_contains` when a fragment is not precise enough. |
| `change_config.lanes.<lane>.wait_for.timeout_ms` | integer | no (default 30000) | (0.10.0) How long the readiness contract may take before it is declared unmet. A bound on failure, not the definition of ready. |
| `change_config.lanes.<lane>.retries` | integer | no (default 0) | (0.10.0) How many times to re-run this lane while it is failing. Zero by default, and deliberately: a gate that quietly re-runs until green is not a gate. A finding that only stopped failing on a later attempt keeps its real status and is recorded `flaky` beside it, with the attempt count, so a pass bought by a re-run is legible as one. |
| `change_config.lanes.k6.script` | string | no | Repo-relative k6 script. Omit for the built-in light-load default. |
| `change_config.lanes.k6.env` | map | no | Environment variables passed to the k6 container (e.g. `BASE_URL`, `VUS`, `DURATION`). The built-in default script also reads `HEALTH_PATH` for the route it hits; when omitted here it defaults to `boot.health.url`'s own path, so the load test targets the same route the health check already proved reachable rather than an independently-guessed `/health`. |
| `change_config.lanes.k6.thresholds.http_req_failed` | string | no | k6 threshold expression applied to the built-in default script (e.g. `rate<0.01`). |
| `change_config.lanes.k6.thresholds.http_req_duration` | string | no | k6 threshold expression applied to the built-in default script (e.g. `p(95)<500`). |
| `change_config.lanes.k6.scenario.window` | string | no (default `per minute`) | The unit the expected peak is expressed in. |
| `change_config.lanes.k6.scenario.assumptions` | string | no | The pessimistic-in-its-favor assumptions behind the funnel, shown in the report narrative. |
| `change_config.lanes.k6.scenario.funnel[].stage` | string | no | Name of a funnel stage. |
| `change_config.lanes.k6.scenario.funnel[].value` | number | no | Absolute count at a stage (the funnel's starting volume). |
| `change_config.lanes.k6.scenario.funnel[].rate` | number | no | Multiplier applied to the running total at a stage (e.g. `0.25`). |
| `change_config.lanes.k6.scenario.expected_peak` | string | no | Explicit expected peak; derived from the funnel when omitted. |
| `change_config.lanes.k6.scenario.tested_to` | string | no | What the app was actually tested to, in prose. |
| `change_config.lanes.k6.scenario.tested_rate` | number | no | Tested sustained rate in the same unit as `window`; when present, the report computes the safety-margin multiple. |
| `change_config.lanes.k6.scenario.safety_margin` | string | no | A stated margin, used only when `tested_rate` is absent. |
| `change_config.lanes.k6.scenario.overload` | string | no | How the app behaves when deliberately pushed past its ceiling. |
| `change_config.lanes.k6.scenario.comparison` | string | no | One relatable comparison for the scale. |
| `change_config.lanes.a11y.routes` | list of string | no (default `/`) | Routes to scan with axe-core. |
| `change_config.lanes.a11y.threshold` | enum `minor` `moderate` `serious` `critical` | no (default `serious`) | Impact level at or above which a violation fails the lane. |
| `change_config.lanes.a11y.auth.login_url` | string | yes, to scan a route behind a login (unless `auth.steps` is used instead) | (0.11.0) The same login-flow block `lanes.browserless.auth` defines, field for field. The lane logs in once before the route loop, so every route is scanned with the session's cookies; there is no per-route opt-in. Login page path (relative to the lane's base url) or absolute url. |
| `change_config.lanes.a11y.auth.email_env` | string | yes, to log in (shorthand form) | (0.11.0) Name of the environment variable holding the real test login email/username. The value is never written into `CHANGE.md`. |
| `change_config.lanes.a11y.auth.password_env` | string | yes, to log in (shorthand form) | (0.11.0) Name of the environment variable holding the real test login password. Never written into `CHANGE.md`. |
| `change_config.lanes.a11y.auth.email_selector` | string | no (default `input[name="email"]`) | (0.11.0) CSS selector for the email/username field (shorthand form). |
| `change_config.lanes.a11y.auth.password_selector` | string | no (default `input[type="password"]`) | (0.11.0) CSS selector for the password field (shorthand form). |
| `change_config.lanes.a11y.auth.submit_selector` | string | no (default `button[type="submit"]`) | (0.11.0) CSS selector for the login form's submit control (shorthand form). |
| `change_config.lanes.a11y.auth.wait_for_selector` | string | no | (0.11.0) Selector to wait for after submit, confirming the post-login page rendered before any route is scanned (shorthand form). |
| `change_config.lanes.a11y.auth.timeout_ms` | integer | no (default 15000) | (0.11.0) Timeout for each login step (shorthand form). |
| `change_config.lanes.a11y.auth.steps[].url` | string | yes, on the first step | (0.11.0) Page to navigate to before filling this step's fields, for a login needing more than one form (an OTP flow). |
| `change_config.lanes.a11y.auth.steps[].fields[].selector` | string | yes | (0.11.0) CSS selector for this step's input field. |
| `change_config.lanes.a11y.auth.steps[].fields[].env` | string | yes, unless `code_source` is set | (0.11.0) Name of the environment variable holding this field's value. Never written into `CHANGE.md`. Mutually exclusive with `code_source`. |
| `change_config.lanes.a11y.auth.steps[].fields[].code_source.url` | string | yes, to use `code_source` | (0.11.0) An HTTP endpoint reachable from the browserless container on the run network, polled for this field's value inside the container at fill time, never read or logged on the host. |
| `change_config.lanes.a11y.auth.steps[].fields[].code_source.pattern` | string | no | (0.11.0) A regex applied to the endpoint's response body; the first capture group (or the whole match) becomes the field value. |
| `change_config.lanes.a11y.auth.steps[].fields[].code_source.timeout_ms` | integer | no (default 20000) | (0.11.0) How long to keep polling before failing this login attempt. |
| `change_config.lanes.a11y.auth.steps[].fields[].code_source.poll_interval_ms` | integer | no (default 1000) | (0.11.0) Delay between polling attempts. |
| `change_config.lanes.a11y.auth.steps[].submit_selector` | string | no (default `button[type="submit"]`) | (0.11.0) CSS selector for this step's submit control. |
| `change_config.lanes.a11y.auth.steps[].wait_for_selector` | string | no | (0.11.0) Selector to wait for after this step's submit. |
| `change_config.lanes.a11y.auth.steps[].timeout_ms` | integer | no (default 15000) | (0.11.0) Timeout for this step's navigation, field waits, and post-submit wait. |
| `change_config.lanes.zap.targets` | list of string | no (default the lane base url) | URLs in scope for the ZAP baseline. An entry may be relative (`/`, `/admin`), resolved against the lane base url exactly as `a11y.routes` and `browserless.routes` already resolve, or absolute. Omitted, the lane scans the lane base url itself. Prefer relative when `profiles` exist: an absolute literal is a single global value no profile can override, so it points every profile at the same host regardless of which one is active. A scope spanning two genuinely distinct services needs absolute urls; restate them per profile under `profiles.<profile>.lanes.zap.targets` below. |
| `change_config.lanes.zap.strict` | boolean | no (default false) | When true, any low-risk-or-above alert fails; when false, only high-risk fails. |
| `change_config.lanes.zap.auth` | map or null | no | Reserved for authenticated scans; the baseline runs unauthenticated. |
| `change_config.lanes.zap.mode` | string | no (default `baseline`) | (0.20.0) `baseline` (passive) or `full` (an active scan). Here, on the per-PR lane, only `baseline` is accepted; `full` is an error outside a schedule override (see `change_config.schedules` below). |
| `change_config.lanes.browserless.routes` | list of string or mapping | no (default `/`) | Routes to load at each viewport. A plain string is an unauthenticated route with no visual check. A mapping adds `path`, and optionally `auth` and `figma` below. |
| `change_config.lanes.browserless.routes[].path` | string | yes, on a mapping route | The route path (or absolute url) to load. |
| `change_config.lanes.browserless.routes[].auth` | boolean | no (default false) | Whether this route requires the session logged in via `lanes.browserless.auth` before it is checked. A route marked `auth: true` with no working `auth:` block is skipped with a named failing finding, never checked unauthenticated. |
| `change_config.lanes.browserless.routes[].figma.file_key` | string | yes, to enable the visual check on this route | The Figma file key (from the file's url) holding the reference frame. |
| `change_config.lanes.browserless.routes[].figma.node_id` | string | yes, to enable the visual check on this route | The Figma node id of the reference frame, fetched via the real `GET /v1/images/:file_key?ids=:node_id` REST API. |
| `change_config.lanes.browserless.routes[].figma.viewport` | string | no (default the first configured viewport) | Which viewport's screenshot this reference is diffed against (a Figma frame is normally authored for one breakpoint). |
| `change_config.lanes.browserless.routes[].wait_for` | string or mapping | no (default the lane's own `wait_for`) | (0.10.0) This route's own readiness contract, same shape as `lanes.<lane>.wait_for` above (a bare string is the selector), overriding the lane-wide one field by field. A route that means something specific by "ready" states it here rather than lengthening every other route's wait. |
| `change_config.lanes.browserless.routes[].states` | list of mapping | no | (0.32.0) Named UI states of this route whose layout stability is graded, at most 8. Each state is reached from a fresh load of the route, so states never depend on one another. Empty or absent means none. A malformed state is a failing `route states config` finding and the other states still run. |
| `change_config.lanes.browserless.routes[].states[].name` | string | yes | (0.32.0) The state's name: letters, digits, `_` and `-`, up to 48 characters, unique within the route. A duplicate is a config finding. |
| `change_config.lanes.browserless.routes[].states[].click` | plain CSS selector | one of click, ready | (0.32.0) Clicked to reach the state, once it is visible. |
| `change_config.lanes.browserless.routes[].states[].ready` | plain CSS selector | one of click, ready | (0.32.0) Waited for after the click; the state is settled once it is visible, fonts are ready and two frames have painted. |
| `change_config.lanes.browserless.routes[].states[].watch` | list of plain CSS selector | no | (0.32.0) At most 8 elements whose rect is read before and after the state. One that moved or resized past `tolerance_px`, or is missing, hidden (zero size) or outside the main document (iframe, shadow DOM) either time, fails. Rects are read once fonts are ready and two reads in a row agree. The page being wider than the viewport in the state also fails. |
| `change_config.lanes.browserless.routes[].states[].tolerance_px` | number | no (default 0) | (0.32.0) The largest change of any edge a watched element may have, 0 to 10000. |
| `change_config.lanes.browserless.routes[].states[].timeout_ms` | integer | no (default 5000, at most 15000) | (0.32.0) How long the click and ready selectors, and the font wait, may take. A state that times out fails as unreachable. All states of a route share a 40 second budget; later states fail once it is used up. Dialogs are dismissed. Storage and cookies are not cleared between states. |
| `change_config.lanes.browserless.cell_isolation` | boolean | no (default true) | (0.10.0) Whether each viewport-by-route cell gets its own browser context. Isolation is the default because a cell's verdict should depend on the cell, not on whichever cell ran before it and left a cookie, a scroll position, or a dismissed-banner flag behind. Set false only for a matrix whose routes are steps of one stateful flow, where carrying the session forward is the point; that restores the old shared-page behavior, including a single login for the whole run. |
| `change_config.lanes.browserless.locale` | string | no (default `en-US`) | (0.10.0) The locale pinned for every cell, as both the `Accept-Language` request header and what the page's own JS reads back from `navigator.language`. Pinned rather than inherited so a rendering does not depend on whichever machine ran the sweep. |
| `change_config.lanes.browserless.viewports[].name` | string | no | Viewport label (e.g. `mobile`). |
| `change_config.lanes.browserless.viewports[].width` | integer | no | Viewport width in pixels. |
| `change_config.lanes.browserless.viewports[].height` | integer | no | Viewport height in pixels. |
| `change_config.lanes.browserless.auth.login_url` | string | yes, to check any `auth: true` route (unless `auth.steps` is used instead) | Login page path (relative to the lane's base url) or absolute url. Shorthand for a single-form login; normalized internally into a one-step `auth.steps` list, so `auth.steps` and this shorthand are two ways to write the same thing, never both at once. |
| `change_config.lanes.browserless.auth.email_env` | string | yes, to check any `auth: true` route (shorthand form) | Name of the environment variable holding the real test login email/username. The value is never written into `CHANGE.md`. |
| `change_config.lanes.browserless.auth.password_env` | string | yes, to check any `auth: true` route (shorthand form) | Name of the environment variable holding the real test login password. The value is never written into `CHANGE.md`. |
| `change_config.lanes.browserless.auth.email_selector` | string | no (default `input[name="email"]`) | CSS selector for the email/username field (shorthand form). |
| `change_config.lanes.browserless.auth.password_selector` | string | no (default `input[type="password"]`) | CSS selector for the password field (shorthand form). |
| `change_config.lanes.browserless.auth.submit_selector` | string | no (default `button[type="submit"]`) | CSS selector for the login form's submit control (shorthand form). |
| `change_config.lanes.browserless.auth.wait_for_selector` | string | no | An optional selector to wait for after submit, confirming the post-login page rendered before any auth-required route is checked (shorthand form). |
| `change_config.lanes.browserless.auth.timeout_ms` | integer | no (default 15000) | Timeout for each login step (navigation, field wait, post-login wait) (shorthand form). |
| `change_config.lanes.browserless.auth.steps[].url` | string | yes, on the first step | Page to navigate to before filling this step's fields (relative to the lane's base url, or absolute). Only the first step normally needs one; later steps continue on whatever page the previous step's submit landed on (a second form rendered in place, e.g. an OTP prompt). |
| `change_config.lanes.browserless.auth.steps[].fields[].selector` | string | yes | CSS selector for this step's input field. |
| `change_config.lanes.browserless.auth.steps[].fields[].env` | string | yes, unless `code_source` is set | Name of the environment variable holding this field's value (a password, a test-mode static code). Never written into `CHANGE.md`. Mutually exclusive with `code_source`. |
| `change_config.lanes.browserless.auth.steps[].fields[].code_source.url` | string | yes, to use `code_source` | An HTTP endpoint reachable from the browserless container on the run network (e.g. a Mailpit/MailHog dev inbox API) polled for this field's value. Resolved live, inside the browserless container, at fill time: never read, stored, or logged on the host, since a real OTP is inherently one-time and out-of-band. |
| `change_config.lanes.browserless.auth.steps[].fields[].code_source.pattern` | string | no | A regex applied to the endpoint's response body; the first capture group (or the whole match) becomes the field value. Omit to use the trimmed response body verbatim. |
| `change_config.lanes.browserless.auth.steps[].fields[].code_source.timeout_ms` | integer | no (default 20000) | How long to keep polling the endpoint for a match before failing this login attempt. |
| `change_config.lanes.browserless.auth.steps[].fields[].code_source.poll_interval_ms` | integer | no (default 1000) | Delay between polling attempts. |
| `change_config.lanes.browserless.auth.steps[].submit_selector` | string | no (default `button[type="submit"]`) | CSS selector for this step's submit control. |
| `change_config.lanes.browserless.auth.steps[].wait_for_selector` | string | no | An optional selector to wait for after this step's submit, confirming the next page (or the next step's form) rendered before continuing. |
| `change_config.lanes.browserless.auth.steps[].timeout_ms` | integer | no (default 15000) | Timeout for this step's navigation, field waits, and post-submit wait. |
| `change_config.lanes.browserless.figma.token_env` | string | no (default `FIGMA_ACCESS_TOKEN`) | Name of the environment variable holding a real Figma personal access token. |
| `change_config.lanes.browserless.figma.max_diff_percent` | number | no (default 10) | Pixel-diff percentage above which a route's Figma alignment check fails; a nonzero diff at or below this still reports as a warn so a rerun after a fix shows the number moving toward zero. |

### Host-run steps: base-branch trust and declared environment (0.17.0)

`boot.up` and `boot.down` execute on the maintainer's host, so a pull request
that edits them could make the gate pass by doing nothing, or run anything
with every secret in the shell. Since 0.17.0 the base branch defines them:

- Trust. Each step is reduced to a digest of what it runs (`run`, `env`,
  `env_file`, `timeout_seconds`). The base branch is the repo's default branch
  (`origin/HEAD`, else `origin/main`), or the `change_policy.gate.trunk` that
  branch's own CHANGE.md names; it is fetched first and read with `git show`,
  never from the working tree. A step whose digest equals the base branch's
  runs. A step that differs, or is new, runs only after the maintainer's phone
  approves that exact definition for that exact commit. The agent starts it
  with `ruby ~/.claude/cf/bin/change_approve.rb <sha> --remote`, which needs no
  terminal, posts the console link, and records the passkey receipt once the
  phone approves (`approval_console.rb record <request_id>` resumes; run it as a background
  task so the session is woken on the decision). Without
  `--remote` it refuses without a real terminal. It applies to every pull
  request, the maintainer's own included.
  Until then the run refuses to boot, says why, and records a failing gate.
  If the base cannot be fetched the last fetched ref is used and the report
  says so; if no base ref resolves at all, every step is untrusted.
- Gate. The gate record's manifest carries `trust`: the base ref and sha and
  each executed step's digest and source (`base` or `approved`). The merge and
  tag guards recompute the digests at the commit and accept a pass only when
  every step matches the record and is either the base branch's or approved.
  A record written before 0.17.0 has no `trust` block and no longer satisfies
  the gate when the commit defines any boot step: re-run `change_run.rb all`.
- Environment. A step sees `PATH`, `HOME`, `DOCKER_HOST` and `TERM` (when
  set), `CF_CHANGE_RUN_ID`, `CF_CHANGE_TARGET_URL`, `CF_CHANGE_HEALTH_URL`, and
  the names `boot.env` declares, nothing else. Declared values are masked as
  `***NAME***` in captured output, reports and published media. Values shorter
  than 4 characters, and values a step transforms (base64, url-encoded) before
  printing, are not masked: do not echo secrets.
- Doctrine. A step that would start a project service as a host daemon (the
  `docker_doctrine_guard.rb` pattern list, for example `redis-server` or
  `brew services start postgresql`) is refused at config load, unless
  `CF_ALLOW_HOSTDAEMON=1` is set.
- cf:screenshot boots HEAD's definitions on both sides (the base side only
  changes the working directory), so the same verdict, for the HEAD sha,
  covers both.

#### Migrating from 0.16

boot.up and boot.down no longer inherit your shell environment. They see
PATH, HOME, DOCKER_HOST and TERM, the names listed in boot.env, and
CF_CHANGE_RUN_ID, CF_CHANGE_TARGET_URL, CF_CHANGE_HEALTH_URL. Keys in
boot.env_file are value sources only: list each one your boot needs under
boot.env. A missing name stops the run and names it. Changes to boot.up or
boot.down in a pull request need a one-time phone approval per commit:
ruby ~/.claude/cf/bin/change_approve.rb <sha> --remote.

```yaml
change_config:
  boot:
    up: "docker compose up -d --wait"
    down: "docker compose down -v"
    env: [DATABASE_URL, APP_SECRET]   # names only; values from ENV, then env_file
    env_file: .env.local              # a value source, nothing more
    timeout_seconds: 900              # optional; applies to up and to down
```

To check a boot before upgrading, run it as it will run:
`env -i PATH="$PATH" HOME="$HOME" TERM="$TERM" sh -c '<boot.up>'`. Whatever
it then fails to find belongs in `boot.env`.

### change_config.lanes.command (0.17.0): the project's own checks

Checks the built-in lanes cannot express (integration tests against a
throwaway database container, a containerized end-to-end suite, test-data
cleanup, a smoke test against a deployed environment) run as a sixth lane,
on the host, beside the five dockerized audit lanes. `change_run.rb all` runs
it with the rest, and `change_run.rb command` runs it alone. Each entry passes
or fails on its exit code; its masked output tail is in the report, its full
masked transcript and collected artifacts are in a Desktop folder beside the
report (`change-<run id>[-<app>][-<profile>]-command/`), and the result is part of the same gate
the merge and tag guards read.

Entries run in order, one at a time (they may share a database container),
from the repo root through `/bin/sh -c`, each in its own process group. They
are host-run steps under the same rules as boot (see "Host-run steps" above):
each runs only when its definition equals the base branch's or a human
approved it for the commit, as step `command:<name>`; an untrusted entry is a
failing finding with the refusal text and does not execute, while trusted
entries still run. Each sees only the minimal environment, the
`CF_CHANGE_*` values and the names its `env` declares (looked up in the
environment, then `boot.env_file`); a missing name is a failing finding
naming every missing variable. Declared values are masked in the finding, the
report section, the transcript, text artifacts (UTF-8, under 5 MB; binary
artifacts are copied unmasked and the report says so) and published media.

A command may start its own containers. Name or label them with
`CF_CHANGE_RUN_ID` (for example `cf-cmd-$CF_CHANGE_RUN_ID-db`) and clean
them up in the command itself: `change_run.rb sweep` reaps only
`cf-change-*` resources. A `run` string that would start a project service as
a host daemon is refused at config load unless `CF_ALLOW_HOSTDAEMON=1`. There
is no scheduled execution: commands run only as part of a cf:change run.

Lane-level `retries` is rejected (set it per entry), and so are `base_url`,
`wait_for`, `basic_auth`, `auth` and `targets`, which the lane never reads. A
profile may set only `profiles.<profile>.lanes.command.enabled`; select
entries per environment with each entry's own `profiles:` list. An entry with
`profiles` is skipped on an unprofiled run and under any other profile: a
skip is a passing finding whose detail starts with `skipped:`, so it never
fails a gate.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_config.lanes.command.commands[].name` | string | yes | (0.17.0) Unique id, `[a-z0-9][a-z0-9_-]{0,62}`. Names the finding, the transcript file and the trust step `command:<name>`. |
| `change_config.lanes.command.commands[].run` | string | yes | (0.17.0) The command, run through `/bin/sh -c` from the repo root. Exit 0 passes; anything else fails. |
| `change_config.lanes.command.commands[].env` | list of string | no (default none) | (0.17.0) Variable names the command may see beyond the minimal environment, each `[A-Z_][A-Z0-9_]*` and none of `PATH`, `HOME`, `DOCKER_HOST`, `TERM` or the `CF_CHANGE_*` names. |
| `change_config.lanes.command.commands[].timeout_seconds` | integer | yes | (0.17.0) 1 to 21600. On expiry the process group is killed (TERM, then KILL after 10s) and the entry fails, naming the timeout. |
| `change_config.lanes.command.commands[].artifacts` | list of string | no | (0.17.0) Repo-relative globs (no absolute path, no `..`) copied after the run, preserving their paths, into the Desktop folder and, when `contributors_team.platform` is set, the published bundle. A glob that matches nothing is a warning in the report, not a failure. |
| `change_config.lanes.command.commands[].profiles` | list of string | no | (0.17.0) Profile names (each defined under `profiles:`) the entry runs under. Omitted, it runs under every profile and on unprofiled runs. |
| `change_config.lanes.command.commands[].retries` | integer | no (default 0) | (0.17.0) 0 to 3 further attempts while the entry fails. A pass that needed one is recorded `flaky` with its attempt count. |
| `change_config.lanes.command.commands[].trust_paths` | list of string | no | (0.23.0) Repo-relative globs (no absolute path, no `..`), matched from the repo root, whose files fold into the entry's trust digest. Use it for files a script sources. Every repo file named in `run` is covered without it. A covered file that differs from the base branch, or exists on one side only, makes the entry a change that needs approval. Over 200 covered files or 5 MB, the entry cannot be verified and runs only once approved. A `run` that decides what runs only at run time (variable expansion, `$( )`, backticks, `~`, `PATH=`, `eval`, `sh -c`, a glob) cannot be verified without `trust_paths`: declare the files it runs here, or it runs only once approved. |

```yaml
change_config:
  profiles:
    staging: { boot: { up: "true", target_url: https://staging.example.test } }
  lanes:
    command:
      enabled: true
      commands:
        - name: integration
          run: "bin/itest"
          env: [DATABASE_URL]
          timeout_seconds: 900
          artifacts: ["tmp/itest/**/*.xml"]
          retries: 1
        - name: e2e
          run: "docker compose -p cf-cmd-$CF_CHANGE_RUN_ID -f e2e/compose.yml run --rm e2e"
          timeout_seconds: 1800
        - name: cleanup
          run: "bin/cleanup-test-data"
          timeout_seconds: 300
        - name: smoke
          run: "bin/smoke \"$CF_CHANGE_TARGET_URL\""
          timeout_seconds: 300
          profiles: [staging]
```

### change_config.lanes.testcases (0.10.0): committed regression cases

> **Deprecated (0.38.0): YAML suite files.** The `*.cf-testcases.yml` suite
> format, and the `suites`, `gate_tags`, `tags` and `personas` fields that drive
> it, are deprecated and will be removed in skills release 0.62.0
> (`ChangeSuite::REMOVAL_VERSION`). Doctor and the lane warn on every suite
> file. Move to `mode: playwright` with `cf:testcases migrate`, which converts
> each suite to Playwright specs and proves parity with base-versus-head runs.
> This is the first deliberate break of the promise that an older suite file
> always loads: from the removal release a suite file fails the lane with the
> migrate hint instead of loading.

The fifth lane runs test cases that live in the repo. A case is a suite id, a
tag list, a human-prose `acceptance` sentence, and an ordered list of
declarative steps (`goto`, `click`, `fill`, `expect_visible`, `expect_url`, and
the rest). Ruby compiles those steps into the browserless payload, so the same
case at the same commit gives the same verdict; nothing is generated at run
time. The lane shares the browserless container the other browser lanes already
use and adds no image.

Cases are never written in `CHANGE.md`. They live in sidecar suite files beside
the code they test (conventionally `<dir>/<name>.cf-testcases.yml`), referenced
here by glob, and carry their own schema, documented in
`skills/testcases/reference/suite-file-spec.md`. What belongs in this file is
only which suites this repo gates on and where they are pointed. A failing case
fails the lane, and therefore the merge and tag gates, exactly like every other
lane; `gate_tags` is the staged-adoption valve for a suite still being trusted.

(0.37.0) With `mode: playwright` the lane runs the project's own Playwright
suite instead: `npx playwright test --reporter=json` on host Node, with the
browser supplied by the pinned browserless container over CDP (the lane exports
`CF_BROWSER_WS` and `CF_BASE_URL`). Each test is one finding, titled by the test;
a dated `quarantine` annotation (`until=YYYY-MM-DD`) shields a flaky test until
that date; zero tests, all tests skipped, no passing test, an interrupted run
and a runner error each fail the lane. Chromium only: a selected Firefox or
WebKit project is rejected by name. The lane refuses to run unless `trust_paths`
covers the Playwright config and every selected spec. See
`skills/testcases/reference/playwright-mode.md`. `suites`, `gate_tags`, `tags`,
`personas` and the other suite-mode fields do not apply in this mode.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_config.lanes.testcases.suites` | list of string | yes, to run the lane | Repo-relative globs naming the suite files to load (e.g. `qa/*.cf-testcases.yml`). A glob matching no readable file is an error, not an empty run: a suite list that silently resolves to zero cases is how a gate stops checking anything without anyone noticing. |
| `change_config.lanes.testcases.tags` | list of string | no (default every case) | Runs only cases carrying at least one of these tags, for a repo that wants its smoke tag on every merge and its full suite elsewhere. |
| `change_config.lanes.testcases.gate_tags` | list of string | no (default every case gates) | The tags whose cases may fail the gate. Omitted, every case gates, which is the point of writing one down. Naming tags here reports the rest without failing the run, the escape valve for adopting a brand-new suite in stages. An entry no loaded case carries is an error, since it silently changes what gates. |
| `change_config.lanes.testcases.viewport.name` | string | no (default `desktop`) | Label for the viewport every case runs at. |
| `change_config.lanes.testcases.viewport.width` | integer | no (default 1440) | Viewport width in pixels. Pinned at device scale factor 1, so a screenshot does not depend on the host. |
| `change_config.lanes.testcases.viewport.height` | integer | no (default 900) | Viewport height in pixels. |
| `change_config.lanes.testcases.timeout_ms` | integer | no (default 15000) | Default per-step timeout. A step may override it with its own `timeout_ms`. |
| `change_config.lanes.testcases.launch_args` | list of string | no (default none) | (0.16.0) Extra Chromium flags for the browser every case runs in, passed to browserless as its `launch` args. Each entry must start with `--`. The motivating case: a step whose value comes from a `code_source` fetch runs inside the browser page, and Chromium's Local Network Access check blocks that page from fetching a private address such as `http://host.docker.internal:3925/otp` (`TypeError: Failed to fetch`); `["--disable-features=LocalNetworkAccessChecks"]` lifts it. Not profile-overridable. |
| `change_config.lanes.testcases.parallel` | integer | no (default 1) | (0.21.0) How many cases run at once. Each case runs in its own browserless call with its own budget (`cases[].timeout_ms` in the suite file, else derived from its steps, never below 115000 ms), so a long suite never shares one call's time limit. 1 runs serially; at most 10, the container's concurrency, so the pool never queues behind itself. A full container queue is retried with backoff and never counts as an attempt. Not profile-overridable. |
| `change_config.lanes.testcases.mode` | string | no (default `suite`) | (0.37.0) `suite` runs the YAML suite files named by `suites`; `playwright` runs the project's own Playwright suite. Any other value is a config error. Not profile-overridable. |
| `change_config.lanes.testcases.playwright.config` | string | no (default `playwright.config.ts`) | (0.37.0) Repo-relative path to the Playwright config, used with `mode: playwright`. An absolute path or one that leaves the repo is a config error. |
| `change_config.lanes.testcases.playwright.grep` | string | no (default every test) | (0.37.0) A tag expression passed to `--grep`, for example `@gate`. Selection is by tags only. An empty string is a config error. An empty selection fails the lane. |
| `change_config.lanes.testcases.trust_paths` | list of string | yes, with `mode: playwright` | (0.37.0) Repo-relative paths or globs (a directory, a file, or a `File.fnmatch` glob) that must cover the Playwright config and every selected spec. The lane refuses to run any Node when the config is uncovered, and refuses before the browser starts when a selected spec is outside it. |
| `change_config.lanes.testcases.auth.login_url` | string | yes, to run a case behind a login (unless `auth.steps` is used instead) | The same login-flow block `lanes.browserless.auth` defines, field for field, because a case behind a login has to get through the same login. Login page path (relative to the lane's base url) or absolute url. |
| `change_config.lanes.testcases.auth.email_env` | string | yes, to log in (shorthand form) | Name of the environment variable holding the real test login email/username. The value is never written into `CHANGE.md`. |
| `change_config.lanes.testcases.auth.password_env` | string | yes, to log in (shorthand form) | Name of the environment variable holding the real test login password. Never written into `CHANGE.md`. |
| `change_config.lanes.testcases.auth.email_selector` | string | no (default `input[name="email"]`) | CSS selector for the email/username field (shorthand form). |
| `change_config.lanes.testcases.auth.password_selector` | string | no (default `input[type="password"]`) | CSS selector for the password field (shorthand form). |
| `change_config.lanes.testcases.auth.submit_selector` | string | no (default `button[type="submit"]`) | CSS selector for the login form's submit control (shorthand form). |
| `change_config.lanes.testcases.auth.wait_for_selector` | string | no | Selector to wait for after submit, confirming the post-login page rendered before any case runs (shorthand form). |
| `change_config.lanes.testcases.auth.timeout_ms` | integer | no (default 15000) | Timeout for each login step (shorthand form). |
| `change_config.lanes.testcases.auth.steps[].url` | string | yes, on the first step | Page to navigate to before filling this step's fields, for a login needing more than one form (an OTP flow). |
| `change_config.lanes.testcases.auth.steps[].fields[].selector` | string | yes | CSS selector for this step's input field. |
| `change_config.lanes.testcases.auth.steps[].fields[].env` | string | yes, unless `code_source` is set | Name of the environment variable holding this field's value. Never written into `CHANGE.md`. Mutually exclusive with `code_source`. |
| `change_config.lanes.testcases.auth.steps[].fields[].code_source.url` | string | yes, to use `code_source` | An HTTP endpoint reachable from the browserless container on the run network, polled for this field's value inside the container at fill time, never read or logged on the host. |
| `change_config.lanes.testcases.auth.steps[].fields[].code_source.pattern` | string | no | A regex applied to the endpoint's response body; the first capture group (or the whole match) becomes the field value. |
| `change_config.lanes.testcases.auth.steps[].fields[].code_source.timeout_ms` | integer | no (default 20000) | How long to keep polling before failing this login attempt. |
| `change_config.lanes.testcases.auth.steps[].fields[].code_source.poll_interval_ms` | integer | no (default 1000) | Delay between polling attempts. |
| `change_config.lanes.testcases.auth.steps[].submit_selector` | string | no (default `button[type="submit"]`) | CSS selector for this step's submit control. |
| `change_config.lanes.testcases.auth.steps[].wait_for_selector` | string | no | Selector to wait for after this step's submit. |
| `change_config.lanes.testcases.auth.steps[].timeout_ms` | integer | no (default 15000) | Timeout for this step's navigation, field waits, and post-submit wait. |
| `change_config.lanes.testcases.auth.expired_when.selector` | string | no | (0.22.0) A CSS selector present and visible only when logged out. Once a step leaves it visible, the session has ended. Set this or `probe_url`, not both. |
| `change_config.lanes.testcases.auth.expired_when.probe_url` | string | no | (0.22.0) A path the lane GETs from the page after each step, with the session's cookies and redirects not followed. Set this or `selector`, not both. |
| `change_config.lanes.testcases.auth.expired_when.expect_status` | integer or list | yes with `probe_url` | (0.22.0) The status (or statuses) `probe_url` answers once the session is gone, for example 401, or 302 for a redirect to the login. Any listed 3xx matches any redirect. |
| `change_config.lanes.testcases.personas` | mapping | no (default none) | (0.22.0) Named logins, each the same block as `testcases.auth`, so a suite can run cases as more than one user. A case picks one with `persona: <name>` (suite_version 3). `testcases.auth` is the implicit `default` persona, used by a case that names none; `anonymous` never logs in. Both names are reserved here. Each persona used by the selected cases logs in once per run, and its cookies and localStorage are seeded into every case's fresh browser context, so the cases of one persona share a server-side session: a case that logs out or changes session state affects later cases. Mid-case session-end detection happens only for a persona that declares `expired_when`: when its probe fires, the persona logs in again once, however many cases saw it, and the case resumes; an interrupted mutating step fails the case `auth_interrupted` unless the case sets `safe_retry: true`. Without `expired_when` there is no detection, and a case whose session ended fails normally. A case that logs out on purpose sets `expects_logout: true`. Not profile-overridable. |
| `change_config.lanes.testcases.personas.<persona>.login_url` | string | no | (0.22.0) The same field as `testcases.auth.login_url`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.email_env` | string | no | (0.22.0) The same field as `testcases.auth.email_env`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.password_env` | string | no | (0.22.0) The same field as `testcases.auth.password_env`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.email_selector` | string | no | (0.22.0) The same field as `testcases.auth.email_selector`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.password_selector` | string | no | (0.22.0) The same field as `testcases.auth.password_selector`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.submit_selector` | string | no | (0.22.0) The same field as `testcases.auth.submit_selector`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.wait_for_selector` | string | no | (0.22.0) The same field as `testcases.auth.wait_for_selector`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.timeout_ms` | integer | no | (0.22.0) The same field as `testcases.auth.timeout_ms`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.steps[].url` | string | no | (0.22.0) The same field as `testcases.auth.steps[].url`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.steps[].fields[].selector` | string | no | (0.22.0) The same field as `testcases.auth.steps[].fields[].selector`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.steps[].fields[].env` | string | no | (0.22.0) The same field as `testcases.auth.steps[].fields[].env`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.steps[].fields[].code_source.url` | string | no | (0.22.0) The same field as `testcases.auth.steps[].fields[].code_source.url`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.steps[].fields[].code_source.pattern` | string | no | (0.22.0) The same field as `testcases.auth.steps[].fields[].code_source.pattern`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.steps[].fields[].code_source.timeout_ms` | integer | no | (0.22.0) The same field as `testcases.auth.steps[].fields[].code_source.timeout_ms`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.steps[].fields[].code_source.poll_interval_ms` | integer | no | (0.22.0) The same field as `testcases.auth.steps[].fields[].code_source.poll_interval_ms`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.steps[].submit_selector` | string | no | (0.22.0) The same field as `testcases.auth.steps[].submit_selector`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.steps[].wait_for_selector` | string | no | (0.22.0) The same field as `testcases.auth.steps[].wait_for_selector`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.steps[].timeout_ms` | integer | no | (0.22.0) The same field as `testcases.auth.steps[].timeout_ms`, for this persona's login. |
| `change_config.lanes.testcases.personas.<persona>.expired_when.selector` | string | no | (0.22.0) The same field as `testcases.auth.expired_when.selector`, for this persona. |
| `change_config.lanes.testcases.personas.<persona>.expired_when.probe_url` | string | no | (0.22.0) The same field as `testcases.auth.expired_when.probe_url`, for this persona. |
| `change_config.lanes.testcases.personas.<persona>.expired_when.expect_status` | integer or list | yes with `probe_url` | (0.22.0) The same field as `testcases.auth.expired_when.expect_status`, for this persona. |

`lanes.testcases.base_url`, `lanes.testcases.basic_auth.*`, `lanes.testcases.retries`
and `lanes.testcases.wait_for.*` are the generic `lanes.<lane>.*` fields above,
and mean here exactly what they mean everywhere else.

### design (0.13.0): per-project design governance

An optional `change_config.design` block. `tokens.css` stays the one design
source; everything else derives from it and is drift-checked against it. A
Figma file, named by URL, is read as evidence and written back to, never
treated as canon. `parity` records which areas must match Figma, which diverge
on purpose (with a reason), and which nobody has reviewed yet. `roast` and
`critic_rounds` tune the paid vision critic and the four background critics.
Precedence everywhere is an explicit CLI flag, then this block, then the
script default. A missing block means every default below. Unknown keys
anywhere under `design` are a config error, as is a `figma.url` that does not
parse as a Figma file URL, an `intentional` area with no `reason`, or a value
outside its range. Read by `scripts/design_config.rb` (`DesignConfig.load`).

```yaml
change_config:
  design:
    tokens: design/tokens.css
    tailwind: true
    figma:
      url: https://www.figma.com/design/AbCdEf123/Example-App?node-id=1-2
      variables_snapshot: design/figma-variables.json
      code_connect: false
    parity:
      default: unreviewed
      areas:
        - match: "/checkout"
          status: must_match
        - match: "Marketing*"
          status: intentional
          reason: "Marketing pages follow the campaign file, not the app system"
    roast:
      auto: true
      target: 8.5
      rounds: 4
      max_usd: 2.00
      model: null
      kind: explainer
      audience: "Internal engineers new to the release process"
    critic_rounds: 3
```

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_config.design.tokens` | string | no (default `design/tokens.css`) | Repo-relative path of the canonical `tokens.css`, the single design source every drift check compares against. |
| `change_config.design.tailwind` | boolean | no (default auto-detect) | Whether the drift check compiles the repo's Tailwind theme and compares its custom properties to the canonical tokens. Unset, the check runs when a Tailwind config is present. |
| `change_config.design.figma.url` | string | no | A literal Figma file URL (`/design/`, `/file/`, `/make/`, `/board/`, `/slides/`, optionally with `/branch/<key>` and `?node-id=`). Parsed for file key, node id, and branch key; an unparseable URL is a config error naming this field. Unset, every Figma step is skipped with one line in the report. |
| `change_config.design.figma.variables_snapshot` | string | no (default `design/figma-variables.json`) | Repo-relative path of the committed snapshot of the Figma file's variables, the Figma side of the token drift check. |
| `change_config.design.figma.code_connect` | boolean | no (default false) | Whether Code Connect mappings are proposed for a built app. Never used for prototype screens. |
| `change_config.design.parity.default` | string | no (default `unreviewed`) | The parity status of any area no `areas` entry matches: `must_match`, `intentional`, or `unreviewed`. |
| `change_config.design.parity.areas[].match` | string | yes, on each area | A route, component name, or area label, glob allowed (`Marketing*`). The first matching entry wins. |
| `change_config.design.parity.areas[].status` | string | yes, on each area | `must_match` (a Figma mismatch is a finding), `intentional` (a deliberate divergence, reported but not a finding), or `unreviewed`. |
| `change_config.design.parity.areas[].reason` | string | yes, when `status` is `intentional` | Why the area diverges from Figma on purpose. An `intentional` area without one is a config error. |
| `change_config.design.roast.auto` | boolean | no (default true) | Whether `cf:design`, `cf:prototype`, and `cf:walkthrough` run the paid vision roast without being asked by name, within `max_usd`. |
| `change_config.design.roast.target` | number | no (default 8.5) | The score out of 10 that stops the roast loop. Must be 0 to 10. |
| `change_config.design.roast.rounds` | integer | no (default 4) | The roast round cap. Must be at least 1. |
| `change_config.design.roast.max_usd` | number | no (default 2.00) | The spend ceiling for one roast run, in US dollars. Must be greater than 0. |
| `change_config.design.roast.model` | string or null | no (default null) | The critic model: an alias (`terra`, `sol`) or a full model ID. Null keeps `CF_ROAST_MODEL` or the per-kind default (Terra for text kinds, Sol for screenshots, walkthroughs, and video). |
| `change_config.design.roast.kind` | `explainer`, `promo`, `demo`, `email`, `doc`, `pr`, `post`, or null | no (default null) | Default artifact kind the roast judges against. A storyboard `review.kind` (video kinds only) overrides it; `--kind` overrides both. |
| `change_config.design.roast.audience` | string or null | no (default null) | Default audience the roast judges against, with the same precedence. The roast refuses to run when no source supplies an audience and a purpose. |
| `change_config.design.critic_rounds` | integer | no (default 3) | How many grilling rounds `cf:design` runs with its four background critics. Must be 1 to 5. |

#### design.targets (0.18.0): one design system per app

In a monorepo, each app with its own design system is a target. A target names
the live theme file, the directory of presentational components, and a kit
package (a private workspace package, scaffolded once and reused by every
prototype) that compiles CSS from the live theme and renders the named
components by server-side rendering against typed seed fixtures. Nothing is
copied out of the app, so a theme or component change shows up in the next
capture. A target may name a reference app whose routes are captured and
compared with prototype stills by the fidelity critic.

The flat keys above stay valid: with no `targets`, the block is shorthand for
one target named `default`, and every skill behaves as it did at 0.17.0.
Setting flat `tokens` or `tailwind` together with `targets` is a config error
naming both keys. The shared keys (`figma`, `parity`, `roast`,
`critic_rounds`) apply to every target. A target's `app` must be an entry of
`change_config.apps`; its `reference.auth` takes env var names only, never a
literal credential.

```yaml
change_config:
  design:
    default_target: portal
    targets:
      portal:
        app: portal
        source: tailwind
        theme: apps/portal/src/app/globals.css
        components: apps/portal/src/components/ui
        kit: packages/design-kit
        output: packages/design-kit/walkthroughs
        reference:
          base_url: https://staging.example.org
          routes:
            - path: /admin/analytics
              mask: ["[data-live-value]"]
          auth: browserless
```

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_config.design.default_target` | string | no (default the first target) | (0.18.0) The target a skill uses when none is named. Must name an entry of `targets`. Only valid with `targets`. |
| `change_config.design.targets.<target>.app` | string | no | (0.18.0) An entry of `change_config.apps` this target belongs to. Its `base_url` is the reference default, and its lane auth can be named by `reference.auth`. |
| `change_config.design.targets.<target>.source` | `tokens`, `tailwind`, or `css` | yes | (0.18.0) What kind of file `theme` is: a token CSS file, a Tailwind CSS entry, or plain CSS custom properties. |
| `change_config.design.targets.<target>.theme` | string | yes | (0.18.0) Repo-relative path of the app's full CSS entry, the live theme the kit compiles and the drift check compares against. |
| `change_config.design.targets.<target>.components` | string | no | (0.18.0) Repo-relative directory of the app's presentational components the kit renders. |
| `change_config.design.targets.<target>.kit` | string | no | (0.18.0) Repo-relative directory of the kit package (for example `packages/design-kit`). Unset, the target has no kit and prototypes fall back to the flat flow. |
| `change_config.design.targets.<target>.output` | string | no (default `walkthrough/<target>/`) | (0.18.0) Repo-relative directory prototypes and walkthroughs for this target are written under. |
| `change_config.design.targets.<target>.reference.base_url` | string | no (default the linked app's `base_url`) | (0.18.0) Where the reference app runs. |
| `change_config.design.targets.<target>.reference.routes[].path` | string | yes, on each route | (0.18.0) A path on the reference app to capture, starting with `/`. At least one route is required when `reference` is set. |
| `change_config.design.targets.<target>.reference.routes[].mask` | list of string | no | (0.18.0) CSS selectors masked before capture, for live data the critic should not judge. |
| `change_config.design.targets.<target>.reference.auth` | string or mapping | no | (0.18.0) Either the name of a login-driving lane (`browserless`, `a11y`, `testcases`) whose `auth` block the linked app defines (needs `app`), or a login-flow block of the `lanes.browserless.auth` shape. Every `*_env` and `env` value must be an env var name (`[A-Z_][A-Z0-9_]*`); a literal credential key is a config error. Sessions stay in memory. |

#### Migrating from 0.17

Nothing is required: 0.18.0 is additive, and a 0.17.0 `design` block reads
the same as before. To adopt targets in a monorepo, bump `spec_version`, move
a flat `tokens` or `tailwind` into a target entry (`source: tokens` with
`theme:` set to the old `tokens` path, or `source: tailwind` with `theme:` set
to the app's CSS entry), delete the flat key, and add `kit`, `components` and
`reference` as the app needs them. Keep `figma`, `parity`, `roast` and
`critic_rounds` where they are; they apply to every target.

### test_quality (0.39.0): paths a repo declares risky

An optional `change_config.test_quality` block. It is a declaration only and
report-only: tools read it to say which changed paths a repo marked risky (auth,
money, data migrations), and nothing blocks a push, a PR or a merge on it. A
`CHANGE.md` without the block behaves exactly as before. Unknown keys under it
are a config error.

```yaml
change_config:
  test_quality:
    risky_paths: ["apps/api/src/auth/**", "**/billing/**", "**/migrations/**"]
```

| Field | Type | Required | Meaning |
|---|---|---|---|
| `change_config.test_quality.risky_paths` | list of string | no (default empty) | Repo-relative globs, matched with `**` across directories. Each entry must be a non-empty string, not an absolute path, without a `..` segment and without a backslash. `test_signals.rb risk` lists the changed paths that match, including both sides of a rename. |

A pattern matches a path when it matches the path or any directory above it, so `src/auth`, `src/auth/` and `src/auth/**` all cover everything under `src/auth` and not `src/authz`. A leading `./` is ignored, `**` alone matches every path and dotfiles match. The tool reads the list at the base ref of the change.

### execution, outbound, trackers (0.19.0): phases run outside the harness

A plan phase can be executed by an agent outside the harness: the first
adapter kind, `github_issue`, opens a GitHub issue and hands it to a cloud
agent by adding a trigger label. `execution` wires the adapters, `outbound`
configures the one send path every outbound effect goes through
(`scripts/outbound.rb`), and `trackers` wires the issue tracker a
`change_policy.trackers` workflow talks to. Credentials never appear here:
`provider` names a provider enrolled with cf:enroll.

Placeholders: `<adapter>` is any name under `change_config.execution.adapters`;
`<channel>` is one of `github`, `slack`, `jira`; `<tracker>` is any name under
`change_config.trackers`.

Some limits are fixed by design and the schema rejects a looser value: every
written message must roast at 8 or more (`roast_target` from 8 to 10), at most
5 roast rounds, at most $2 of roast spend per plan run, and held messages
surface at least every 15 minutes.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_config.execution.ledger_dir` | string | no (default `plan`) | (0.19.0) Where the run's local ledgers (effects, holds, audit, friction) live: `plan` for the plan dir, or an absolute or `~` path. Never committed. |
| `change_config.execution.adapters.<adapter>.kind` | `github_issue` or `fixture` | yes | (0.19.0) The adapter implementation. `fixture` replays a recorded cassette and exists for tests. |
| `change_config.execution.adapters.<adapter>.repo` | string `owner/name` | yes for `github_issue` | (0.19.0) The GitHub repo the issues are opened in. |
| `change_config.execution.adapters.<adapter>.trigger_label` | string | yes for `github_issue` | (0.19.0) The label that wakes the agent. It is added last, only after every preparation step was sent. |
| `change_config.execution.adapters.<adapter>.label_after_create` | boolean | no (default true) | (0.19.0) Create the issue first, then add the trigger label in a second call. |
| `change_config.execution.adapters.<adapter>.bot_login` | string | yes for `github_issue` | (0.19.0) The agent's GitHub login, for example `some-bot[bot]`. Only its comments are read as agent events. |
| `change_config.execution.adapters.<adapter>.design_ref` | boolean | no (default false) | (0.19.0) Post a design-reference comment (stills, PDF pages) after the issue is created. |
| `change_config.execution.adapters.<adapter>.ask_markers` | list of string | no | (0.19.0) Text that marks an agent comment as a question. A comment matching no marker falls back to a cheap model classification charged to the run's spend cap. |
| `change_config.execution.adapters.<adapter>.failure_markers` | list of string | no | (0.19.0) Text that marks an agent comment as a failure (a refusal, blocked access, a failed stage). |
| `change_config.outbound.spend_usd_cap` | number | no (default 2.0) | (0.19.0) Roast and classification spend cap per plan run, in USD, above 0 and at most 2.0. Reaching it holds every pending roast-gated send. |
| `change_config.outbound.hold_flush_minutes` | integer | no (default 15) | (0.19.0) Held messages surface at the next phase boundary or after this many minutes, from 1 to 15. |
| `change_config.outbound.stale_hold_hours` | integer | no (default 24) | (0.19.0) A hold older than this fires a `stale_hold` watcher event. |
| `change_config.outbound.roast_target` | number | no (default 8) | (0.19.0; 0.27.0 lowered the floor from 9 to 8) Minimum roast score for a written message, from 8 to 10. There is no lower setting and no fallback when the roast cannot run: the message holds. |
| `change_config.outbound.roast_rounds` | integer | no (default 5) | (0.19.0; 0.27.0 raised the cap from 4 to 5) Roast rounds per message, from 1 to 5. Below target after the last round holds. Open P1s at the stop (the roast `followups` list) of a held message go through the local P1 pass, and the message is scanned again, never roasted again. |
| `change_config.outbound.templates` | list of `name@version` | no | (0.19.0) The fixed templates enabled for this repo (for example `pr_link@1`). Templates take typed values only, are not roasted, and are still scanned. |
| `change_config.outbound.channels.<channel>.deliver` | `send` or `draft` | no (default `send`) | (0.19.0) `draft` writes the message locally for a human to promote instead of sending it. |
| `change_config.outbound.channels.<channel>.provider` | string | no | (0.19.0) `slack` only. The enrolled provider whose token the channel uses. |
| `change_config.outbound.channels.<channel>.channel` | string | no | (0.19.0) `slack` only. A `#channel` name or a channel id. |
| `change_config.outbound.channels.<channel>.tracker` | string | no | (0.19.0) `jira` only. The `change_config.trackers` entry the channel writes to. |
| `change_config.trackers.<tracker>.kind` | `jira` | yes | (0.19.0) The tracker type. |
| `change_config.trackers.<tracker>.site` | string | yes | (0.19.0) Bare hostname of the tracker site, for example `example.atlassian.net`. |
| `change_config.trackers.<tracker>.provider` | string | yes | (0.19.0) The enrolled provider holding the tracker credential. |
| `change_config.trackers.<tracker>.project` | string | yes | (0.19.0) The project key, for example `PROJ`. Ticket keys in a plan must belong to it. |

### change_config.delivery (0.24.0): progressive delivery wiring

A flagged feature reaches production by walking named cohorts (an internal
group, a pilot list, hash buckets of tenants, then everyone) under absolute
guards. The consumer's own app worker runs the rollout controller; cf supplies
this contract, validates it (`scripts/change_delivery_schema.rb`, reported by
`doctor`), and never calls the production flags adapter with production
credentials. `change_config.delivery` is the wiring and
`change_policy.delivery` is the governance; they join by rollout name, and
both are read from the base branch at run time. Credentials appear only as an
enrolled provider name. Commands are argv arrays, run without a shell, with a
`timeout_s` from 1 to 3600 and `cwd: repo` (the default and the only value).

Placeholders: `<flags>`, `<metrics>`, `<cohort>`, `<verdict_source>` and
`<rollout>` are any name under that map, matching `[a-z0-9][a-z0-9_-]*`.

A rollout's `revision` and `stages` may live in a per-flag file instead
(`source: delivery/<flag>.yml`), which the cf:plan pacing interview writes.
That file holds `rollout` (this rollout's name), `revision` (an integer of at
least 1, raised on every edit), `stages` (same shape as below) and an optional
`pacing` (same shape as `change_policy.delivery.rollouts.<rollout>.pacing`).
With `source:` set, the file owns those keys: CHANGE.md setting `revision` or
`stages` on the rollout, or `pacing` on its policy, is an error. A rollout
whose content changed against base without a higher `revision` is rejected;
the controller stamps the revision and the rollout's sha256 digest on every
verdict and flags operation.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_config.delivery.flags.<flags>.kind` | `command` or `fixture` | yes | (0.24.0) The flags adapter. `command` speaks cf.flags/1: one JSON request on stdin, one JSON reply on stdout. `fixture` keeps state in a local file, for tests and dry runs. `doctor` warns when a rollout on profile `production` uses a fixture adapter. |
| `change_config.delivery.flags.<flags>.argv` | list of string | yes for `command` | (0.24.0) The adapter command as an argv array. |
| `change_config.delivery.flags.<flags>.cwd` | `repo` | no (default `repo`) | (0.24.0) Working directory: the repo checkout. |
| `change_config.delivery.flags.<flags>.timeout_s` | integer | yes for `command` | (0.24.0) Seconds before the adapter call is killed, 1 to 3600. |
| `change_config.delivery.flags.<flags>.environments.<profile>` | string | no | (0.24.0) The adapter's environment name for this profile, for example `production: production`. |
| `change_config.delivery.flags.<flags>.path` | string | yes for `fixture` | (0.24.0) The fixture adapter's state file. |
| `change_config.delivery.flags.<flags>.intents.kind` | `file_drop`, `command` or `fixture` | yes when `intents` is set | (0.24.0) The worker-owned queue triage writes signed flag intents to (`get`, `disable`, `reenable_internal`). The worker checks incident state, fencing and approvals before acting. |
| `change_config.delivery.flags.<flags>.intents.path` | string | yes for `file_drop` and `fixture` | (0.24.0) The queue directory or fixture file. |
| `change_config.delivery.flags.<flags>.intents.argv` | list of string | yes for `command` | (0.24.0) The queue command as an argv array. |
| `change_config.delivery.flags.<flags>.intents.cwd` | `repo` | no (default `repo`) | (0.24.0) Working directory for a `command` queue. |
| `change_config.delivery.flags.<flags>.intents.timeout_s` | integer | yes for `command` | (0.24.0) Seconds before a `command` queue call is killed, 1 to 3600. |
| `change_config.delivery.flags.<flags>.discover.argv` | list of string | yes when `discover` is set | (0.24.0) A command that prints, as JSON, the flag keys the code references at a ref. `require_rollout` diffs it between protected tags. Dynamically named flags are not detected. |
| `change_config.delivery.flags.<flags>.discover.cwd` | `repo` | no (default `repo`) | (0.24.0) Working directory for `discover`. |
| `change_config.delivery.flags.<flags>.discover.timeout_s` | integer | yes when `discover` is set | (0.24.0) Seconds before `discover` is killed, 1 to 3600. |
| `change_config.delivery.metrics.<metrics>.kind` | `signoz`, `prometheus`, `command` or `fixture` | yes | (0.24.0) Where guard telemetry comes from. |
| `change_config.delivery.metrics.<metrics>.url` | string | yes for `signoz` and `prometheus` | (0.24.0) The metrics endpoint. |
| `change_config.delivery.metrics.<metrics>.provider` | string | yes for `signoz` and `prometheus` | (0.24.0) The enrolled provider holding the metrics credential, never a value. |
| `change_config.delivery.metrics.<metrics>.service` | string | yes for `signoz` and `prometheus` | (0.24.0) The service whose spans are evaluated. |
| `change_config.delivery.metrics.<metrics>.flag_attribute` | string | yes for `signoz` and `prometheus` | (0.24.0) The span attribute carrying the evaluated flag, with `<key>` standing for the flag key. |
| `change_config.delivery.metrics.<metrics>.cohort_attribute` | string | no | (0.24.0) A span attribute carrying the cohort key (for example a `tenant_id`), for a per-cohort breakdown. |
| `change_config.delivery.metrics.<metrics>.error_source` | `unsampled` or `sampled` | no (default `sampled`) | (0.24.0) Error guards need complete capture. Only `unsampled` lets an error guard read `pass`; otherwise the verdict reports incomplete coverage and reads `unknown`. |
| `change_config.delivery.metrics.<metrics>.argv` | list of string | yes for `command` | (0.24.0) The metrics command as an argv array. |
| `change_config.delivery.metrics.<metrics>.cwd` | `repo` | no (default `repo`) | (0.24.0) Working directory for a `command` source. |
| `change_config.delivery.metrics.<metrics>.timeout_s` | integer | yes for `command` | (0.24.0) Seconds before the metrics command is killed, 1 to 3600. |
| `change_config.delivery.metrics.<metrics>.path` | string | yes for `fixture` | (0.24.0) The fixture telemetry file. |
| `change_config.delivery.cohorts.<cohort>.kind` | `adapter_selector`, `hash` or `all` | yes | (0.24.0) How the flags adapter resolves the cohort. The cohort named `everyone` must be kind `all`. |
| `change_config.delivery.cohorts.<cohort>.ids` | list of string | one of `ids` or `segment` for `adapter_selector` | (0.24.0) Explicit ids, for example tenant ids. |
| `change_config.delivery.cohorts.<cohort>.segment` | string | one of `ids` or `segment` for `adapter_selector` | (0.24.0) A segment the flags adapter already knows. |
| `change_config.delivery.cohorts.<cohort>.percent` | integer | yes for `hash` | (0.24.0) The stable hash bucket size, 1 to 99. |
| `change_config.delivery.cohorts.<cohort>.hash_key` | string | yes for `hash` | (0.24.0) The attribute hashed into buckets, for example `tenant_id`. |
| `change_config.delivery.verdict_sources.<verdict_source>.kind` | `file_drop`, `command` or `fixture` | yes | (0.24.0) Where the worker's cf.verdict/1 records and heartbeats reach cf. |
| `change_config.delivery.verdict_sources.<verdict_source>.path` | string | yes for `file_drop` and `fixture` | (0.24.0) The drop directory or fixture file. |
| `change_config.delivery.verdict_sources.<verdict_source>.argv` | list of string | yes for `command` | (0.24.0) The source command as an argv array. |
| `change_config.delivery.verdict_sources.<verdict_source>.cwd` | `repo` | no (default `repo`) | (0.24.0) Working directory for a `command` source. |
| `change_config.delivery.verdict_sources.<verdict_source>.timeout_s` | integer | yes for `command` | (0.24.0) Seconds before the source command is killed, 1 to 3600. |
| `change_config.delivery.rollouts.<rollout>.owner` | string | yes | (0.24.0) The rollout's named owner, a role or handle. A rollout without one fails. |
| `change_config.delivery.rollouts.<rollout>.flag` | string | yes | (0.24.0) The flag key in the flags adapter. |
| `change_config.delivery.rollouts.<rollout>.flags` | string | yes | (0.24.0) The `delivery.flags` adapter this rollout uses. |
| `change_config.delivery.rollouts.<rollout>.metrics` | string | yes | (0.24.0) The `delivery.metrics` source its guards read. |
| `change_config.delivery.rollouts.<rollout>.profile` | string | yes | (0.24.0) The deploy profile the rollout runs in, mapped to an adapter environment by `flags.<flags>.environments`. |
| `change_config.delivery.rollouts.<rollout>.source` | string | no | (0.24.0) A per-flag file under `delivery/`, ending in `.yml` or `.yaml`, that owns `revision`, `stages` and `pacing`. |
| `change_config.delivery.rollouts.<rollout>.revision` | integer | no (default 1; yes in a per-flag file) | (0.24.0) The rollout revision, at least 1. It must rise whenever the rollout changes; a verdict stamped with any other revision is ignored. |
| `change_config.delivery.rollouts.<rollout>.stages[].cohort` | string | yes | (0.24.0) The cohort this stage enables, in order. Unknown cohorts fail. The last stage must be `everyone`. |
| `change_config.delivery.rollouts.<rollout>.stages[].dwell_minutes` | integer | no (default 0) | (0.24.0) Minutes the stage holds before it may advance, counted from stage entry. An `unknown` verdict pauses the clock. |
| `change_config.delivery.rollouts.<rollout>.stages[].min_requests` | integer | no (default 0) | (0.24.0) Flagged requests the stage must see before it may advance. Zero traffic reads `unknown`, never `pass`. |
| `change_config.delivery.rollouts.<rollout>.stages[].advance` | `auto` or `manual` | no (default the rollout's pacing) | (0.24.0) Overrides the rollout's `pacing.advance` for this stage. `auto` is rejected on a money-affecting rollout. |

Example (inline form; with `source:` the stages move to the per-flag file):

```yaml
change_config:
  delivery:
    flags:
      main: { kind: command, argv: [pnpm, app, flags], cwd: repo, timeout_s: 30,
              environments: { staging: staging, production: production } }
    metrics:
      otel: { kind: signoz, url: https://signoz.example.internal, provider: signoz_prod,
              service: api, flag_attribute: "app.flag.<key>", error_source: unsampled }
    cohorts:
      internal: { kind: adapter_selector, segment: staff_and_test }
      pilot:    { kind: adapter_selector, ids: [t_101, t_102] }
      hash25:   { kind: hash, percent: 25, hash_key: tenant_id }
      everyone: { kind: all }
    rollouts:
      new-checkout:
        owner: "@maintainer"
        flag: new_checkout
        flags: main
        metrics: otel
        profile: production
        revision: 1
        stages:
          - { cohort: internal, dwell_minutes: 60, min_requests: 20 }
          - { cohort: pilot, dwell_minutes: 1440, advance: manual }
          - { cohort: hash25, dwell_minutes: 1440 }
          - { cohort: everyone }
```

### change_config.profiles (0.2.0): multiple deploy targets, one audit shape

A repo with more than one deployable target (a local Docker stack, a real
staging deployment, a real production deployment) declares each as a named
profile under `change_config.profiles` instead of a second, parallel
`CHANGE.<env>.md` file. A profile deep-merges its own values over the base
`change_config` above; anything it does not set is inherited unchanged. This
keeps one documented audit surface (the same lane routes, thresholds, and
viewports) across every environment, and lets a profile state only what
actually differs: how to reach that target and which lane base URLs point at
it. `ruby ~/.claude/cf/bin/change_run.rb all --profile staging` runs the
`staging` profile; omitting `--profile` uses `change_config.default_profile`
when set, or the bare `change_config` fields when there is no `profiles` block
at all. A `profiles` block with no `--profile` flag and no `default_profile`
is a setup error, not a silent default, since running the wrong environment's
audit against the wrong target is worse than refusing to guess.

A profile may set only `project`, `boot.*`, and a lane's `enabled`/`base_url`/
`basic_auth`; setting anything else (a lane's `routes`, `thresholds`,
`viewports`, or any other lane field) is rejected. This is the deliberate
scope limit that keeps `profiles.<profile>.*` a small, fully documented
mirror of the base config's own mechanical fields rather than a second copy
of the whole schema: a profile changes *where* the same audit runs, never
*what* it audits. `zap.targets` (0.4.0), `browserless.auth` (0.8.0) and
`testcases.auth` (0.10.0) and `a11y.auth` (0.11.0) are the exceptions a profile may also set, and all are consistent with the
rule rather than a break from it: a target list and a login url with its
credential env vars are a *where* (how the same audit reaches a different
environment), not a *what*, the same reason `base_url` is already
overridable. The `auth` block is rejected on any lane that does not drive a login
(`k6`, `zap`), since only a lane that runs the flow reads it (see `change_config.lanes.zap.auth` above, a separate,
unrelated reserved field); a profile override deep-merges over the base
`auth` block field by field, so restating only `timeout_ms` leaves
`login_url` and the rest inherited rather than dropped.

**Adopting profiles without breaking the bare merge gate.** The moment a
`profiles` block is non-empty, a bare `change_run.rb all` (the invocation
`cf:drive`'s local-stack lane and the merge hook's own gate both run) has no
profile to resolve and raises, per the setup-error rule above. Give it one:
add an empty (or near-empty) profile for whatever the bare config already is
(conventionally named `local`) and set `default_profile: local`. A bare run
then resolves to `local`, which changes nothing about what it audits since
its overrides are empty; only naming it makes it addressable. See the
worked example below.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_config.default_profile` | string | no | The profile `--profile` falls back to when omitted. Required (as an explicit `--profile` flag, if not set here) whenever `profiles` is non-empty. |
| `change_config.profiles.<profile>.project` | string | no | Overrides `change_config.project` for this profile. |
| `change_config.profiles.<profile>.boot.up` | string | no | Overrides `change_config.boot.up`. A real, already-running deployment (staging, production) typically sets this to `"true"`, a no-op, since there is nothing to boot; the `health` check below is what actually confirms the target is reachable. |
| `change_config.profiles.<profile>.boot.down` | string | no | Overrides `change_config.boot.down`. |
| `change_config.profiles.<profile>.boot.network` | string | no | Overrides `change_config.boot.network`. |
| `change_config.profiles.<profile>.boot.target_url` | string | no | Overrides `change_config.boot.target_url`. |
| `change_config.profiles.<profile>.boot.health.url` | string | no | Overrides `change_config.boot.health.url`. |
| `change_config.profiles.<profile>.boot.health.expect_status` | integer | no | Overrides `change_config.boot.health.expect_status`. |
| `change_config.profiles.<profile>.boot.health.timeout_seconds` | integer | no | Overrides `change_config.boot.health.timeout_seconds`. |
| `change_config.profiles.<profile>.boot.env_file` | string or list of string | no | Overrides `change_config.boot.env_file`. |
| `change_config.profiles.<profile>.boot.env` | list of string | no | (0.17.0) Overrides `change_config.boot.env`. An overridden step is compared against the base branch under the same profile. |
| `change_config.profiles.<profile>.boot.timeout_seconds` | integer | no | (0.17.0) Overrides `change_config.boot.timeout_seconds`. |
| `change_config.profiles.<profile>.boot.add_hosts` | list of string | no | (0.15.0) Overrides `change_config.boot.add_hosts`. |
| `change_config.profiles.<profile>.boot.ignore_https_errors` | boolean | no | (0.15.0) Overrides `change_config.boot.ignore_https_errors`. |
| `change_config.profiles.<profile>.allow_active_scan` | boolean | no (default false) | (0.20.0) Opts this profile in as an active-scan target. Every schedule whose `zap.mode` is `full` and whose `profile` is this one is refused unless it is `true`. Never merged into the resolved config; `doctor` lists every url an active scan would hit. |
| `change_config.profiles.<profile>.lanes.<lane>.enabled` | boolean | no | Overrides whether `<lane>` runs under this profile (e.g. skip `zap` locally, require it in staging). |
| `change_config.profiles.<profile>.lanes.<lane>.base_url` | string | no | Overrides `<lane>`'s base URL for this profile. The lane's other fields (`routes`, `thresholds`, `viewports`, ...) are always inherited from the base `change_config.lanes.<lane>` block; a profile cannot set them. |
| `change_config.profiles.<profile>.lanes.<lane>.basic_auth.username_env` | string | no | (0.3.0) Overrides `<lane>`'s Basic Auth username env var name for this profile, e.g. when staging sits behind a Basic Auth wall but local dev does not. |
| `change_config.profiles.<profile>.lanes.<lane>.basic_auth.password_env` | string | no | (0.3.0) Overrides `<lane>`'s Basic Auth password env var name for this profile. |
| `change_config.profiles.<profile>.lanes.zap.targets` | list of string | no | (0.4.0) Overrides the ZAP scope for this profile. The one lane field other than `enabled`/`base_url`/`basic_auth` a profile may set, for a scope spanning two genuinely distinct services that a relative-path `targets` entry cannot express. Rejected on every other lane; only zap reads it. |
| `change_config.profiles.<profile>.lanes.browserless.auth.login_url` | string | no | (0.8.0) Overrides `browserless.auth.login_url` for this profile, e.g. when staging's login lives at a different path than local dev's. Rejected on every other lane; only browserless reads `auth`. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.browserless.auth.email_env` | string | no | (0.8.0) Overrides `browserless.auth.email_env` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.password_env` | string | no | (0.8.0) Overrides `browserless.auth.password_env` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.email_selector` | string | no | (0.8.0) Overrides `browserless.auth.email_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.password_selector` | string | no | (0.8.0) Overrides `browserless.auth.password_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.submit_selector` | string | no | (0.8.0) Overrides `browserless.auth.submit_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.wait_for_selector` | string | no | (0.8.0) Overrides `browserless.auth.wait_for_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.timeout_ms` | integer | no | (0.8.0) Overrides `browserless.auth.timeout_ms` for this profile, e.g. a slower staging login. |
| `change_config.profiles.<profile>.lanes.browserless.auth.steps[].url` | string | no | (0.8.0) Overrides `browserless.auth.steps[].url` for this profile (multi-step login). |
| `change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].selector` | string | no | (0.8.0) Overrides `browserless.auth.steps[].fields[].selector` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].env` | string | no | (0.8.0) Overrides `browserless.auth.steps[].fields[].env` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].code_source.url` | string | no | (0.8.0) Overrides `browserless.auth.steps[].fields[].code_source.url` for this profile (e.g. a different Mailpit/MailHog host per environment). |
| `change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].code_source.pattern` | string | no | (0.8.0) Overrides `browserless.auth.steps[].fields[].code_source.pattern` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].code_source.timeout_ms` | integer | no | (0.8.0) Overrides `browserless.auth.steps[].fields[].code_source.timeout_ms` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].code_source.poll_interval_ms` | integer | no | (0.8.0) Overrides `browserless.auth.steps[].fields[].code_source.poll_interval_ms` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.steps[].submit_selector` | string | no | (0.8.0) Overrides `browserless.auth.steps[].submit_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.steps[].wait_for_selector` | string | no | (0.8.0) Overrides `browserless.auth.steps[].wait_for_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.browserless.auth.steps[].timeout_ms` | integer | no | (0.8.0) Overrides `browserless.auth.steps[].timeout_ms` for this profile. |
| `change_config.profiles.<profile>.lanes.a11y.auth.login_url` | string | no | (0.11.0) Overrides `a11y.auth.login_url` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.email_env` | string | no | (0.11.0) Overrides `a11y.auth.email_env` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.password_env` | string | no | (0.11.0) Overrides `a11y.auth.password_env` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.email_selector` | string | no | (0.11.0) Overrides `a11y.auth.email_selector` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.password_selector` | string | no | (0.11.0) Overrides `a11y.auth.password_selector` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.submit_selector` | string | no | (0.11.0) Overrides `a11y.auth.submit_selector` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.wait_for_selector` | string | no | (0.11.0) Overrides `a11y.auth.wait_for_selector` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.timeout_ms` | integer | no | (0.11.0) Overrides `a11y.auth.timeout_ms` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.steps[].url` | string | no | (0.11.0) Overrides `a11y.auth.steps[].url` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].selector` | string | no | (0.11.0) Overrides `a11y.auth.steps[].fields[].selector` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].env` | string | no | (0.11.0) Overrides `a11y.auth.steps[].fields[].env` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].code_source.url` | string | no | (0.11.0) Overrides `a11y.auth.steps[].fields[].code_source.url` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].code_source.pattern` | string | no | (0.11.0) Overrides `a11y.auth.steps[].fields[].code_source.pattern` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].code_source.timeout_ms` | integer | no | (0.11.0) Overrides `a11y.auth.steps[].fields[].code_source.timeout_ms` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].code_source.poll_interval_ms` | integer | no | (0.11.0) Overrides `a11y.auth.steps[].fields[].code_source.poll_interval_ms` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.steps[].submit_selector` | string | no | (0.11.0) Overrides `a11y.auth.steps[].submit_selector` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.steps[].wait_for_selector` | string | no | (0.11.0) Overrides `a11y.auth.steps[].wait_for_selector` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.a11y.auth.steps[].timeout_ms` | integer | no | (0.11.0) Overrides `a11y.auth.steps[].timeout_ms` for this profile. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.testcases.auth.login_url` | string | no | (0.10.0) Overrides `testcases.auth.login_url` for this profile, e.g. when staging's login lives at a different path than local dev's. Deep-merges over the base `auth` block field by field. |
| `change_config.profiles.<profile>.lanes.testcases.auth.email_env` | string | no | (0.10.0) Overrides `testcases.auth.email_env` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.password_env` | string | no | (0.10.0) Overrides `testcases.auth.password_env` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.email_selector` | string | no | (0.10.0) Overrides `testcases.auth.email_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.password_selector` | string | no | (0.10.0) Overrides `testcases.auth.password_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.submit_selector` | string | no | (0.10.0) Overrides `testcases.auth.submit_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.wait_for_selector` | string | no | (0.10.0) Overrides `testcases.auth.wait_for_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.timeout_ms` | integer | no | (0.10.0) Overrides `testcases.auth.timeout_ms` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.steps[].url` | string | no | (0.10.0) Overrides `testcases.auth.steps[].url` for this profile (multi-step login). |
| `change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].selector` | string | no | (0.10.0) Overrides `testcases.auth.steps[].fields[].selector` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].env` | string | no | (0.10.0) Overrides `testcases.auth.steps[].fields[].env` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].code_source.url` | string | no | (0.10.0) Overrides `testcases.auth.steps[].fields[].code_source.url` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].code_source.pattern` | string | no | (0.10.0) Overrides `testcases.auth.steps[].fields[].code_source.pattern` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].code_source.timeout_ms` | integer | no | (0.10.0) Overrides `testcases.auth.steps[].fields[].code_source.timeout_ms` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].code_source.poll_interval_ms` | integer | no | (0.10.0) Overrides `testcases.auth.steps[].fields[].code_source.poll_interval_ms` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.steps[].submit_selector` | string | no | (0.10.0) Overrides `testcases.auth.steps[].submit_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.steps[].wait_for_selector` | string | no | (0.10.0) Overrides `testcases.auth.steps[].wait_for_selector` for this profile. |
| `change_config.profiles.<profile>.lanes.testcases.auth.steps[].timeout_ms` | integer | no | (0.10.0) Overrides `testcases.auth.steps[].timeout_ms` for this profile. |

### change_config.schedules (0.20.0): lanes on a clock

A named schedule runs some lanes against one profile on a cron, separate from
the per-PR sweep, so a heavy check (an active ZAP scan, a long k6 soak) can run
on a rhythm without slowing every merge. Absent, nothing changes. A schedule
takes `cron`, `profile`, `runner` and `lanes`, plus a per-lane override keyed
by lane name that accepts that lane's own `change_config.lanes.<lane>` fields
(other than `enabled`) and `zap.mode`. `doctor` prints each schedule and every
url an active scan would hit.

| Field | Type | Required | Description |
|---|---|---|---|
| `change_config.schedules.<schedule>.cron` | string | yes | (0.20.0) Five-field cron (minute, hour, day of month, month, day of week), interpreted in UTC. Each field takes `*`, numbers, ranges, steps and comma lists in range; no `@reboot`, no seconds field. The name matches `[a-z0-9][a-z0-9-]{0,40}`. |
| `change_config.schedules.<schedule>.profile` | string | yes | (0.20.0) The `change_config.profiles` entry this schedule runs against. |
| `change_config.schedules.<schedule>.runner` | string | yes | (0.20.0) `actions` (a generated scheduled GitHub Actions workflow) or `local` (the machine's native scheduler). |
| `change_config.schedules.<schedule>.lanes` | list of string | yes | (0.20.0) A non-empty subset of the lanes, never `command` (the command lane has no scheduled execution). |
| `change_config.schedules.<schedule>.zap.mode` | string | no (default `baseline`) | (0.20.0) `full` runs an active scan, accepted only when the schedule's profile sets `allow_active_scan: true`. |
| `change_config.schedules.<schedule>.k6.script` | string | no | (0.20.0) A repo-relative k6 script for this schedule, such as a soak test, in place of `lanes.k6.script`. |

### change_config.apps (0.4.0): multiple apps, one governance policy

`change_config.profiles` covers one app with several deploy targets: it
changes *where* the same audit runs, never *what* it audits, and rejects a
profile lane override that tries to set anything else. That limit is
deliberate and stays in force. It is also exactly why a second, genuinely
different app in the same repo (a multi-route authenticated Next.js portal
and a single-route unauthenticated static site) cannot be expressed as a
profile: they differ in *what* is audited, not in *where*.

`change_config.apps` is the missing axis: one repo, several apps, one
governance policy. `change_policy` stays repo-wide, unchanged; only
`change_config` becomes a registry when a repo has more than one app to sweep.
The registry holds at most 200 apps: step trust refuses to read a commit that
registers more, so no recorded pass counts for it.

```
CHANGE.md                  repo-wide: change_policy + a registry of apps + prose FAQ
apps/<x>/CHANGE.app.yml    one app's change_config (boot + lanes + its own profiles)
```

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_config.apps.<app>.config` | string | yes, on each entry | Repo-relative path to that app's config file (conventionally `<app-dir>/CHANGE.app.yml`). The file's only accepted top-level key is `change_config:`; a `change_policy:` block there is rejected at load, since governance is repo-wide and lives only in the root `CHANGE.md`. An app file's `change_config:` accepts every field in the tables above except `change_config.apps.*` itself (no nesting: a flat, one-level registry). |
| `change_config.apps.<app>.path` | string | no (default the config file's directory) | Repo-relative directory this app owns. Reported by `doctor`. Does **not** affect path resolution: an app config's repo-relative paths (a k6 `script`) and its `boot` commands always resolve against the repo root, the directory holding the root `CHANGE.md`, never the app file's own directory. |
| `change_config.apps.<app>.description` | string | no | One line naming what this app is, surfaced by `doctor` and in the sweep roll-up report. |
| `change_config.apps.<app>.enabled` | boolean | no (default true) | Whether this app participates in a bare sweep and in the default merge-gate requirement. `false` parks an app (a work-in-progress config) without deleting its registration or silently shrinking the gate. |

**No `apps:` key means nothing changes.** A `CHANGE.md` with no
`change_config.apps` parses, runs, reports, and gates exactly as it did
before this section existed: single-app mode is a registry of exactly one
entry, the root file itself.

**The root cannot be both registry and app.** Once `change_config.apps` is
present, the root `change_config` may not also declare its own
`boot`/`lanes`/`profiles`/`default_profile`; that combination is a load
error naming both keys. A root that is simultaneously a registry and an app
makes `--app` meaningless for that one app and makes
`change_policy.promotion.<ref>.profile` ambiguous about whose profile is
meant. Adopting the monorepo shape is a verbatim cut-and-paste of the
existing block into one app file, for example `apps/<name>/CHANGE.app.yml`.

**Shared-compose monorepo trap.** In a monorepo where several apps are
services of one shared `docker-compose.yml`, a naive `boot.down: docker
compose down` in one app's config tears down every sibling app's containers
too. State the rule in each app's `boot`: an app's `boot.up` should be an
idempotent "already running?" guard (e.g. `docker compose ps <service>
--status running --format '{{.Names}}' | grep -q <container>`) and its
`boot.down` should be `"true"`, with the stack's actual lifecycle owned
outside the sweep.

**Invocations:**

```
change_run.rb all                              # sweep every enabled app
change_run.rb all --app scattergram             # one app
change_run.rb all --app portal --app scattergram
change_run.rb all --profile staging             # every app, each against its own staging target
change_run.rb a11y --app scattergram            # one lane, one app
change_config.rb doctor                         # validates the root registry and every app file
```

A bare `change_run.rb all` sweeps every registered, enabled app, in registry
order, and passes only if all of them pass: this preserves what a bare
comprehensive run has always meant to the merge gate, "this repo is
releasable," rather than "one arbitrary app is." `--app NAME` (repeatable)
narrows the sweep; an unknown name is a setup error listing the registered
apps. `--profile` composes with `--app` exactly as it always has, a per-app
deploy-target selector resolved independently for each app in the sweep: an
app with no `profiles:` block ignores `--profile` entirely, and an app whose
`profiles:` block does not define the requested name is a setup error named
per app.

**Not a diff-derived set, on purpose.** The required app set for a merge
gate (`change_policy.promotion.<ref>.apps`, or every registered enabled
app when omitted) is never computed from which files a PR touched. The merge
guard is a fail-open advisory hook by design: any check it cannot determine
fails open rather than blocking a merge on a false positive. Computing an
"affected apps" set needs a trustworthy merge-base diff and a path-to-app
mapping, either of which can be indeterminate, and an indeterminate case
would fail open and silently shrink the required set. A gate whose
strictness depends on a diff computation that can fail open is not a gate.
State which apps a branch actually requires as a reviewable governance
decision in the file a human reads, not as a side effect of a diff.

**Example: a two-app monorepo.**

```yaml
---
spec_version: "0.4.0"
change_config:
  project: my-repo
  apps:
    portal:
      config: apps/portal/CHANGE.app.yml
      path: apps/portal
      description: Authenticated multi-route app
    marketing:
      config: apps/marketing/CHANGE.app.yml
      path: apps/marketing
      description: Static, unauthenticated single-route site
change_policy:
  promotion:
    staging:
      require_change_pass: true
      apps: [portal]           # optional; omit to require every registered app
    production:
      require_change_pass: true
---

# Change management for my-repo
...prose FAQ, with a per-app section...
```

```yaml
# apps/portal/CHANGE.app.yml
# change_policy: is rejected here; governance is repo-wide, in the root
# CHANGE.md. Repo-relative paths and boot commands below resolve against the
# repo root, not this file's directory.
change_config:
  project: my-repo-portal
  boot:
    up: docker compose ps portal --status running --format '{{.Names}}' | grep -q my-repo-portal
    down: "true"
    target_url: http://my-repo-portal:3000
    health: { url: http://localhost:3000/health }
  lanes:
    a11y: { routes: ["/login", "/dashboard"] }
```

### change_policy tag rules (0.9.0): trunk with environment tags

`change_config.profiles` and `change_config.apps` answer *where* an audit runs
and *what* it audits. Tag rules answer a third, orthogonal question: *when* the
gate is demanded.

Many repos have one trunk, `main`, and mark releases with tags
(`staging/v1.4.0`, `production/v1.4.0`) rather than long-lived environment
branches. In that topology the release event is the tag push, not a PR merge,
so a branch-only `change_policy` governs the merge to `main` and nothing about
the actual release. A tag rule closes that gap.

**The `tag:` prefix.** Tag rules live inside the same `promotion:` map as
branch rules, under a `tag:`-prefixed key (`tag:staging/v*`), not in a separate
block. A git refname cannot contain `:` (`git check-ref-format` rejects it), so
the prefix is provably unambiguous against every legal branch name. `branch:
<name>` is accepted as an explicit synonym for an unprefixed key; nothing
requires it, it exists for a repo that wants symmetry. Every field a branch
rule already carries (`require_change_pass`, `profile`, `apps`,
`review_required`, `ci_gate`, `ci_skippable`) means exactly the same thing on a
tag rule; promoting to staging is one concept, branch topology expresses it as
a merge, tag topology as a tag push.

**Glob semantics.** `File.fnmatch(pattern, tag, File::FNM_PATHNAME)`. A `*`
does not cross a `/`, so `tag:staging/v*` matches `staging/v1.4.0` and not
`staging/hotfix/v1.4.0`; `**` crosses segments. `v*-staging` and
`release/staging/*` work with no special casing, which is what repo-varying
tag conventions need.

**Overlapping patterns.** When more than one tag rule matches a tag, every
matching rule must be satisfied; no specificity ranking is invented, since a
rule an author wrote and that matches the tag cannot be silently outranked.
`change_config.rb doctor` warns when two tag patterns can match the same tag,
so the author sees the union before it surprises them at push time.

**`profile:` and `apps:` compose unchanged.** A tag rule's `profile:` selects a
`change_config.profiles` entry exactly as a branch rule's does; its `apps:`
list restricts which `change_config.apps` entries gate it exactly as a branch
rule's does. Neither is reinvented for tags.

**`require_trunk_ancestor` and `require_prior_tag`.** Branch topology encodes
promotion order and provenance in the graph itself: you cannot merge to
`production` except from `staging`. Tag topology loses both unless stated.
`require_trunk_ancestor: main` requires the tagged commit to be an ancestor of
(or equal to) the named branch, stopping a production tag being cut on an
unmerged feature branch. `require_prior_tag: "staging/v*"` requires some
already-published tag matching the glob to point at the same commit: the
trunk-topology equivalent of "production only from staging". Both are stated
as governance in the file a human reads, never derived from a diff or a graph
walk, and both are ignored (and flagged by `doctor`) on a branch rule, since
nothing reads them there.

**A repo with no `tag:` key is unaffected.** `protected_branches` is retained,
not deprecated. `protected_tag_patterns` (the resolved set of `tag:` entries)
is empty when a repo declares none, and `change_tag_guard.rb` is inert
whenever that set is empty.

**Enforcement and run ergonomics.** `change_tag_guard.rb`, a `PreToolUse`
hook, gates the tag *push* (`git push` of a matching tag, or `gh release
create`), sharing its gate question with `change_merge_guard.rb` via
`ChangeGateCheck`. `change_run.rb all --for-tag <tagname>` resolves the tag
against `promotion`'s tag rules, sweeps once per profile they name, and
refuses to run against the wrong commit. `change_run.rb gate-status [--ref
REF]` is read-only: no docker, no boot, no lanes, just the matching rules and
whether each is already satisfied, for a tag name, a branch, or a SHA
(default `HEAD`) -- the same question the tag guard's own deny decision
answers, reproducible outside the hook.

See the "Trunk with environment tags" worked example below for a complete
`CHANGE.md`.

## change_policy fields

The machine-checkable block the merge gate (`change_merge_guard.rb`) reads. The
prose body is the source of truth a human reads; this block states the same
rules in a form the gate can enforce, and the body is expected to explain it.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_policy.protected_branches` | list of string | no (default `[staging, production]`) | Branches whose merges are gated. The union of this list and every branch under `promotion` (a `tag:` key never contributes here; see `protected_refs`). Retained unchanged; not deprecated. |
| `change_policy.protected_refs` | list of string | no (default `[]`) | (0.9.0) Refs whose promotion is gated, each an unprefixed branch name, `branch:<name>`, or `tag:<glob>`. Unioned with `protected_branches` and with every key under `promotion:`. A repo with no `tag:` entry anywhere is unaffected: `protected_branches` alone still governs branch gating exactly as before this field existed. |
| `change_policy.gate.require_change_pass` | boolean | no (default true) | Fallback gate for a protected branch that has no `promotion` rule of its own. |
| `change_policy.gate.require_on` | `every_merge` or `promotion` | no (default `every_merge`) | (0.14.0) When the cf:change gate applies to a PR merge. `every_merge` gates every merge into a protected branch, as before 0.14.0. `promotion` gates only environment promotions: a PR merge into trunk (`gate.trunk`) is never one, so it passes the gate (an admin bypass still needs `admin_bypass.allowed`). Merges between other protected branches, such as `staging` into `production`, and every `tag:` rule stay gated. Any other value is a schema error. |
| `change_policy.gate.trunk` | string | no (default `main`) | (0.14.0) The trunk branch `gate.require_on: promotion` exempts. |
| `change_policy.promotion.<ref>.review_required` | boolean | no | Whether a merge review is required to promote into this ref (read by humans; explained in prose). |
| `change_policy.promotion.<ref>.self_review_allowed` | boolean | no | Whether the author may review or merge their own change (read by humans; explained in prose). |
| `change_policy.promotion.<ref>.require_change_pass` | boolean | no (default true) | Gates promotion into this ref on a passing comprehensive cf:change run for the commit. |
| `change_policy.promotion.<ref>.ci_gate` | string | no | The CI that must be green to promote (read by humans; explained in prose). |
| `change_policy.promotion.<ref>.ci_skippable` | boolean | no | Whether that CI gate can be skipped, and the prose says by whom. |
| `change_policy.promotion.<ref>.profile` | string | no | (0.2.0) Scopes `require_change_pass` to one named `change_config.profiles` entry's own recorded pass, instead of any profile-less comprehensive run. A passing `staging` profile run never satisfies a rule that names `production`. |
| `change_policy.promotion.<ref>.apps` | list of string | no (default every registered enabled app) | (0.4.0) Restricts which `change_config.apps` entries' comprehensive passes gate this promotion target. Names must exist in `change_config.apps`. Meaningless (and ignored) outside monorepo mode. An explicitly empty list is reported as a setup error by `doctor` rather than silently gating nothing; use `require_change_pass: false` to gate on nothing. |
| `change_policy.promotion.<ref>.environment` | string | no (default the key itself) | (0.9.0) Human label for this promotion target, used in deny messages and `doctor` output. Useful when the pattern (`tag:release/*/v*`) does not read as an environment name. |
| `change_policy.promotion.<ref>.require_trunk_ancestor` | string | no | (0.9.0) Tag rules only. Branch the tagged commit must be an ancestor of (or equal to). Ignored, and flagged by `doctor`, on a branch rule. |
| `change_policy.promotion.<ref>.require_prior_tag` | string (glob) | no | (0.9.0) Tag rules only. A published tag matching this glob must already point at the same commit. |
| `change_policy.promotion.<ref>.require_scheduled.<schedule>.max_age_days` | integer | no | (0.20.0) An opt-in freshness gate: the named `change_config.schedules` entry must have passed within this many days (1 to 90). Off unless a rule sets it; a PR merge into trunk never waits on it. `doctor` warns when a branch rule names a `runner: local` schedule, since the merge can be checked on another machine. |
| `change_policy.promotion.<ref>.require_testcases` | boolean | no (default false) | (0.10.0) Additionally requires the recorded comprehensive pass for this ref to carry a passing `testcases` lane. Opt-in and stricter than `require_change_pass` alone, which asks only whether the run passed overall and is satisfied by a run that never ran the lane. Fails closed: a record with no entry for the lane is not a pass. |
| `change_policy.require_approval_proof` | `local`, `remote` or `passkey` | no (default unset) | (0.25.0; `passkey` 0.26.0) What the merge and tag gates require of the approval records (`change_approve.rb`) and overrides (`change_override.rb`) for the commit. An invalid, tampered or sync-conflicted proof is refused at every setting. `local` also refuses a record with no proof and accepts any proof that verifies, terminal TOTP included. `remote` accepts only a proof carrying a signed approval console receipt: a phone passkey approval, or a terminal approval the console accepted live or on sync. `passkey` (0.26.0) accepts only a phone passkey approval (kind `webauthn+totp`, receipt channel `console`), checks the local pins against `approval_pins` or the listed `approvers`, refuses an override whose reason is under 20 characters or whose receipt is 24h old or older when it is used, and is read from the default branch (or the PR base), never the working tree; step approvals never expire. Unset is the compatibility window: a record with no proof still passes, with a warning. Any other value is a schema error. |
| `change_policy.approval_pins.receipt_key_fingerprint` | string | required by `passkey` | (0.26.0) `sha256:<64 hex>` of the approval console receipt public key's SubjectPublicKeyInfo DER. The machine's pinned receipt key must hash to it, or every proof is refused. |
| `change_policy.approval_pins.rp_id` | string | required by `passkey` | (0.26.0) The approval console's WebAuthn rpId. The machine's pinned rpId must equal it, or every proof is refused. |
| `change_policy.approvers[].id` | string | yes, per entry | (0.41.0) The approver's label: a lowercase slug (`[a-z0-9][a-z0-9_-]`, up to 32 characters), unique in the list. `default` is reserved for a console read from `approval_pins`. Recorded beside each receipt for display only; gates re-derive it from the console that verified the proof and never trust a stored label. |
| `change_policy.approvers[].rp_id` | string | yes, per entry | (0.41.0) That approver's console WebAuthn rpId, unique in the list. `approvers` is a non-empty list of entries with exactly `id`, `rp_id` and `receipt_key_fingerprint`; a receipt from any listed console satisfies the gate. It satisfies `passkey` in place of `approval_pins`, and setting both is a schema error every guard refuses. `approvers` requires `require_approval_proof: passkey` (schema error otherwise), so an older toolkit cannot read an approvers-only policy as unpinned and accept any console. A receipt is checked only against the listed console its request was sent to, on the machine enrolled there; when that console was not recorded, a list of one uses its only entry and a longer list refuses. The merge guard refuses a PR whose own `CHANGE.md` fails these checks. |
| `change_policy.approvers[].receipt_key_fingerprint` | string | yes, per entry | (0.41.0) `sha256:<64 hex>` of that console's receipt public key SubjectPublicKeyInfo DER, unique in the list. |
| `change_policy.admin_bypass.allowed` | boolean | no (default false) | Whether admin-bypass merging (`gh pr merge --admin`) is permitted at all for a protected branch. |
| `change_policy.admin_bypass.require_change_pass` | boolean | no (default true) | Whether an allowed admin bypass still requires the cf:change gate to have passed. |
| `change_policy.admin_bypass.conditions` | string | no | The repo's stated condition for an acceptable admin bypass, surfaced in the gate's deny reason. |
| `change_policy.admin_bypass.carve_out_paths` | list of globs | no (default empty) | (0.26.0) Files whose change makes a PR a carve-out, matched with `File.fnmatch` (`FNM_PATHNAME`: `*` stays in one directory; a trailing `/**` covers everything below). Read from the PR base branch's policy. (0.28.0) The merge guard enforces it: a PR matching a glob (a rename on either name) merges only at a phone-approved head with `--match-head-commit`. (0.36.0) The repo-root `CHANGE.md` and every app config that `change_config.apps` registers (for example `apps/<name>/CHANGE.app.yml`) are carve-outs in every gated repo even when unlisted; this list adds to them, and an autopilot never waives them. |
| `change_policy.required_checks` | list of check run names (may be empty) | no (default unset) | (0.40.0) The check runs GitHub CI must pass at the exact head before the merge guard lets a merge into a protected branch land, for every form it governs (plain, `--admin`, `--auto`, and after an autopilot waiver). The guard joins this list with the base branch protection's required contexts, so an empty or unreadable protection never drops a pinned check. Each context needs its latest check run at exactly the head sha, from `required_check_app_id`, to have concluded `success`; skipped, neutral, cancelled, timed out, action required, in progress, missing, from another app, or only at another sha all deny with the context named, and unreadable check runs deny. The guard then reads the PR again and denies if its head moved. The ready bar applies the same rule. Read from the PR base branch. When neither the branch protection nor this list names a context (no protection, or protection with no required checks, and the key absent or empty) the guard skips the CI check, so a repo with no CI keeps merging. A protection that cannot be read (403, 5xx, a timeout) is not "names none": with the key absent the guard denies and names the fix (a non-admin token is the common cause: declare this list, or set it to `[]` to opt out); an explicit `[]` skips; a listed context is checked on this list alone. A `ci_local` PASS never counts. |
| `change_policy.required_check_app_id` | positive integer | no (default 15368) | (0.40.0) The GitHub App whose check runs count for `required_checks`; 15368 is GitHub Actions. A check run of the same name from any other app does not count. |
| `change_policy.required_check_workflows.<context>` | workflow file path | no (default unset) | (0.40.0) The workflow file (for example `.github/workflows/ci.yml`) whose run alone may satisfy a required context. Every workflow posts as the same app, so without a pin a workflow a PR adds could post a later green run under a required name. Among check runs at the head sha from the required app, only those whose check suite belongs to a run of this file count, and the newest decides (a legitimate re-run still works). A required context with no pin denies, naming this key; workflow info that cannot be read denies. A branch protection entry's own `app_id` is honored ahead of `required_check_app_id`. |

### change_policy.trackers (0.19.0): the tracker workflow

Tracker statuses and transitions differ per project, the way release lanes do,
so the workflow is declared here: the states, which state each cf event moves a
ticket to, the evidence a move needs, which role holds a state, and locks. It
is validated by `scripts/tracker_policy.rb`, reported by `doctor`, and checked
against the live tracker before any phase dispatches; drift holds the phase.

Holders are role names only, never a person: `me`, an email, or an
account-like string is an error. The role-to-account map is local and never
committed (`~/.claude/cf/roles/<repo-slug>.yml`). A plan phase may override a
state's role with its `external.roles` map.

Placeholders: `<tracker>` matches a `change_config.trackers` entry; `<event>`
is one of `dispatch`, `agent_started`, `asked`, `pr_opened`, `merged`,
`staging_passed`, `escalated`, or `release:<ref>`; `<state>` is an entry of
`states`.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_policy.trackers.<tracker>.states` | list of string | yes | (0.19.0) Every status the workflow uses, unique. |
| `change_policy.trackers.<tracker>.transitions.<event>.to` | list of state | no | (0.19.0) The ordered path to walk on this event. States already reached are skipped; a hop the tracker does not offer holds. |
| `change_policy.trackers.<tracker>.transitions.<event>.comment` | `name@version` | no | (0.19.0) A template comment to post on this event. Must be enabled in `change_config.outbound.templates`. |
| `change_policy.trackers.<tracker>.transitions.<event>.evidence` | list of `deploy_run`, `check` | no | (0.19.0) Evidence that must hold for the merge commit before the move. Each type must be defined under `evidence`. |
| `change_policy.trackers.<tracker>.evidence.deploy_run.workflow` | string | yes when `deploy_run` is set | (0.19.0) The deploy workflow whose successful run for the merge commit counts. |
| `change_policy.trackers.<tracker>.evidence.check.source` | `command`, `plan`, or `manual` | yes when `check` is set | (0.19.0) Where the check comes from: a command here, a named `Check:` in the plan phase, or a human answer recorded in the session. |
| `change_policy.trackers.<tracker>.evidence.check.argv` | list of string | yes for `command` | (0.19.0) The command as an argv array, run without a shell. Never a shell string. |
| `change_policy.trackers.<tracker>.evidence.check.cwd` | `repo` | yes for `command` | (0.19.0) Working directory: the checkout of the merge commit. The only value in 0.19.0. |
| `change_policy.trackers.<tracker>.evidence.check.timeout_s` | integer | yes for `command` | (0.19.0) Seconds before the command is killed and the check fails. |
| `change_policy.trackers.<tracker>.evidence.check.name` | string | yes for `plan` | (0.19.0) The name of the phase's `Check:` entry to run. |
| `change_policy.trackers.<tracker>.evidence.check.prompt` | string | yes for `manual` | (0.19.0) The question asked; "no" holds. |
| `change_policy.trackers.<tracker>.handoffs.<state>` | string | no | (0.19.0) The role that holds a ticket in this state. A role name, never a person. |
| `change_policy.trackers.<tracker>.locks.estimates` | `false` | no | (0.19.0) Schema-fixed false: cf never writes estimates or worklogs. |
| `change_policy.trackers.<tracker>.locks.move_between_boards` | `false` | no | (0.19.0) Schema-fixed false: cf never moves a ticket to another board or project. |
| `change_policy.trackers.<tracker>.locks.rename` | `false` | no | (0.19.0) Schema-fixed false: cf never renames boards or tickets. |

Example:

```yaml
change_policy:
  trackers:
    jira:
      states: [Backlog, Ready to Pull, In Progress, Ready to Ship, Done]
      transitions:
        dispatch:        { to: [Ready to Pull, In Progress] }
        pr_opened:       { comment: pr_link@1 }
        staging_passed:  { to: [Ready to Ship], evidence: [deploy_run, check] }
        "release:production": { to: [Done] }
      evidence:
        deploy_run: { workflow: deploy-staging }
        check: { source: command, argv: [bin/smoke, --env, staging], cwd: repo, timeout_s: 600 }
      handoffs:
        In Progress: builder
        Ready to Ship: releaser
      locks: { estimates: false, move_between_boards: false, rename: false }
```

### change_policy.delivery (0.24.0): rollout governance

The governance for each `change_config.delivery` rollout, joined by name:
every rollout in one block must exist in the other. Validated by
`scripts/change_delivery_schema.rb` and reported by `doctor`. Some rules are
fixed by design and the schema rejects a looser value:

- On a breach the flag goes off first, every time (`on_breach.immediate` is
  `flag_off`).
- Entering `everyone` always needs a human (`human_checkpoints` keeps
  `everyone`).
- A money-affecting rollout never advances automatically, at the rollout or
  any stage, and after a breach it stays off until a human approves.
- The triage diagnosis must roast at 8 or more (0.27.0); at most 2 fix attempts in at
  most 60 minutes; re-enable only the first stage's cohort, which must be kind
  `adapter_selector`; every page trigger stays on; dispatch pages within 10
  minutes and acknowledgement within 20.
- Telemetry older than 180 seconds is never fresh, and a controller heartbeat
  gap over 10 minutes always alerts.

Approvals are console receipts bound to the rollout revision, stage and
cohort, never a chat message or a DM. The gates rest on hooks, not on the
agent token's scope.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `change_policy.delivery.require_rollout` | boolean | no (default false) | (0.24.0) When true, a protected tag that introduces a flag needs a rollout for it at the tagged commit. Enforced by the tag gate in a later release; 0.24.0 only declares it. |
| `change_policy.delivery.verdicts.max_telemetry_age_s` | integer | no (default 180) | (0.24.0) A verdict whose telemetry is older than this reads `unknown`, never `pass`. 1 to 180. |
| `change_policy.delivery.verdicts.heartbeat_max_gap_minutes` | integer | no (default 10) | (0.24.0) A controller heartbeat gap longer than this alerts. 1 to 10. |
| `change_policy.delivery.notify.dm` | string | no | (0.24.0) The enrolled provider that sends breach and resolution DMs. A DM only notifies. |
| `change_policy.delivery.notify.page` | string | no | (0.24.0) The enrolled provider that pages a human. |
| `change_policy.delivery.one_way_door_paths` | list of glob | no | (0.24.0) Paths a triage fix may not touch on its own: a fix touching one pages `one_way_door` and stops. |
| `change_policy.delivery.rollouts.<rollout>.guards.new_5xx_on_flagged_spans.max` | integer | at least one guard | (0.24.0) New 5xx error fingerprints on flagged spans allowed in the evaluation window, at least 0. New means not seen on flag-off spans in the baseline. |
| `change_policy.delivery.rollouts.<rollout>.guards.new_exceptions_on_flagged_spans.max` | integer | at least one guard | (0.24.0) New exception fingerprints on flagged spans allowed, at least 0. |
| `change_policy.delivery.rollouts.<rollout>.guards.p95_ms_vs_baseline.max_ratio` | number | yes with this guard | (0.24.0) The highest allowed ratio of flagged p95 latency to the baseline, above 1. Fewer than 50 baseline requests reads `unknown`. |
| `change_policy.delivery.rollouts.<rollout>.guards.p95_ms_vs_baseline.baseline` | `flag_off_last_7d` | yes with this guard | (0.24.0) The baseline window: flag-off traffic over the last 7 days. |
| `change_policy.delivery.rollouts.<rollout>.pacing.advance` | `auto` or `manual` | no (default `manual`) | (0.24.0) Whether a stage advances on its own once dwell, traffic and guards pass. A stage may override it. Owned by the per-flag file when the rollout has `source:`. |
| `change_policy.delivery.rollouts.<rollout>.pacing.money_affecting` | boolean | no (default false) | (0.24.0) True forces manual advance and a human approval at every stage, and keeps the flag off after a breach until a human approves its recovery. |
| `change_policy.delivery.rollouts.<rollout>.human_checkpoints` | list of cohort | no (default `[everyone]`) | (0.24.0) Cohorts whose entry needs a human approval. Must contain `everyone`. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.immediate` | `flag_off` | no (default `flag_off`) | (0.24.0) Schema-fixed: the flag goes off first. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.then` | `triage` or `human` | no (default `triage`) | (0.24.0) After flag-off: an agent triage under the limits below, or straight to a human. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.triage.fix_budget_minutes` | integer | no (default 60) | (0.24.0) Minutes the triage agent has to land a fix and prove it on staging, 1 to 60. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.triage.fix_attempts` | integer | no (default 2) | (0.24.0) Fix attempts, 1 to 2. A failed merge gate or a red staging run ends an attempt. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.triage.gate.kind` | `roast` | yes when `gate` is set | (0.24.0) The diagnosis gate. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.triage.gate.min_score` | number | no (default 9) | (0.24.0; floor 8 from 0.27.0) The roast score the diagnosis must reach, 8 to 10. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.triage.notify` | `dm` | no (default `dm`) | (0.24.0) A DM at breach and at resolution. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.triage.page_human_when` | list | no (default all four) | (0.24.0) Must list every trigger: `gate_failed`, `budget_exhausted`, `one_way_door`, `rebreach_after_fix`. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.triage.dispatch_timeout_minutes` | integer | no (default 10) | (0.24.0) A triage agent not started within this pages, 1 to 10. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.triage.ack_timeout_minutes` | integer | no (default 20) | (0.24.0) A triage agent not acknowledged within this pages, 1 to 20. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.triage.reenable.after` | `fix_merged_and_staging_green` | no (default that) | (0.24.0) When the flag may come back: the fix merged through the normal gates, green on staging, and serving in production. |
| `change_policy.delivery.rollouts.<rollout>.on_breach.triage.reenable.cohort` | string | no (default the first stage's cohort) | (0.24.0) The only cohort triage re-enables: the first stage's, which must be kind `adapter_selector`. Further advance follows normal pacing. |

Example:

```yaml
change_policy:
  delivery:
    verdicts: { max_telemetry_age_s: 180, heartbeat_max_gap_minutes: 10 }
    rollouts:
      new-checkout:
        guards:
          new_5xx_on_flagged_spans: { max: 0 }
          new_exceptions_on_flagged_spans: { max: 0 }
          p95_ms_vs_baseline: { max_ratio: 1.25, baseline: flag_off_last_7d }
        pacing: { advance: auto, money_affecting: false }
        human_checkpoints: [everyone]
        on_breach:
          immediate: flag_off
          then: triage
          triage:
            gate: { kind: roast, min_score: 9 }
            page_human_when: [gate_failed, budget_exhausted, one_way_door, rebreach_after_fix]
```

## contributors_team fields (0.6.0)

The optional third block. It registers the repo with a contributors team (the
`team_id`, the team's public signing key, and the roster of who is on it) and,
under `platform`, with the hosted artifacts service that team publishes its
findings runs to.

`platform` is the switch for the whole artifact pipeline. With it present, a
completed sweep also builds a self-contained HTML findings artifact carrying the
run's contributor and git context, every lane's findings, the screenshots and
per-viewport recordings the browserless lane captured, and one annotated PDF per
viewport, then publishes that bundle to the artifacts service. Without it, none
of that happens and the sweep behaves exactly as it did in 0.4.0: no media is
captured, no bundle is built, nothing is published.

**Publishing is three HTTP calls and no cloud credential.** The client declares
the run and its files (`POST /v1/artifacts`), receives one presigned upload URL
per file, sends the bytes straight to storage, and says it finished
(`POST /v1/artifacts/:id/complete`). It authenticates with a team API key and
nothing else: no AWS profile, no SDK, no bucket name, no distribution. The
service assigns the key prefix, records the run, lists it on the team's findings
page in the web app, and decides who may open it (a signed-cookie round trip for
a person's browser, a presigned download for a machine). None of those facts
appear in this block because none of them are the repo's to state.

**Nothing under `platform` is a credential.** `api_key_env` names the
environment variable a team API key arrives in, never the key; `basic_auth`
names the environment variables holding the deployment-wide fence in front of
the API, never their values. This is the same indirection
`lanes.<lane>.basic_auth.username_env` already uses. A contributor stores their
own key once with `ruby scripts/cf_team_join.rb --platform <organization>
<team> --stdin`, which caches it in the macOS Keychain under service
`change-fabric-platform`, account `<organization>/<team>`; the publisher reads
the named env var first and falls back to that entry, so on a developer machine
the key is in neither the repo nor the shell.

See `scripts/CF_TEAM_SETUP.md` for the runbook.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `contributors_team.team_id` | string | yes, to register a team | Stable id of the contributors team this repo belongs to, minted by `cf_team_init.rb`. Distinct from `contributors_team.platform.team_id`, which is the hosted service's own id for the team. |
| `contributors_team.public_key_ed25519` | string | no | Base64 of the team's Ed25519 public (verify-only) key. Safe to commit; the private half lives in a shared 1Password vault and, per machine, in the Keychain. |
| `contributors_team.contributors[].id` | string | yes, on each entry | Stable contributor id. A machine claims one via `cf_team_join.rb`; an id not in this list resolves to no identity at all. |
| `contributors_team.contributors[].name` | string | yes, on each entry | Display name, shown as the run's author on published artifacts and on the team's findings page. |
| `contributors_team.organization` | string | yes, to publish | (0.6.0) The organization slug on the hosted platform. Together with `team` it is half of what a run is addressed by and the Keychain account the team API key is stored under. |
| `contributors_team.team` | string | yes, to publish | (0.6.0) The team slug on the hosted platform. Its presence, with `organization`, is what enables the pipeline; either one empty or absent is treated as "not configured". |
| `contributors_team.platform.enabled` | boolean | no (default true) | (0.6.0) Set false to keep the block committed but publish nothing, for example while a team is being moved between organizations. |
| `contributors_team.platform.api_url` | string | no (default `https://api.staging.changefabric.org`) | (0.6.0) Origin of the platform API this repo publishes through, with no trailing slash. A field rather than a constant because a production estate is a different origin, not a different build of the client. |
| `contributors_team.platform.api_key_env` | string | no (default `CF_TEAM_API_KEY`) | (0.6.0) Name of the environment variable holding this team's API key. Named, never valued. A machine publishing for two teams gives each its own variable; one team on one machine needs no entry at all. |
| `contributors_team.platform.team_id` | string | no | (0.6.0) The service's own id for this team. Usually omitted: the API key is already scoped to exactly one team, so the publisher asks `GET /v1/whoami-key` which team that is rather than committing an id the repo cannot verify. Setting it saves that one round trip. |
| `contributors_team.platform.basic_auth.username_env` | string | no | (0.6.0) Name of the environment variable holding the username half of the deployment-wide HTTP Basic Auth fence in front of the API. A property of the deployment, not of the team: an environment without such a fence omits the block. |
| `contributors_team.platform.basic_auth.password_env` | string | no | (0.6.0) Name of the environment variable holding the password half of that same fence. |
| `contributors_team.platform.media.screenshots` | boolean | no (default true) | (0.6.0) Whether the browserless lane captures a full-page screenshot per route and viewport for the artifact. |
| `contributors_team.platform.media.video` | boolean | no (default true) | (0.6.0) Whether the browserless lane records one video per viewport covering that viewport's whole route walk. |
| `contributors_team.platform.media.video_fps` | integer | no (default 6) | (0.6.0) Frame rate of that recording: the rate the screencast sampler ticks at and the rate the frames are encoded into `video/<viewport>.mp4`. Higher is smoother and proportionally larger; the sampled frames travel base64 inside the lane's single browserless response (capped at 300 frames or 24 MB per viewport, extra frames dropped and reported), so this is the main lever on that payload. |

```yaml
contributors_team:
  team_id: acme-web
  public_key_ed25519: 3BXo6b9PO7gy35dZT1i7Znsaky4sOPn9b6V5JwdnW+4=
  contributors:
    - { id: pat, name: Pat Taylor }
  organization: acme
  team: web
  platform:
    api_url: https://api.staging.changefabric.org
    api_key_env: CF_TEAM_API_KEY
    basic_auth:
      username_env: CF_PLATFORM_BASIC_AUTH_USER
      password_env: CF_PLATFORM_BASIC_AUTH_PASSWORD
```

### The legacy identity fields and the platform fields run in parallel

`team_id`, `public_key_ed25519` and `contributors` are **not deprecated and have
no removal version.** They are the registration `cf_team_init.rb` mints, and
they are what the presence and secret-alert capabilities actually read:
`scripts/contributors_team.rb` resolves this machine's identity from them,
`telemetry/infra`'s Lambdas verify signatures against the public key, and the
`cf-teams` DynamoDB table is keyed on `team_id`. None of that goes through the
hosted platform, and nothing about adopting `organization`, `team` and
`platform:` changes it.

So a migrated repo carries **both**, permanently, and they answer different
questions:

| Fields | Answer | Read by |
| --- | --- | --- |
| `team_id`, `public_key_ed25519`, `contributors` | who this repo's contributors are, and how their hooks sign | presence, secret-alerts, `cf-teams` |
| `organization`, `team`, `platform:` | where this repo's findings artifacts are published | `cf:change`'s artifact step |

The one thing 0.6.0 deprecated is `contributors_team.artifacts`, the per-team
S3 bucket that predates the hosted service, and only that. It is removed at
0.7.0. Nothing else in this block is slated for removal.

`platform.team_id` and the top-level `team_id` are deliberately different
values and are not interchangeable: one is the hosted service's own id for the
team, the other is the id the team had before the service existed. The link
between them is recorded server-side as the team's `legacyTeamId`, not by making
one field mean both.

### Migrating a registered team onto the platform

`ruby scripts/cf_team_migrate.rb --org <slug> --email <you> [--team <slug>]`
carries an existing registration onto the hosted platform in one run. Against
the repo it is pointed at (the current directory by default) it reads the
`contributors_team:` block and then resolves or creates:

- an **organization** for the team,
- a **team** carrying the old `team_id` as its `legacyTeamId` and the old
  `public_key_ed25519` as its `publicKeyEd25519`, so the hosted team is
  provably the same team,
- your own **team membership**, because the viewer cookies that open a
  published artifact are minted against team membership and not against an
  organization role,
- one **contributor alias** per `contributors[]` entry, mapping the roster id
  and display name so runs published under the old id still read as somebody,
- a **repo link** for this repo's normalized `repo_id`,
- a **team API key**.

It then PRINTS the replacement block and the `cf_team_join.rb --platform`
command to store the key. It never edits `CHANGE.md`: the change is additive
and belongs in a reviewed commit like any other.

`--dry-run` reports what it would do and writes nothing at all, including not
creating an account. Re-running without it is idempotent: the organization,
team, membership, aliases and repo link are found and reused rather than
duplicated. A team API key is the one exception, and unavoidably so, because a
key is returned by exactly one response and cannot be handed back afterwards;
each real run mints another, and the old ones stay listed and revocable on the
team's page.

See `scripts/CF_TEAM_SETUP.md` for the runbook.

### contributors_team.artifacts (0.5.0): deprecated, removed at 0.7.0

Before the hosted service existed, a team provisioned its own private S3 bucket
behind its own CloudFront distribution with its own HTTP Basic Auth credential,
and the client uploaded to it directly with the AWS SDKs. That is what
`contributors_team.artifacts` describes.

It is **deprecated at 0.6.0 and will be removed at 0.7.0.** The fields below
still parse, so a repo that has not migrated still resolves a configuration and
still builds its bundle on the Desktop, and `platform:` wins whenever both
blocks are present. But the publisher no longer carries an AWS SDK or an AWS
credential of any kind, so a repo on the legacy block publishes nothing and is
told so as a named warning on the run. Migrating is replacing the block with
`organization`, `team`, and `platform:` above.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `contributors_team.artifacts.enabled` | boolean | no (default true) | Deprecated. Set false to keep the block committed but publish nothing. |
| `contributors_team.artifacts.bucket` | string | yes, on the legacy block | Deprecated. The team's private artifact bucket. Its presence is what made the legacy path resolve. |
| `contributors_team.artifacts.region` | string | no (default `us-east-1`) | Deprecated. Region of the bucket and the manifest table. |
| `contributors_team.artifacts.aws_profile` | string | no (default `personal`) | Deprecated. Local AWS profile the legacy uploader authenticated with. |
| `contributors_team.artifacts.distribution_id` | string | no | Deprecated. CloudFront distribution id, used only to invalidate the rewritten index objects. |
| `contributors_team.artifacts.domain` | string | no | Deprecated. The distribution's domain, the only source of a viewer url on the legacy path. |
| `contributors_team.artifacts.manifest_table` | string | no (default `cf-change-artifacts`) | Deprecated. DynamoDB table holding one row per published run, which the legacy team index page was rebuilt from. The service's own database replaces it. |
| `contributors_team.artifacts.basic_auth.username` | string | no (default `cf`) | Deprecated. Username half of the per-team viewer credential the legacy CloudFront function checked. |
| `contributors_team.artifacts.basic_auth.ssm_parameter` | string | no | Deprecated. Name of the SSM SecureString parameter holding `username:password` for that credential. |
| `contributors_team.artifacts.basic_auth.secret_ref` | string | no | Deprecated. A 1Password `op://` reference for the same credential. |
| `contributors_team.artifacts.media.screenshots` | boolean | no (default true) | Deprecated. Superseded by `contributors_team.platform.media.screenshots`. |
| `contributors_team.artifacts.media.video` | boolean | no (default true) | Deprecated. Superseded by `contributors_team.platform.media.video`. |
| `contributors_team.artifacts.media.video_fps` | integer | no (default 6) | Deprecated. Superseded by `contributors_team.platform.media.video_fps`. |

## Worked examples

### Minimal

The smallest useful `CHANGE.md`: one enabled lane, default policy.

```
---
change_config:
  project: my-app
  boot:
    up: docker compose up -d --build app
    down: docker compose down
    target_url: http://app:3000
    health:
      url: http://localhost:3000/health
  lanes:
    a11y:
      routes: ["/login", "/home"]
change_policy:
  promotion:
    production:
      require_change_pass: true
---

# Change management for my-app

...prose FAQ...
```

### Admin-bypass allowed, gated

A repo that admin-merges routinely once CI is green, with the audit gate still
applied.

```
change_policy:
  promotion:
    staging: { require_change_pass: true }
    production: { require_change_pass: true }
  admin_bypass:
    allowed: true
    require_change_pass: true
    conditions: "CI green on the head commit; the tech lead may bypass-merge own work when no separate reviewer is available"
```

### Multiple deploy targets (profiles)

Three real targets sharing the same lane definitions: a local Docker stack,
a real staging deployment (behind a Basic Auth wall), and a real production
deployment. `local` is an empty profile naming the base config itself, per
the adoption-recipe note above, so `default_profile: local` makes a bare run
resolve to something instead of raising. Staging and production both
no-op `boot.up`/`boot.down` since there is nothing to boot, and point the
same `k6` lane at their own already-running host. `production`'s promotion
rule requires the `production` profile's own pass, not staging's.

```
change_config:
  project: my-app
  default_profile: local
  boot:
    up: docker compose up -d --build app
    down: docker compose down
    target_url: http://app:3000
    health:
      url: http://localhost:3000/health
  lanes:
    k6:
      env: { BASE_URL: http://app:3000 }
  profiles:
    local: {}
    staging:
      project: my-app-staging
      boot:
        up: "true"
        down: "true"
        target_url: https://staging.my-app.example
        health: { url: https://staging.my-app.example/health }
      lanes:
        k6: { base_url: https://staging.my-app.example }
        a11y: { basic_auth: { username_env: STAGING_BASIC_AUTH_USER, password_env: STAGING_BASIC_AUTH_PASSWORD } }
    production:
      project: my-app-production
      boot:
        up: "true"
        down: "true"
        target_url: https://my-app.example
        health: { url: https://my-app.example/health }
      lanes:
        k6: { base_url: https://my-app.example }
change_policy:
  promotion:
    staging: { require_change_pass: true, profile: staging }
    production: { require_change_pass: true, profile: production }
```

`ruby ~/.claude/cf/bin/change_run.rb all --profile staging` runs the
`staging` profile; a bare `change_run.rb all` resolves `default_profile:
local`, which changes nothing (`local: {}` has no overrides) but is what
makes the bare invocation resolve at all instead of raising the
no-profile-selected setup error.

`basic_auth.username_env`/`password_env` above name environment variables,
not values: the real credentials live wherever your own secrets flow
already puts them (a `boot.env_file`, a CI secret, a local shell export),
the same indirection `browserless.auth.email_env`/`password_env` already
uses for form-based logins. Nothing under `basic_auth` is ever a real
credential written into `CHANGE.md`.

For a full example of every field, see `reference/CHANGE.template.md`.

### Trunk with environment tags

One long-lived branch, `main`. Higher environments are not branches; they are
tags pushed at a commit already on `main`. The tag rules below are gated at
tag-push time (a matching `git push` or `gh release create`); the `main` rule
is gated at merge time exactly as any branch rule is. `require_trunk_ancestor`
stops a tag being cut on an unmerged commit; `require_prior_tag` on the
production rule requires the exact commit to already carry a `staging/v*` tag.

```yaml
change_policy:
  protected_refs:
    - main
    - "tag:staging/v*"
    - "tag:production/v*"

  promotion:
    main:
      review_required: true
      self_review_allowed: true
      require_change_pass: true
      profile: local
      ci_gate: "lint, typecheck, unit, build"
      ci_skippable: false

    tag:staging/v*:
      environment: staging
      require_change_pass: true
      profile: staging
      require_trunk_ancestor: main
      ci_skippable: false

    tag:production/v*:
      environment: production
      require_change_pass: true
      profile: production
      require_trunk_ancestor: main
      require_prior_tag: "staging/v*"
      review_required: true
      self_review_allowed: false
      ci_skippable: false
```

Monorepo composition: `profile:` and `apps:` on a tag rule mean exactly what
they mean on a branch rule.

```yaml
change_policy:
  promotion:
    tag:staging/v*:
      require_change_pass: true
      profile: staging
      apps: [portal]              # exactly as on a branch rule
    tag:production/v*:
      require_change_pass: true
      profile: production
      # apps: omitted, so every registered enabled app must pass
```

A full copy-paste `CHANGE.md` for this topology is
`reference/CHANGE.trunk-tags.example.md`.

### Bounded prod runner (0.29.0): runners, backups, maintenance, operations

Agents never hold production credentials. A generated GitHub Actions runner
(`.github/workflows/cf-prod.yml`) runs declared `operations` only, bound to a
GitHub Environment with a per-environment OIDC role, after one person approves
the request digest with a passkey (user verification) and a TOTP code through
the approval console. A fresh snapshot, a PITR window of at least 72 hours and a
passed weekly restore probe come first, and the op runs inside a maintenance
window unless it carries a reasoned `online_safe` opt-out. These blocks are
read from the base branch and validated by `scripts/change_prod_schema.rb`;
`doctor` lists ops by class, flags every `online_safe` opt-out and every backup
with no restore probe, and flags a hand-edited `cf-prod.yml`. The generator
emits the production job only when the rest of the runner has landed.

Backups (0.30.0): `scripts/change_backup.rb` takes and verifies a fresh snapshot,
measures the PITR window and runs the restore probe through `rds_snapshot`,
`aurora_snapshot`, `pg_dump_s3`, `command` or `fixture` providers, and refuses an
op when PITR is below 72 hours or cannot be proven, the latest probe is older
than 7 days or failed, or the fresh snapshot fails verify or is older than 15
minutes. Evidence records name the source resource, config digest, recovery
point, completion time and result, and must match the op's environment.
`scripts/change_backup_probe_gen.rb` generates `.github/workflows/cf-restore-probe.yml`,
a weekly probe per backup and profile; doctor flags a hand edit.

Placeholders: `<runner>`, `<backup>`, `<window>`, `<op>` and `<param>` are any
name under that map; `<profile>` is a profile name. Commands are argv arrays
run without a shell. The floors are schema-fixed: both approval factors with a
remote proof, PITR of at least 72 hours, a probe age of at most 7 days, a
maintenance `exit` and `verify` whenever there is an `enter`, a backup on every
op, a window or an `online_safe.reason` on every op, string params with anchored
patterns, argv placeholders only from declared params, and one op at a time.

| Field | Type | Required | Meaning |
|---|---|---|---|
| `change_config.runners.<runner>.kind` | `github_actions` or `fixture` | yes | (0.29.0) The runner kind. The generated workflow serves `github_actions`; `fixture` is for tests. |
| `change_config.runners.<runner>.workflow` | path | yes | (0.29.0) The generated workflow, `.github/workflows/cf-prod.yml`. Doctor flags a hand edit. |
| `change_config.runners.<runner>.environments.<profile>` | string | yes | (0.29.0) The GitHub Environment for a profile. Two profiles may not share one. |
| `change_config.runners.<runner>.oidc_roles.<profile>` | IAM role ARN | yes | (0.29.0) The per-environment OIDC role for the profile. Agents never hold it. |
| `change_config.runners.<runner>.region` | AWS region | no (default us-east-1) | (0.29.0) Region of the claim table. |
| `change_config.runners.<runner>.claim_role` | IAM role ARN | yes for the prod runner | (0.29.0) The OIDC role that may write claim items. |
| `change_config.runners.<runner>.claim_table` | string | yes for the prod runner | (0.29.0) The approval console table holding single-use claims. |
| `change_config.runners.<runner>.reconcile_role` | IAM role ARN | with `maintenance.enter` | (0.31.0) The OIDC role the generated `cf-prod-reconcile.yml` assumes to read the journal and run maintenance verify and exit for an expired lease. With none, no reconciler runs and doctor warns. |
| `change_config.backups.<backup>.kind` | `rds_snapshot`, `aurora_snapshot`, `pg_dump_s3`, `command` or `fixture` | yes | (0.29.0) The backup provider kind. `pg_dump_s3` and `command` cannot prove PITR. |
| `change_config.backups.<backup>.target` | string | one of target, targets | (0.29.0) The resource to back up. |
| `change_config.backups.<backup>.targets.<profile>` | string | one of target, targets | (0.29.0) The resource per environment; recovery evidence must match the op's environment. |
| `change_config.backups.<backup>.provider` | string | yes | (0.29.0) The enrolled provider name. Credentials never appear here. |
| `change_config.backups.<backup>.snapshot.argv` | list of string | yes for `pg_dump_s3` and `command` | (0.30.0) The command that takes the snapshot, run without a shell. It prints one JSON line `{"id": ..., "created_at": ...}`; both are required, so an old backup cannot pass as fresh. `rds_snapshot` and `aurora_snapshot` snapshot through the provider and need none. |
| `change_config.backups.<backup>.snapshot.timeout_s` | integer 1 to 86400 | with a snapshot command | (0.30.0) Timeout for the snapshot command. |
| `change_config.backups.<backup>.verify.argv` | list of string | yes | (0.29.0) Command that verifies a fresh snapshot, run without a shell. |
| `change_config.backups.<backup>.verify.timeout_s` | integer 1 to 86400 | yes | (0.29.0) Timeout for the verify command. |
| `change_config.backups.<backup>.pitr.required_hours` | integer, at least 72 | no (default 72) | (0.29.0) The PITR window the runner requires. Floor: 72. |
| `change_config.backups.<backup>.pitr_source` | backup name | yes for `pg_dump_s3` and `command` | (0.29.0) A `rds_snapshot` or `aurora_snapshot` backup that proves PITR. Fails closed otherwise. |
| `change_config.backups.<backup>.restore_probe.schedule` | `weekly` | yes with a probe | (0.29.0) How often the restore probe runs. |
| `change_config.backups.<backup>.restore_probe.argv` | list of string | yes with a probe | (0.29.0) The probe command; it tears down what it restores. |
| `change_config.backups.<backup>.restore_probe.timeout_s` | integer 1 to 86400 | yes with a probe | (0.29.0) Probe timeout. |
| `change_config.backups.<backup>.restore_probe.max_age_days` | integer 1 to 7 | no (default 7) | (0.29.0) Oldest passing probe the runner accepts. Floor: 7 days. Doctor flags a backup with no probe. |
| `change_config.backups.<backup>.restore_probe.oidc_roles.<profile>` | IAM role ARN | no | (0.30.0) The role the generated `cf-restore-probe.yml` assumes to restore and tear down, per profile in the backup's targets. With none, no workflow runs the probe and doctor warns. |
| `change_config.maintenance.windows.<window>.cron` | five cron fields | yes | (0.29.0) When the window opens. |
| `change_config.maintenance.windows.<window>.duration_minutes` | integer 1 to 1440 | yes | (0.29.0) How long it stays open. |
| `change_config.maintenance.windows.<window>.tz` | time zone | yes | (0.29.0) `UTC` or an Area/City name. |
| `change_config.maintenance.enter.argv` | list of string | no | (0.29.0) Enters maintenance. Requires `exit` and `verify`. |
| `change_config.maintenance.enter.timeout_s` | integer | with enter | (0.29.0) Timeout. |
| `change_config.maintenance.verify.argv` | list of string | with enter | (0.29.0) Confirms the maintenance state: exits 0 while maintenance is on and non-zero once it is off, so one command confirms both enter and exit. (0.31.0) |
| `change_config.maintenance.verify.timeout_s` | integer | with verify | (0.29.0) Timeout. |
| `change_config.maintenance.exit.argv` | list of string | with enter | (0.29.0) Leaves maintenance. Always runs, even on failure; the reconciler runs it for an expired lease only when no mutation started or the op was observed complete. |
| `change_config.maintenance.exit.timeout_s` | integer | with exit | (0.29.0) Timeout. |
| `change_config.operations.<op>.class` | `destructive_data`, `contracts_and_auth`, `money_and_sends`, `gate_config` or `routine` | yes | (0.29.0) The one-way-door class. It drives doctor and the notify text; every class needs both approval factors. |
| `change_config.operations.<op>.runner` | runner name | yes | (0.29.0) A declared runner. |
| `change_config.operations.<op>.argv` | list of string | yes | (0.29.0) The op command, no shell. Placeholders `{param}` only for declared params. |
| `change_config.operations.<op>.cwd` | `repo` | no (default repo) | (0.29.0) The only working directory. |
| `change_config.operations.<op>.params.<param>.type` | `string` | yes | (0.29.0) The param type. The request envelope carries string params only. |
| `change_config.operations.<op>.params.<param>.pattern` | anchored regex | yes | (0.29.0) A string param is never free-form. Anchor with `^` and `$`. |
| `change_config.operations.<op>.params.<param>.per_environment` | mapping | no | (0.29.0) Per-environment values for the staging attestation match. |
| `change_config.operations.<op>.backup` | backup name | yes | (0.29.0) A declared backup. Every op needs one, whatever its class. |
| `change_config.operations.<op>.maintenance` | window name | one of maintenance, online_safe | (0.29.0) A declared window the op waits for. |
| `change_config.operations.<op>.online_safe.reason` | string | one of maintenance, online_safe | (0.29.0) Opt-out of the window. A written reason; doctor flags each one. |
| `change_config.operations.<op>.verify.argv` | list of string | yes | (0.29.0) Verifies the op result. |
| `change_config.operations.<op>.verify.timeout_s` | integer | yes | (0.29.0) Timeout. |
| `change_config.operations.<op>.timeout_s` | integer 1 to 86400 | yes | (0.29.0) The op's hard timeout, part of the window budget. |
| `change_config.operations.<op>.estimate.minutes` | number | no | (0.29.0) Informational only. |
| `change_config.operations.<op>.estimate.cost_usd` | number | no | (0.29.0) Informational only. |
| `change_config.operations.<op>.staging_first` | boolean | no | (0.29.0) Needs a passing staging run first. |
| `change_config.operations.<op>.row_threshold` | positive integer | no (default 1000) | (0.33.0) Rows a statement may be estimated to touch before the op needs a verified recovery artifact under an autopilot, as for a destructive statement. |
| `change_policy.prod_guard.approval.via` | `approval_console` | yes | (0.29.0) Where approval happens. |
| `change_policy.prod_guard.approval.factors` | `[passkey_uv, totp]` | yes | (0.29.0) Floor: both factors. |
| `change_policy.prod_guard.approval.proof` | `remote` | yes | (0.29.0) Floor: a console-signed remote proof. |
| `change_policy.prod_guard.approval.ttl_minutes` | integer 1 to 60 | no (default 30) | (0.29.0) Approval lifetime. |
| `change_policy.prod_guard.dispatch_gate` | `github_environment` | no | (0.29.0) An optional reviewer before the job starts. Never counted as a factor. |
| `change_policy.prod_guard.require_staging_first` | boolean | no | (0.29.0) Staging success before production. |
| `change_policy.prod_guard.refuse_without_pitr` | `true` | no (default true) | (0.29.0) Floor: cannot be false. |
| `change_policy.prod_guard.max_concurrent_ops` | `1` | no (default 1) | (0.29.0) Floor: cannot exceed 1. |

## Versioning and changelog

The schema carries its own semantic version (`ChangeSchema::VERSION` in
`scripts/change_schema.rb`, mirrored by the "Schema version" line at the top of
this document). It is independent of the cf skills toolkit's own version, which
is carried by that repo's `skills/v*` release tags rather than by any file in
the tree. Adding, removing, or renaming a frontmatter field
is a schema change: bump this version, update `scripts/change_schema.rb`, and
record the change below in the same pass. The drift test fails if the field set
or the version here and in the code disagree, so a schema change cannot land
half-done.

Version scheme (semver for the schema):

- Major: a breaking change (a field removed or renamed, a required field added,
  a type or meaning change that invalidates existing files).
- Minor: a backward-compatible addition (a new optional field).
- Patch: a documentation-only clarification with no field-set change.

Pre-release identifiers (SemVer 2.0.0): while a target version is being
floated before it is final, it carries a `-alpha.N` or `-beta.N` suffix, e.g.
`0.4.0-alpha.1`, `0.4.0-alpha.2`, `0.4.0-beta.1`, then the clean `0.4.0`. A
pre-release orders before its release (`0.4.0-alpha.1` precedes `0.4.0`),
which is exactly the "not final yet" meaning wanted; a bare letter suffix
like `0.4.0a` was considered and rejected, since it is not valid SemVer, is
ambiguous about direction (reads equally like a patch *after* `0.4.0`), and
buys nothing a real prerelease identifier doesn't already give for free. The
suffix is URL-safe as a `/spec/<version>` path segment and a
`spec/v<version>` git tag suffix without escaping, since hyphen and
dot are unreserved in both.

The field set may still change between pre-releases: a field added in
`0.4.0-alpha.1` may be removed again in `0.4.0-alpha.2` before `0.4.0` ships.
The drift test still requires this document and `scripts/change_schema.rb`
to agree exactly at every pre-release step; the suffix only marks that the
target isn't final, it never relaxes doc/code agreement. The Major/Minor/
Patch classification above is decided against the last *stable* release and
fixed once the target number is chosen; the pre-release suffix is orthogonal
to it. The changelog below records shipped (stable) versions only: a
pre-release's intermediate churn earns no permanent entry, and a version's
eventual changelog entry describes its net field-set delta relative to the
prior stable release, not each alpha/beta iteration along the way.

Pre-release schema versions are not deployed to the public
`changefabric.org` site; iterate on a branch (tagging each floated
pre-release you actually want a consumer to be able to pin, same
`spec/v<version>` convention) and only merge the stable version to
`main`, which is what the site and its `/spec` index track.

A stable version is released by pushing `spec/v<version>` from `main`, which
publishes a GitHub Release carrying that version's `CHANGELOG.md` section and
this document as an asset. Merging to `main` releases nothing on its own, and
the live site is deployed separately by its own tag. The full model, including
why the earlier `change-schema/v<version>` prefix was retired, is the repo's
root `RELEASING.md`.

### Changelog

- 0.1.0: initial pre-release specification, dogfooded end to end against real
  consumer repos before its first tagged release. Consolidates the mechanical
  config (formerly a separate `.cf/change.yml`) and the governance policy
  into the single `CHANGE.md` frontmatter, with `change_config:` and
  `change_policy:` blocks. Includes, from that dogfooding: authenticated
  browserless checks and Figma visual alignment (`routes[]` as a mapping with
  `path`/`auth`/`figma`, a lane-level `auth:` login flow, a `figma:` pixel-diff
  block); `boot.env_file` to source a compose `build.args:` entry's `${VAR}`
  interpolation into `boot.up`'s subprocess environment; and
  `lanes.browserless.auth.steps[]`, a multi-step login (each step with its own
  `url`, `fields[]`, `submit_selector`, `wait_for_selector`, `timeout_ms`),
  covering a login needing more than one form (an OTP flow: submit an email,
  then a code from a second form), a field's value resolved from `env` or a
  `code_source` that polls an HTTP endpoint live rather than ever reading,
  storing, or logging the code on the host.
- 0.2.0: `change_config.profiles`, named deploy-target overrides (a local
  Docker stack, a real staging or production deployment) sharing one audit
  surface instead of a separate `CHANGE.<env>.md` per environment. A profile
  may set `project`, `boot.*`, and a lane's `enabled`/`base_url`, deep-merged
  over the base `change_config`; `default_profile` and `change_run.rb
  --profile NAME` select one. `change_policy.promotion.<ref>.profile`
  scopes that branch's gate to one named profile's own recorded pass, so a
  passing `staging` run never satisfies a `production` promotion gate.
- 0.3.0: `change_config.lanes.<lane>.basic_auth.username_env`/`.password_env`
  (and the matching profile override) for a browser lane (`a11y`,
  `browserless`) hitting a target gated by HTTP Basic Auth. Names of
  environment variables, never real values, the same indirection
  `browserless.auth.email_env`/`password_env` already uses. Answered via
  Puppeteer's `page.authenticate()`, never by embedding credentials in the
  url: a `https://user:pass@host` url loads fine, but the Fetch spec forbids
  constructing a `Request` from a url carrying credentials, so any
  same-origin `fetch()` the loaded page's own JS makes (a framework's Server
  Action, an RSC navigation) throws and crashes the page. Setting `basic_auth`
  on a non-browser lane (`k6`, `zap`), at the base config or in a profile
  override, is rejected at load: neither lane reads it, so silently accepting
  it would be a credential the config author believes is doing something.
  Also adds top-level `spec_version`, compared against the installed
  toolkit's `ChangeSchema::VERSION` at every config load; a mismatch never
  blocks a run but surfaces a named warning (`doctor`, and the top of a real
  sweep) instead of a field silently not doing what the file's author
  expected.
- 0.3.1: documentation-only, no field-set change. Adds the pre-release
  identifier convention above (`-alpha.N`/`-beta.N`, SemVer 2.0.0), and notes
  in `spec_version_mismatch`'s warning when either side of a mismatch is a
  pre-release schema, since that class of skew (a field set still actively
  changing) is different from a skew between two stable releases.
- 0.4.0: `change_config.apps`, a registry of the several genuinely different
  apps one monorepo contains, each with its own config file (conventionally
  `<app-dir>/CHANGE.app.yml`) carrying its own `boot`/`lanes`/`profiles`. This
  is the axis `profiles` (0.2.0) deliberately does not cover: a profile
  changes *where* one audit runs, never *what* it audits, so a second app
  with different routes, a different boot, and no auth at all cannot be
  expressed as a profile. An app file's only accepted top-level key is
  `change_config:`; `change_policy:` stays repo-wide in the root `CHANGE.md`,
  since duplicating governance per app is the drift this design exists to
  prevent. Repo-relative paths and boot commands in an app file resolve
  against the repo root, not the app's own directory. A bare `change_run.rb
  all` sweeps every registered enabled app and passes only if all of them
  pass; `--app NAME` (repeatable) narrows it and composes with `--profile`,
  which stays a per-app deploy-target selector. The gate record for a head
  SHA now carries a per-app map and merges across separate `--app` runs
  instead of overwriting, with the pre-existing top-level `scope`/`status`
  retained as the aggregate. `change_policy.promotion.<ref>.apps`
  restricts which apps' passes gate a branch; omitted, every registered
  enabled app is required, and deliberately not a diff-derived "affected
  apps" set, since the merge guard fails open on anything it cannot
  determine and a gate whose strictness silently shrinks on an indeterminate
  diff is not a gate. Fully additive: a `CHANGE.md` with no `apps:` key
  parses, runs, reports, and gates exactly as it did under 0.3.1. When
  `apps:` is present the root may not also declare its own
  `boot`/`lanes`/`profiles`, since a root that is simultaneously a registry
  and an app makes `--app` and `promotion.<ref>.profile` ambiguous, so
  adopting the monorepo shape is a verbatim move of the existing block into
  one app file.
  Also, from auditing a real consumer repo's single-origin ZAP scope across
  four profiles: `change_config.lanes.zap.targets` entries may now be
  relative and resolve against the lane base url, exactly as `a11y.routes`
  and `browserless.routes` already do, so a multi-path ZAP scope is
  profile-portable instead of pinning every profile to one committed host;
  an absolute entry behaves exactly as before.
  `change_config.profiles.<profile>.lanes.zap.targets` restates a scope
  spanning two genuinely distinct services per profile, the one case
  relative paths cannot express; `targets` is rejected in a profile override
  of any lane but `zap`, which is the only lane that reads it.
  `change_config.rb doctor` now prints each enabled lane's resolved target
  and warns when an absolute lane literal's host differs from the resolved
  profile's `boot.target_url` host, which catches at authoring time the
  silent mismatch that previously only surfaced as one lane auditing the
  wrong deployment. The report meta and the gate record now carry the
  resolved profile and target, not just the requested profile, so a report
  states which deployment it actually audited. `change_run.rb --target-url
  URL` and `--health-url URL` override the resolved boot target at
  invocation time, so an ephemeral preview deployment's url never has to be
  committed and hand-edited.
- 0.5.0: `contributors_team`, the third top-level block, is documented for the
  first time and gains `contributors_team.artifacts`, the team's shared
  findings-artifact area. Its presence turns on an optional final step of a
  sweep: the run's findings are rendered as a self-contained static HTML page
  carrying the contributor and git context, every lane's findings, the
  browserless lane's full-page screenshots and one recording per viewport, and
  one annotated PDF per viewport, and the bundle is uploaded to a private S3
  bucket served through CloudFront with the team index page rebuilt from a
  DynamoDB listing. Fully additive and default off: a `CHANGE.md` with no
  `artifacts:` block captures no media, builds no bundle, uploads nothing, and
  audits, reports, and gates byte for byte as it did under 0.4.0. Publishing is
  best effort and reported separately from the gate, since the four audit lanes
  are the release decision and the artifact is the evidence attached to it. No
  field here is a credential: `basic_auth` names an SSM SecureString parameter
  and a 1Password reference, and the CloudFront function that enforces HTTP
  Basic Auth carries only the SHA-256 digest of that credential, because a
  CloudFront function has no network access and cannot fetch a secret at
  request time. The first three fields (`team_id`, `public_key_ed25519`,
  `contributors[]`) are not new to the code, which has always read them; naming
  them here closes the gap where the registry covered only two of the three
  frontmatter blocks.
- 0.6.0: `contributors_team.organization`, `contributors_team.team`, and
  `contributors_team.platform` replace `contributors_team.artifacts` as the way
  a repo says where its findings artifacts go. The destination is no longer a
  bucket the team provisioned for itself; it is a hosted artifacts service, and
  publishing to it is three HTTP calls (declare the run and its files, PUT each
  file to the presigned URL that comes back, say it finished) authenticated by a
  team API key and nothing else. The client that does it carries no AWS SDK, no
  AWS credential, no bucket name, and no key prefix, because the service assigns
  the prefix, records the run, lists it on the team page, and enforces who may
  open it. `key_prefix` accordingly leaves the run manifest: a client that
  invented one would be asserting a location it has no authority over.
  `cf_artifacts_init.rb` and the per-team CloudFront Basic Auth function it
  compiled a digest into are deleted, since provisioning is now one shared
  service rather than a script run once per team. `cf_team_join.rb --platform`
  is the new second credential type, storing a team API key in the macOS
  Keychain under service `change-fabric-platform`, account
  `<organization>/<team>`, so the key lives in neither the repo nor the shell.
  `contributors_team.artifacts` is deprecated, not removed: its fields still
  parse and a repo carrying them still resolves a configuration and still builds
  its bundle, `platform:` wins whenever both are present, and the legacy block is
  removed at 0.7.0. Everything else holds: still default off, still fully
  additive, and still best effort, so a publish that fails is a named warning on
  a run whose verdict the four audit lanes alone decided.
- 0.8.0: `change_config.profiles.<profile>.lanes.browserless.auth.*` lets a
  profile override the browserless login flow, deep-merged field by field
  over the base `browserless.auth` block. `PROFILE_LANE_KEYS` already treats
  `zap.targets` as an exception to "a profile changes where, never what"; a
  login url and its credential env vars are the same kind of exception, how a
  profile's environment is reached rather than what gets audited once the
  login succeeds. Rejected on every other lane (including a11y, which drives
  a real browser page too but only ever reads `basic_auth`, never a
  multi-step login) with the same message shape `basic_auth`'s own
  lane guard already uses. Not related to the `contributors_team.artifacts`
  removal reserved for 0.7.0 above; that field set is untouched here.
- 0.9.0: trunk + tag releases. `change_policy.promotion` accepts a
  `tag:`-prefixed key (`tag:staging/v*`) alongside branch keys, in the same
  map, so a repo with one trunk and no long-lived environment branches can
  gate a release tag exactly as a branch-per-environment repo gates a merge.
  `change_policy.protected_refs` names branches and `tag:<glob>` patterns
  together, unioned with `protected_branches` (retained, unchanged). Every
  field a branch rule carries means the same thing on a tag rule; two new
  fields, `require_trunk_ancestor` and `require_prior_tag`, restore what
  branch topology encodes structurally (a commit's promotion order and
  provenance) for a topology that has to state it instead.
  `change_policy.promotion.<ref>.environment` is a human label for a
  promotion target, used in deny messages and `doctor` output.
  `change_tag_guard.rb`, a new `PreToolUse` hook, gates the tag *push* (a
  matching `git push`, or `gh release create`), sharing its gate question
  with `change_merge_guard.rb` through the new `ChangeGateCheck`.
  `change_run.rb all --for-tag <tagname>` resolves a tag against its
  matching rules and sweeps the right profile(s) against the right commit;
  `change_run.rb gate-status [--ref REF]` answers, read-only, whether a ref's
  matching rules are already satisfied. A repo with no `tag:` key anywhere is
  bit-for-bit unaffected: no new field is required, no existing accessor's
  contract changes, and `change_tag_guard.rb` never fires.
- 0.10.0: `testcases`, a fifth lane, and the fields that point it at committed
  regression cases. `change_config.lanes.testcases.suites` is a list of globs
  naming sidecar suite files that live beside the code they test; cases are
  never inline in `CHANGE.md`, and the suite file carries its own schema, its
  own doc (`skills/testcases/reference/suite-file-spec.md`) and its own drift
  test, because it is a different document with a different lifecycle and a
  new step verb should not need a `CHANGE.md` spec bump. `tags` selects which
  cases run and `gate_tags` selects which may fail the gate; omitted, every
  case gates, since a test case that cannot fail the build is a comment.
  `viewport.*`, `timeout_ms` and the full `auth.*` login block (the same shape
  `browserless.auth` already defines, because a case behind a login has to get
  through the same login) complete the lane, and a profile may override
  exactly `base_url`, `basic_auth.*` and `auth.*`, the same where-not-what rule
  0.8.0 already applied to `browserless.auth`. `targets` is deliberately not
  accepted: the lane reads no target list, and a scope nothing reads is worse
  than no scope. `change_policy.promotion.<ref>.require_testcases` lets a
  branch additionally require the recorded comprehensive pass to carry a
  passing `testcases` lane, which `require_change_pass` alone does not ask.
  This version also documents four fields that were already live and
  undocumented, which is the drift the registry exists to prevent:
  `lanes.<lane>.wait_for.*` (the explicit per-route readiness contract that
  replaced a bare `networkidle2` timing heuristic, including
  `browserless.routes[].wait_for`), `lanes.<lane>.retries` (an opt-in retry
  budget, 0 by default, recording `flaky` beside a real status rather than
  laundering a retried pass into a clean one),
  `lanes.browserless.cell_isolation` (a fresh browser context per
  viewport-by-route cell, so a cell cannot inherit its neighbour's cookies or
  scroll position), and `lanes.browserless.locale` (a pinned locale, so a
  rendering does not depend on whichever machine ran the sweep). Fully
  additive: a `CHANGE.md` with no `testcases:` lane parses, runs, reports and
  gates exactly as it did under 0.9.0.
- 0.12.0: `inbox_root`, the second top-level field outside both
  `change_config:` and `change_policy:` (after `spec_version`), letting a repo
  point `cf:inbox`'s agent-handoff state (roster, per-role inboxes, the
  ledger) at a shared directory instead of its own zero-config default. Read
  directly from the frontmatter by `InboxPaths`, never through `ChangeConfig`,
  so it neither validates against nor affects either governed block; a repo
  with no `CHANGE.md` at all still resolves a default root. See
  `skills/inbox/SKILL.md`.
- 0.13.0: `change_config.design`, per-project design governance. Names the
  canonical `tokens.css`, an optional Figma file URL (validated as one), the
  committed Figma variables snapshot, Code Connect opt-in, per-area parity
  (`must_match`, `intentional` with a required reason, `unreviewed`), roast
  settings (auto, target, rounds, a `max_usd` ceiling defaulting to 2.00,
  model), and `critic_rounds` (1 to 5). Fully additive: a `CHANGE.md` with no
  `design:` block parses and runs exactly as it did under 0.12.0.
- 0.14.0: `change_policy.gate.require_on` (`every_merge` or `promotion`) and
  `change_policy.gate.trunk` (default `main`). Under `promotion`, a PR merge
  into trunk is not gated on cf:change; branch-to-branch promotions and every
  `tag:` rule still are. Fully additive: an absent field means `every_merge`,
  exactly the 0.13.0 behavior. Example:

  ```yaml
  change_policy:
    gate:
      require_on: promotion
      trunk: main
  ```
- 0.15.0: `change_config.boot.add_hosts` and
  `change_config.boot.ignore_https_errors`, each overridable per profile, so a
  local profile can describe its HTTPS dev host behind a host reverse proxy
  once. cf:change's browser lanes and `change_flow_run.rb --profile` (cf:qa)
  read them. Fully additive: absent fields mean no extra host mappings and
  normal certificate checks, exactly the 0.14.0 behavior. Example:

  ```yaml
  change_config:
    profiles:
      local:
        boot:
          target_url: https://app.local.example.test
          add_hosts: ["app.local.example.test:host-gateway"]
          ignore_https_errors: true
  ```
- 0.15.1: documentation only, no field-set change. The
  `contributors_team.platform.media.video_fps` row now describes the
  screencast-sampled recording: the rate the sampler ticks at and the rate the
  frames are encoded into an mp4, with the per-viewport frame and byte caps.
- 0.16.0: adds the optional `change_config.lanes.testcases.launch_args`, a list
  of Chromium flags (each starting with `--`) the testcases lane and a cf:qa
  flow launch their browser with. Additive; nothing else changes. Example:
  ```yaml
  change_config:
    lanes:
      testcases:
        suites: ["qa/*.cf-testcases.yml"]
        launch_args: ["--disable-features=LocalNetworkAccessChecks"]
  ```
- 0.17.0: breaking. `boot.up` and `boot.down` run with a minimal
  environment (`PATH`, `HOME`, `DOCKER_HOST`, `TERM`, the `CF_CHANGE_*`
  values) plus the names declared in the new `change_config.boot.env`; values
  come from the environment first, then `boot.env_file`, which is now a value
  source only. A missing name stops the run, naming every missing variable.
  Adds the optional `change_config.boot.timeout_seconds`. Boot steps that
  differ from the base branch need a human approval per commit
  (`change_approve.rb`), and gate records carry a `trust` manifest the merge
  and tag guards verify; a pre-0.17.0 record needs a re-run. See "Host-run
  steps" and "Migrating from 0.16" above. Also adds the host-run `command`
  lane (`change_config.lanes.command.commands[]`: `name`, `run`, `env`,
  `timeout_seconds`, `artifacts`, `profiles`, `retries`), under the same trust
  and environment rules, each entry its own trust step `command:<name>`.
- 0.18.0: additive. Adds `change_config.design.targets.<target>` (`app`,
  `source`, `theme`, `components`, `kit`, `output`, `reference.base_url`,
  `reference.routes[].path`, `reference.routes[].mask`, `reference.auth`) and
  `change_config.design.default_target`, so each app in a monorepo can name
  its own live design system, kit package and reference app. The flat design
  keys remain shorthand for one target named `default`; mixing flat `tokens`
  or `tailwind` with `targets` is an error. See "Migrating from 0.17".
- 0.19.0: additive. Adds `change_config.execution` (`ledger_dir`,
  `adapters.<adapter>` with `kind`, `repo`, `trigger_label`,
  `label_after_create`, `bot_login`, `design_ref`, `ask_markers`,
  `failure_markers`), `change_config.outbound` (`spend_usd_cap`,
  `hold_flush_minutes`, `stale_hold_hours`, `roast_target`, `roast_rounds`,
  `templates`, `channels.<channel>`), `change_config.trackers.<tracker>`
  (`kind`, `site`, `provider`, `project`) and `change_policy.trackers.<tracker>`
  (`states`, `transitions`, typed `evidence`, `handoffs` by role, schema-fixed
  `locks`), so plan phases can run outside the harness through one outbound
  send path with a per-project tracker workflow. Nothing existing changes.
- 0.21.0: additive. Adds `change_config.lanes.testcases.parallel` (integer 1
  to 10, default 1): the testcases lane now runs each case in its own
  browserless call, up to that many at once. The suite files the lane loads
  gain their own `suite_version` (see the suite-file spec); suites with
  unknown keys now fail to load.
- 0.22.0: additive. Adds `change_config.lanes.testcases.personas`, named
  logins in the `auth` block's shape. Each persona logs in once per run and
  its session is seeded into each case that names it (suite_version 3
  `cases[].persona`). Two suite files declaring the same `suite` id now fail
  to load.
- 0.23.0: additive. Adds `change_config.lanes.command.commands[].trust_paths`.
  A command entry's trust digest now covers the content of the repo files its
  `run` names and its `trust_paths` match, so editing one needs approval like
  editing the entry. Every command entry's digest changes once.
- 0.24.0: additive. Adds `change_config.delivery` (flag adapters speaking
  cf.flags/1, metric sources, cohorts, verdict sources, and rollouts with
  ordered stages, optionally in a per-flag `delivery/<flag>.yml`) and
  `change_policy.delivery` (absolute guards, pacing, human checkpoints, and
  a flag-off-first breach response with roast-gated, time-boxed triage).
  Validated with schema-fixed floors and reported by `doctor`.
- 0.25.0: additive. Adds `change_policy.require_approval_proof` (`local` or
  `remote`). The merge and tag gates verify every approval and override
  proof offline; unset, a record with no proof still passes with a warning.
- 0.26.0: additive. Adds the `passkey` level to
  `change_policy.require_approval_proof`, `change_policy.approval_pins`
  (`receipt_key_fingerprint`, `rp_id`) and
  `change_policy.admin_bypass.carve_out_paths`. Approval policy is read from
  the default branch or PR base, and run-time trust verifies proofs.
- 0.27.0: lowers the outbound roast floor. `change_config.outbound.roast_target`
  is now 8 to 10 (default 8), `roast_rounds` 1 to 5 (default 5), and the
  triage diagnosis roast gate `min_score` floor is 8. Open P1s at the stop go
  through the local P1 pass, not another roast.
- 0.28.0: additive. The merge guard enforces
  `change_policy.admin_bypass.carve_out_paths`: a carve-out PR merges only at
  a phone-approved head with `--match-head-commit`. No new field.
- 0.29.0: additive. Adds the bounded prod runner blocks:
  `change_config.runners`, `backups`, `maintenance` and `operations`, and
  `change_policy.prod_guard`, validated with schema-fixed floors (both approval
  factors with a remote proof, PITR of at least 72 hours, a 7 day probe age, a
  maintenance exit, a backup and a window or reasoned opt-out on every op).
  `doctor` reports ops by class, opt-outs, missing probes and a hand-edited
  `cf-prod.yml`.
- 0.30.0: additive. Backup providers and the restore probe for the bounded prod
  runner. Adds `change_config.backups.<backup>.snapshot` (the snapshot command
  for `pg_dump_s3` and `command` backups) and
  `change_config.backups.<backup>.restore_probe.oidc_roles.<profile>` (the roles
  the generated weekly `cf-restore-probe.yml` assumes). The runner refuses an
  op on PITR under 72 hours, a failed or stale probe, or a snapshot that fails
  verify.
- 0.31.0: additive. Maintenance windows for the bounded prod runner. Adds
  `change_config.runners.<runner>.reconcile_role` (the role the generated
  `cf-prod-reconcile.yml` assumes). The runner waits for a window, refuses an
  op whose hard budget (enter, verify twice, op, op verify and exit timeouts) does
  not fit what is left of it, writes a durable lease, and always runs exit.
  `maintenance.verify` is now read as exit 0 while maintenance is on.
- 0.32.0: additive. `change_config.lanes.browserless.routes[].states[]` (`name`,
  `click`, `ready`, `watch`, `tolerance_px`, `timeout_ms`): the browserless lane
  reaches each named state from a fresh load and fails a watched element that
  moved or resized, a state that cannot be reached, or horizontal overflow in
  the state.
- 0.33.0: additive. `change_config.operations.<op>.row_threshold`: the row
  estimate above which a statement run under an autopilot needs a verified
  recovery artifact (default 1000).
- 0.34.0: additive. Testcase suites gain `suite_version: 8`: the step options
  `timing` and `timing_from` grade a wait as pass, warn or fail on its measured
  time, and a case with a timed step may not retry. Findings gain a `step_ms`
  column in the CSV and Markdown report. No `change_config` field changes.
- 0.35.0: additive. Top-level `scheduled_lanes`: lanes run on a cadence or on
  request by `scripts/scheduled_lane.rb`, with a `cf-lane-result/1` result
  contract, an optional one-flag-at-a-time matrix through repo-declared adapter
  commands, and issue, release-comment and chat sinks. No `change_config` field
  changes.
- 0.36.0: enforcement only, no new field. The repo-root `CHANGE.md` and every
  app config `change_config.apps` registers are implicit carve-out paths in
  every gated repo, listed or not; `carve_out_paths` adds to them. An
  autopilot never waives them.
- 0.37.0: additive. `change_config.lanes.testcases.mode` (`suite` or
  `playwright`), `playwright.config`, `playwright.grep` and `trust_paths`: the
  testcases lane can run the project's own Playwright suite on host Node
  against the pinned browser over CDP. YAML suite mode is unchanged and stays
  the default.
- 0.39.0: additive. `change_config.test_quality.risky_paths`: an optional list
  of repo-relative globs a repo declares risky. Report-only; a `CHANGE.md` with
  no `test_quality` block is unaffected.
- 0.40.0: additive. `change_policy.required_checks` and
  `change_policy.required_check_app_id`: the merge guard and the ready bar
  require GitHub CI green at the exact head (the latest check run of each
  required context, at that sha, from the required app, concluded success).
  Each context counts only from the workflow file
  `required_check_workflows` pins for it, and a protection entry's own
  `app_id` is honored. The contexts are branch protection's joined with
  `required_checks`; when
  neither names one the check is skipped. An unreadable protection with the
  key absent denies; `required_checks: []` opts out.
- 0.41.0: additive. `change_policy.approvers`: a list of
  `{id, rp_id, receipt_key_fingerprint}`, one per approval console. Any listed
  approver's receipt satisfies the gate. Mutually exclusive with
  `approval_pins`, which stays valid as the one-approver shorthand. A toolkit
  older than this schema refuses every approval in a repo that lists them, so
  update every install before switching.
