# Changelog

The release history of the **CHANGE.md frontmatter specification**, the schema
carried by `ChangeSchema::VERSION` in `scripts/change_schema.rb` and mirrored by
the "Schema version" line at the top of
`skills/change/reference/CHANGE-frontmatter-spec.md`.

This is not the version of the cf skills toolkit. That one is carried by the
repo's `skills/v*` release tags, has no file in the tree, and moves on its own
schedule: a toolkit release usually changes no schema field at all, and a schema
release is often a small part of a much larger toolkit release.

Every version below has a frozen, permanently addressable rendering at
`https://www.changefabric.org/spec/<version>`, plus its raw markdown at
`/spec/<version>.md`. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the schema follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html) as scoped to the
field set: major for a removed, renamed or newly required field, minor for a new
optional field, patch for a documentation-only clarification.

## [0.41.0] - 2026-12-22

Several approvers. Additive: the new field is optional and `approval_pins`
stays valid.

### Added

- `change_policy.approvers`: a non-empty list of
  `{id, rp_id, receipt_key_fingerprint}`, one per approval console, each field
  unique across the list. A receipt from any listed approver satisfies the
  gate. It satisfies `require_approval_proof: passkey` in place of
  `approval_pins`; setting both is a schema error every guard refuses. It
  requires `require_approval_proof: passkey`. Until
  the toolkit verifies several approvers, a repo that lists `approvers` has
  every approval refused, so switch only after installing that release.

## [0.40.0] - 2026-12-09

GitHub CI at the exact head. Additive: both fields are optional. The merge
guard now requires CI wherever branch protection or `required_checks` names a
required context; a repo where neither names one is unaffected. A repo whose
branch protection the merging token cannot read must declare `required_checks`
(or `[]` to opt out).

### Added

- `change_policy.required_checks`: the check run names GitHub CI must pass at
  the exact head. The merge guard denies a merge into a protected branch (plain,
  `--admin` or `--auto`) unless the latest check run of each, joined with the
  base branch protection's required contexts, at exactly the head sha and from
  the required app, concluded success, and the PR head has not moved since. The
  ready bar applies the same rule. A `ci_local` PASS never counts.
- `change_policy.required_check_app_id`: the GitHub App whose check runs count,
  15368 (GitHub Actions) by default. A branch protection entry's own app id
  wins where it names one.
- `change_policy.required_check_workflows`: a map of required context to the
  workflow file whose run alone may satisfy it. Every workflow posts as GitHub
  Actions, so this stops a workflow a PR adds from hiding a red required run
  behind a later green one. A required context with no pin denies.

## [0.39.0] - 2026-12-02

Risky paths declaration. Additive: the new field is optional and report-only.

### Added

- `change_config.test_quality.risky_paths`: a list of repo-relative globs (no
  absolute path, no `..` segment, no backslash) a repo declares risky, such as
  auth, money and
  data migrations. `test_signals.rb risk` reports the changed paths that match.
  Nothing blocks on it, and an unknown key under `test_quality` is a config
  error.

## [0.38.0] - 2026-11-28

YAML test-case suites are deprecated. No field is added or removed.

### Deprecated

- The `*.cf-testcases.yml` suite format and the `suites`, `gate_tags`, `tags`
  and `personas` fields of `change_config.lanes.testcases`. They are removed in
  skills release 0.62.0. Doctor and the lane warn on every suite file, and
  `cf:testcases migrate` converts a repo to Playwright specs with a base-versus-head
  parity proof. This is the first deliberate break of the promise that an older
  suite file always loads.

## [0.37.0] - 2026-11-28

Playwright mode for the testcases lane. Additive: every new field is optional.

### Added

- `change_config.lanes.testcases.mode`: `suite` (the default, YAML suite files)
  or `playwright`, the project's own Playwright suite. In `playwright` mode the
  runner is host Node, the browser is the pinned browserless container reached
  over CDP, and each test becomes a finding. A dated `quarantine` annotation
  shields a flaky test until its `until` date.
- `change_config.lanes.testcases.playwright.config` and `.grep`: the Playwright
  config path and a tag expression.
- `change_config.lanes.testcases.trust_paths`: the paths that must cover the
  Playwright config and the specs, or the lane refuses to run project code.

## [0.36.0] - 2026-11-25

Policy files are always carve-outs. No CHANGE.md field changes.

### Changed

- The merge guard treats the repo-root `CHANGE.md` and every app config that
  `change_config.apps` registers as carve-out paths in every gated repo, even
  when `change_policy.admin_bypass.carve_out_paths` is unset. A PR touching one
  merges only at a phone-approved head, and an autopilot never waives it.
  Explicit `carve_out_paths` add to this set.

## [0.35.0] - 2026-11-25

Scheduled lanes. Additive for CHANGE.md: the new field is optional and outside
`change_config`.

### Added

- A top-level `scheduled_lanes` list: lanes run on a cadence or on request by
  `scripts/scheduled_lane.rb`, each with a `run` command, a required
  `result_file` graded under the `cf-lane-result/1` contract, a required
  `timeout_minutes`, an optional `deployed_sha_cmd`, an optional one-flag-at-a-time
  `matrix` driven by repo-declared adapter commands, and `sinks` (`github_issue`,
  `release_comment`, `chat_dm`).

## [0.34.0] - 2026-11-25

Timed testcase steps. Additive for CHANGE.md: no `change_config` field changes.

### Added

- Testcase suites at `suite_version: 8`: the step options `timing` (`warn_ms`,
  `fail_ms`) and `timing_from` grade a wait as pass, warn or fail on its
  measured time. A timed wait's timeout defaults to `fail_ms + 60000`, and a
  case with a timed step may not set `retries`.
- A `step_ms` column in the findings CSV and the Markdown report.

## [0.33.0] - 2026-11-24

Per-operation row threshold for the prod runner. Additive for CHANGE.md: the new
field is optional.

### Added

- `change_config.operations.<op>.row_threshold`: a positive integer, default
  1000. Under an autopilot, a statement estimated to touch more rows needs a
  verified recovery artifact before it runs.

## [0.32.0] - 2026-11-22

Route states for the browserless lane. Additive for CHANGE.md: every new field
is optional.

### Added

- `change_config.lanes.browserless.routes[].states[]` with `name`, `click`,
  `ready`, `watch`, `tolerance_px` and `timeout_ms`. Each state is reached from
  a fresh load; the lane fails a watched element that moved or resized, a state
  that cannot be reached, and horizontal overflow in the state.
- `scripts/change_route_states.rb`: config normalization, the in-page reader and
  the host-side grading.

## [0.31.0] - 2026-11-20

Maintenance windows and the lease reconciler. Additive for CHANGE.md: the new
field is optional.

### Added

- `change_config.runners.<runner>.reconcile_role`.
- `scripts/change_maintenance.rb`: window evaluation (cron, duration, time
  zone), the hard window budget, an op runner that writes a durable lease,
  journals `launching` before the op and always runs maintenance exit, and the
  reconciler that exits an expired lease only when no mutation started.
- `scripts/change_reconcile_gen.rb` generates `.github/workflows/cf-prod-reconcile.yml`
  (every 10 minutes); `doctor` flags a hand edit and a missing role.

### Changed

- `maintenance.verify` is read as exit 0 while maintenance is on.

## [0.30.0] - 2026-11-20

Backup providers and the restore probe. Additive for CHANGE.md: both new
fields are optional.

### Added

- `change_config.backups.<backup>.snapshot` (required for `pg_dump_s3` and
  `command` backups, which have no provider API to snapshot through) and
  `change_config.backups.<backup>.restore_probe.oidc_roles.<profile>`.
- `scripts/change_backup.rb`: snapshot, verify, PITR window and restore probe
  for `rds_snapshot`, `aurora_snapshot`, `pg_dump_s3`, `command` and `fixture`
  backups, and the gate that refuses PITR under 72 hours (or unprovable), a
  probe older than 7 days or failed, and a snapshot that fails verify or is
  older than 15 minutes.
- `scripts/change_backup_probe_gen.rb` generates the weekly
  `.github/workflows/cf-restore-probe.yml`; `doctor` flags a hand edit and a
  probe no workflow runs.

## [0.29.0] - 2026-11-20

Bounded prod runner keys. Additive for CHANGE.md: a file with none of the new
blocks is unaffected.

### Added

- `change_config.runners`, `backups`, `maintenance` and `operations`, and
  `change_policy.prod_guard`, validated by `scripts/change_prod_schema.rb`.
  Floors: both approval factors (passkey with user verification and TOTP) with
  a remote proof, PITR of at least 72 hours, a restore probe no older than 7
  days, a maintenance exit and verify whenever there is an enter, a backup on
  every op, a window or a reasoned `online_safe` opt-out on every op, typed
  params with anchored patterns, argv placeholders only from declared params,
  and one op at a time.
- `doctor` lists ops by class, flags every `online_safe` opt-out and every
  backup with no restore probe, and flags a hand-edited `cf-prod.yml`.

## [0.28.0] - 2026-11-20

Carve-out enforcement. Additive for CHANGE.md: no new field.

### Changed

- The merge guard enforces `change_policy.admin_bypass.carve_out_paths`. A PR
  with a changed file (either name of a rename) in the list, read from the PR
  base, merges only with a phone-approved carve-out receipt for its exact head
  and `--match-head-commit <sha>`. A gh error or a PR of 3000 or more files
  fails closed.

## [0.27.0] - 2026-11-19

Outbound roast floor lowered to 8. Additive for CHANGE.md: every value valid
before stays valid.

### Changed

- `change_config.outbound.roast_target` is now from 8 to 10 (default 8, was 9
  to 10), and `roast_rounds` from 1 to 5 (default 5, was 1 to 4).
- The triage diagnosis roast gate (`on_breach.triage.gate.min_score`) floor is
  now 8 (was 9). The default stays 9.
- A held outbound message's open P1s go through the local P1 pass and the
  message is scanned again, never roasted again.

## [0.26.0] - 2026-11-19

Passkey approvals and a pinned trust root. Additive for CHANGE.md.

### Added

- `passkey` level for `change_policy.require_approval_proof`: only a phone
  passkey approval with a console receipt stands. An override also needs a
  reason of 20 or more characters and a receipt under 24h old when used.
- `change_policy.approval_pins` (`receipt_key_fingerprint`, `rp_id`): the
  local pins must match, or every proof is refused.
- `change_policy.admin_bypass.carve_out_paths`: the carve-out glob list.
- The approval policy is read from the default branch (or PR base) after an
  explicit fetch and an origin repo check, failing closed. Run-time trust
  verifies approval and override proofs before any host step runs.

## [0.25.0] - 2026-11-19

Approval proofs at the release gates. Additive for CHANGE.md.

### Added

- `change_policy.require_approval_proof` (`local` or `remote`). The merge and
  tag gates verify every stored approval and override proof offline. `local`
  refuses a record without a proof; `remote` also requires a signed approval
  console receipt. An invalid or sync-conflicted proof is refused at every
  setting, and unset keeps the compatibility window: a record with no proof
  still passes, with a warning.

## [0.24.0] - 2026-11-18

Progressive delivery: a flagged feature walks named cohorts under absolute
guards, and a breach turns the flag off first. The consumer's own worker runs
the controller; this release is the contract it reads. Additive for
CHANGE.md.

### Added

- `change_config.delivery`: flag adapters (`flags`, speaking cf.flags/1, with
  an `intents` queue and a `discover` command), metric sources (`metrics`),
  `cohorts` (`adapter_selector`, `hash`, `all`), `verdict_sources`, and
  `rollouts` with an `owner` and ordered `stages` ending at `everyone`. A
  rollout's `revision`, `stages` and `pacing` may live in a per-flag
  `delivery/<flag>.yml` named by `source:`.
- `change_policy.delivery`: `require_rollout` (declared; enforced later),
  `verdicts` freshness limits, `notify`, `one_way_door_paths`, and per
  rollout `guards`, `pacing`, `human_checkpoints` and `on_breach`.
- Schema-fixed floors: flag-off first, `everyone` always a human checkpoint,
  no automatic advance when money-affecting, a roast gate of at least 9, at
  most 2 fix attempts in 60 minutes, re-enable on the first internal cohort
  only, every page trigger on, telemetry at most 180s old, and a heartbeat
  gap of at most 10 minutes.
- `doctor` lists each rollout and flags missing owners, automatic advance on
  a money-affecting rollout, and fixture adapters on a production profile.

## [0.23.0] - 2026-11-18

A command lane entry's trust digest covers the repo files it runs. Additive for
CHANGE.md.

### Added

- `change_config.lanes.command.commands[].trust_paths`: repo-relative globs
  whose files fold into the entry's trust digest, for scripts the entry's own
  script sources.

### Changed

- A command entry's trust digest covers the content of each repo file named in
  its `run` string, and of each `trust_paths` match. A file that differs from
  the base branch, or exists on one side only, makes the entry a change that
  needs `change_approve.rb`, and the refusal names the files.
- Over 200 covered files or 5 MB, the entry cannot be verified: it never
  matches the base branch and runs only once approved.
- A `run` string that decides what runs only at run time (variable expansion,
  `$( )`, backticks, `~`, `PATH=`, `eval`, `sh -c`, a glob) cannot be verified unless the
  entry declares `trust_paths`, and runs only once approved. So does a `run`
  that names a repo file by absolute path or a file inside a submodule.
- Every command entry's digest changes once, so earlier approvals no longer
  match.

## [0.22.0] - 2026-11-18

Test cases as named personas: each logs in once per run and shares its
session with the cases that name it. Additive for CHANGE.md.

### Added

- `change_config.lanes.testcases.personas`: named logins, each the same block
  as `lanes.testcases.auth`, which stays the implicit `default` persona.
  `anonymous` never logs in. Suite files gain `cases[].persona` and
  `cases[].safe_retry` (suite version 3).
- When a case sees its session end, the persona logs in again exactly once,
  however many cases saw it, and the case resumes. An interrupted mutating step
  fails the case `auth_interrupted` unless it sets `safe_retry: true`.

### Changed

- The `default` persona logs in once per run, not once per case, so cases
  behind one login share a server-side session.
- Two suite files declaring the same `suite` id now fail to load.

## [0.21.0] - 2026-11-18

Long test-case suites: one browserless call per case, an opt-in parallel pool,
and versioned suite files. Additive for CHANGE.md; stricter for suite files.

### Added

- `change_config.lanes.testcases.parallel` (integer 1 to 10, default 1): how
  many test cases run at once. Each case now runs in its own browserless call
  with its own budget, so a long suite no longer hits one 115 second ceiling,
  and the report gives each case a duration.
- Suite files (the testcases lane's sidecar YAML, versioned separately from
  this spec) gain `suite_version` (suite version 2), `cases[].timeout_ms` and
  `cases[].safe_rerun`. A file declaring a newer suite version than the install
  reads fails with "pull and run ruby install.rb", and `doctor` prints the
  suite version the install reads.

### Changed

- Suite files with stray keys now fail. The loader rejects any unknown
  top-level or case key by name, and any key newer than the file's declared
  `suite_version`. Previously such keys were silently ignored. Installs older
  than this one still silently ignore `suite_version` and every newer key.
- A case with `retries` above zero must also set `safe_rerun: true` (and so
  `suite_version: 2`), because a rerun replays every action of the failed
  attempt.

## [0.20.0] - 2026-11-17

Lanes on a clock: named schedules that run the existing lanes against a
profile, an opt-in active ZAP scan, and promotion rules that require a recent
scheduled pass. Additive.

### Added

- `change_config.schedules.<schedule>` with `cron` (five-field, UTC),
  `profile`, `runner`, `lanes`, and the per-schedule overrides `zap.mode` and
  `k6.script`.
- `change_config.lanes.zap.mode`: `baseline` (passive, the default) or `full`.
  A per-PR lane accepts only `baseline`; `full` is an active scan, allowed only
  in a schedule override.
- `change_config.profiles.<profile>.allow_active_scan`: the per-profile opt-in
  every `full` schedule against that profile requires.
- `change_policy.promotion.<ref>.require_scheduled.<schedule>.max_age_days`: a
  promotion gated on a passing scheduled run no older than the limit.

## [0.19.0] - 2026-11-16

Plan phases run by an agent outside the harness, one outbound send path, and a
per-project tracker workflow. Additive.

### Added

- `change_config.execution` with `ledger_dir` and `adapters.<adapter>`
  (`kind`, `repo`, `trigger_label`, `label_after_create`, `bot_login`,
  `design_ref`, `ask_markers`, `failure_markers`).
- `change_config.outbound` with `spend_usd_cap` (at most 2.0),
  `hold_flush_minutes` (at most 15), `stale_hold_hours`, `roast_target` (at
  least 9), `roast_rounds` (at most 4), `templates` (`name@version`) and
  `channels.<channel>` (`deliver`, `provider`, `channel`, `tracker`).
- `change_config.trackers.<tracker>` with `kind`, `site`, `provider`,
  `project`.
- `change_policy.trackers.<tracker>` with `states`, `transitions.<event>`
  (`to`, `comment`, `evidence`), typed `evidence` (`deploy_run`, `check` from
  `command`, `plan` or `manual`), `handoffs.<state>` naming roles only, and
  `locks` fixed to false.

## [0.18.0] - 2026-11-13

Design targets: per-app design systems in a monorepo, built from the live
theme through a kit package instead of a copied token file. Additive.

### Added

- `change_config.design.targets.<target>` with `app`, `source`, `theme`,
  `components`, `kit`, `output` and `reference` (`base_url`, `routes[].path`,
  `routes[].mask`, `auth`).
- `change_config.design.default_target`.

### Changed

- A flat design block is read as one target named `default`. Setting flat
  `tokens` or `tailwind` together with `targets` is a config error.
- `reference.auth` accepts a login-driving lane name or a lane login-flow
  block whose secrets are env var names only.

## [0.17.0] - 2026-11-10

A host-run command lane for a project's own checks, and host-run steps (boot
and commands) run as the base branch defines them, with only the environment
they declare. A minor bump because the spec is still 0.x, but read
the Breaking section before upgrading.

### Breaking

- boot.up and boot.down run with a minimal environment (PATH, HOME,
  DOCKER_HOST, TERM) plus the names declared in the new boot.env key. Values
  come from the environment first, then boot.env_file. A missing name stops
  the run and names every missing variable. boot steps that differ from the
  base branch need a human approval per commit (change_approve.rb).
- A gate record written before 0.17.0 has no `trust` block, so it no longer
  satisfies the merge or tag gate for a commit that defines a boot step.
  Re-run `change_run.rb all` for that commit.

### Added

- `change_config.boot.env` (and its profile override): the variable names a
  boot step may see. Declared values are masked in captured output, reports
  and published media.
- `change_config.boot.timeout_seconds` (and its profile override): a limit for
  `boot.up` and for `boot.down`; on expiry the step's process group is killed.
- Base-branch trust: each boot step's digest is compared with the base
  branch's; a differing or new step runs only once
  `ruby ~/.claude/cf/bin/change_approve.rb <sha>` records a human approval for
  that commit. The gate record's manifest carries the digests and the guards
  verify them.
- Boot steps that would start a host daemon are refused at config load unless
  `CF_ALLOW_HOSTDAEMON=1`.
- `change_config.lanes.command`: a sixth, host-run lane for a project's own
  checks. Each entry in `commands[]` (`name`, `run`, `env`, `timeout_seconds`
  (required), `artifacts`, `profiles`, `retries`) passes or fails on its exit
  code, runs under the same base-branch trust and declared environment as
  boot, writes a masked transcript and its artifacts beside the report, and
  joins the same gate. Entries with `profiles` are skipped (as a pass) outside
  those profiles. Lane-level `retries`, `base_url`, `wait_for`, `basic_auth`,
  `auth` and `targets` are rejected; a profile may only set `enabled`.

### Changed

- `change_config.boot.env_file` is a value source only: its keys reach a boot
  step only when `boot.env` declares them. `boot.down` now reads it too.

## [0.16.0] - 2026-11-10

The testcases lane can launch its browser with extra Chromium flags.

### Added

- `change_config.lanes.testcases.launch_args`: a list of Chromium flags, each
  starting with `--`, passed to browserless as its `launch` args for every case
  the lane runs and for a cf:qa flow run with `--profile`. The motivating case
  is `--disable-features=LocalNetworkAccessChecks`, which lets a `code_source`
  fetch from the browser page reach a private address such as
  `host.docker.internal`.

## [0.15.1] - 2026-11-08

Documentation only: no field is added, removed, or changed in meaning.

### Changed

- `contributors_team.platform.media.video_fps` now documents the
  screencast-sampled recording: it is the rate the per-viewport sampler ticks
  at and the rate the frames are encoded into `video/<viewport>.mp4`, with
  frames capped at 300 or 24 MB per viewport and any drops reported.

## [0.15.0] - 2026-11-07

A profile can say how the browser container reaches a local HTTPS dev app
behind a reverse proxy on the host, so cf:change and cf:qa need no flags.

### Added

- `change_config.boot.add_hosts`: `HOST:TARGET` docker `--add-host` mappings
  (`TARGET` an IP or `host-gateway`) for the browser container.
- `change_config.boot.ignore_https_errors`: ignore a local dev CA's
  certificate errors. Refused unless `boot.target_url` is local; while on,
  every HTTPS request to a non-local host is aborted.
- Both are overridable under `change_config.profiles.<profile>.boot`.

## [0.14.0] - 2026-11-05

A repo can say when the cf:change gate applies to a PR merge: on every merge,
or only on environment promotions, where a PR merge into trunk is not one.

### Added

- `change_policy.gate.require_on`: `every_merge` (default, the 0.13.0
  behavior) or `promotion`. Under `promotion`, `change_merge_guard.rb` lets a
  PR merge into trunk through without a recorded cf:change pass, while merges
  between other protected branches and every `tag:` rule stay gated. Any
  other value is rejected with a message naming the field.
- `change_policy.gate.trunk`: the trunk branch `promotion` exempts, default
  `main`.

## [0.13.0] - 2026-10-29

A project can configure design governance in `CHANGE.md`: where its one
`tokens.css` lives, which Figma file it bridges to, which areas must match
that file, and what the design critics may spend.

### Added

- `change_config.design`: `tokens`, `tailwind`, `figma.url`,
  `figma.variables_snapshot`, `figma.code_connect`, `parity.default`,
  `parity.areas[].match`, `parity.areas[].status`, `parity.areas[].reason`,
  `roast.auto`, `roast.target`, `roast.rounds`, `roast.max_usd`,
  `roast.model`, and `critic_rounds`. Validated at config load: `figma.url`
  must parse as a Figma file URL, an `intentional` area needs a `reason`,
  `roast.target` is 0 to 10, `roast.rounds` at least 1, `roast.max_usd`
  greater than 0, `critic_rounds` 1 to 5, and unknown keys are rejected.
  Fully additive: a `CHANGE.md` with no `design:` block is unaffected.
- `roast.kind` accepts the text kinds `email`, `doc`, `pr`, and `post`
  besides `explainer`, `promo`, and `demo`; a storyboard `review.kind` stays
  video only.

## [0.12.0] - 2026-09-17

A project can point the agent-inbox handoff protocol at a shared root instead
of the shim's per-project default.

### Added

- `inbox_root`: an optional top-level key giving the absolute path where the
  `cf:inbox` handoff protocol (roster, per-role inboxes, ledger) stores its
  state. Read via `ChangeFrontmatter.parse_file`, not nested under
  `change_config:` or `change_policy:`, since it configures a capability that
  sits beside `cf:change` rather than a lane within it. Absent, the tool
  falls back to `INBOX_ROOT` in the environment, then a shim default keyed by
  the project's own path.

## [0.11.0] - 2026-09-15

The a11y lane accepts the same form-login block the browserless lane has
always taken, and a route that does not serve itself now fails instead of
warning.

### Added

- `change_config.lanes.a11y.auth.*`: the shorthand login
  (`login_url`, `email_env`, `password_env`, the three selectors,
  `wait_for_selector`, `timeout_ms`) and the explicit `steps[]` form, field
  for field the same shape `lanes.browserless.auth` and
  `lanes.testcases.auth` already define. The lane logs in once, in the scan
  page, before the route loop, so every route is scanned with the session's
  cookies. There is no per-route `auth: true` opt-in: an a11y route is a
  plain path string, and a login that has already happened costs a public
  route nothing.
- `change_config.profiles.<profile>.lanes.a11y.auth.*`, the same where-vs-what
  exception already made for `browserless.auth` and `testcases.auth`. A
  profile points the login at its own environment; `routes` and `threshold`
  stay shared.

### Changed

- An `auth:` block on `lanes.a11y` no longer raises a config error. It was
  rejected on the reasoning that a11y read only `basic_auth`, which had the
  failure backwards: a config declaring routes behind a form login got no
  error, every route redirected to the login page, and the lane graded that
  one page under every route name.
- A route the browser did not stay on is a failing finding (`redirected`,
  severity high), not a moderate warn. A warn read as green on the sweep
  summary, which is how a lane covering one page could report clean across
  seven routes. A redirect that only adds or drops a trailing slash, or only
  changes scheme or host, is still not a redirect.
- A configured login that cannot run (no `login_url`, an unset credential env
  var) or that fails in the container reports one `auth login` failing finding
  naming the reason, plus one `route not scanned` finding per route. The lane
  never falls back to scanning those routes logged out.

## [0.10.0] - 2026-08-22

A fifth lane, `testcases`, runs regression cases committed to the repo, and
four fields that were already live are documented for the first time.

### Added

- `change_config.lanes.testcases.*`: `suites` (globs naming sidecar suite
  files), `tags`, `gate_tags`, `viewport.name` / `.width` / `.height`,
  `timeout_ms`, and the full `auth.*` login block, field for field the same
  shape `lanes.browserless.auth` already defines.
- `change_config.profiles.<profile>.lanes.testcases.auth.*`. A profile may
  override exactly `base_url`, `basic_auth.*` and `auth.*` on this lane: where
  a case is pointed, never what it checks.
- `change_policy.promotion.<ref>.require_testcases`, which additionally
  requires the recorded comprehensive pass for that branch to carry a passing
  `testcases` lane. Fails closed: a record with no entry for the lane is not a
  pass.
- `change_config.lanes.<lane>.wait_for.load_state` / `.selector` /
  `.url_contains` / `.url_matches` / `.timeout_ms`,
  `change_config.lanes.browserless.routes[].wait_for`,
  `change_config.lanes.<lane>.retries`,
  `change_config.lanes.browserless.cell_isolation`, and
  `change_config.lanes.browserless.locale`. All five behaviors already shipped;
  they were written under a change forbidden to bump the schema and so had no
  registry row or spec entry until now.

### Changed

- Cases are never inline in `CHANGE.md`. A suite file is a sidecar
  (`<dir>/<name>.cf-testcases.yml`) with its own schema registry, its own spec
  doc (`skills/testcases/reference/suite-file-spec.md`) and its own drift test,
  so a new step verb does not need a `CHANGE.md` schema bump.
- `targets` is still rejected on every lane but `zap`. The testcases lane reads
  no target list, and a scope list nothing reads is worse than no scope.

## [0.9.0] - 2026-08-22

Trunk + tag releases: a repo with one trunk and release tags instead of
long-lived staging/production branches can now be governed and gated too.

### Added

- `change_policy.promotion` accepts a `tag:`-prefixed key (`tag:staging/v*`)
  alongside branch keys, in the same map. Every field a branch rule carries
  (`require_change_pass`, `profile`, `apps`, `review_required`, `ci_gate`,
  `ci_skippable`) means exactly the same thing on a tag rule. `branch:<name>`
  is an explicit synonym for an unprefixed key.
- `change_policy.protected_refs`, the superset of `protected_branches` that
  also accepts `tag:<glob>` entries, unioned with `protected_branches` and
  with every key under `promotion:`.
- `change_policy.promotion.<ref>.environment`, a human label for a promotion
  target used in deny messages and `doctor` output.
- `change_policy.promotion.<ref>.require_trunk_ancestor` and
  `.require_prior_tag`, tag-rule-only fields that restore what a branch
  topology encodes structurally (a commit's promotion order and provenance)
  for a topology that has to state it instead.
- `change_tag_guard.rb`, a `PreToolUse` hook gating the tag *push* (a matching
  `git push`, or `gh release create`) on a passing `cf:change` run recorded
  for the exact commit, sharing its gate question with `change_merge_guard.rb`
  through the new `ChangeGateCheck`.
- `change_run.rb all --for-tag <tagname>`, which resolves a tag against its
  matching `promotion` rules and sweeps the profile(s) they name against the
  commit the tag points at.
- `change_run.rb gate-status [--ref REF]`, a read-only check (no docker, no
  boot, no lanes) of whether a ref's matching rules are already satisfied.
- `reference/CHANGE.trunk-tags.example.md`, a complete copy-paste `CHANGE.md`
  for the trunk + tag topology.

### Compatibility

Fully additive. A `CHANGE.md` with no `tag:` key anywhere parses, runs,
reports, and gates exactly as it did under 0.8.0. `protected_branches` is
retained unchanged, not deprecated, and `change_tag_guard.rb` never fires on a
repo with no tag rule.

## [0.8.0] - 2026-08-21

A profile may override the browserless lane's login flow, so one audit surface
can reach environments whose logins differ.

### Added

- `change_config.profiles.<profile>.lanes.browserless.auth.*`, a per-profile
  override of the base `browserless.auth` block, deep-merged field by field.
  Every field of the base block is overridable: `login_url`, `email_env`,
  `password_env`, the four selectors, `timeout_ms`, and the multi-step
  `steps[]` shape down to each field's `env` and `code_source`.

### Compatibility

Fully additive. A `CHANGE.md` whose profiles declare no `browserless.auth`
override parses, runs, reports, and gates exactly as it did under 0.6.0.
`auth` in a profile override of any other lane is rejected at load, with the
same message shape `basic_auth`'s own lane guard already uses, since no other
lane reads it.

### Note

0.7.0 is deliberately skipped, not missing. It stays reserved for the
`contributors_team.artifacts` removal that 0.6.0 announced, which is a
breaking field-set change and has not shipped yet.


## [0.6.0] - 2026-08-02

Findings artifacts publish through a hosted service instead of a bucket each
team provisions for itself.

### Added

- `contributors_team.organization` and `contributors_team.team`, the two slugs
  that address a repo's team on the hosted platform. Their presence is what
  enables the artifact pipeline.
- `contributors_team.platform`, with `enabled`, `api_url`, `api_key_env`,
  `team_id`, `basic_auth.username_env`, `basic_auth.password_env`, and
  `media.screenshots` / `media.video` / `media.video_fps`.
- `ruby scripts/cf_team_join.rb --platform <organization> <team> --stdin`, a
  second credential type that stores a team API key in the macOS Keychain under
  service `change-fabric-platform`, account `<organization>/<team>`, so the key
  is in neither the repo nor the shell.
- `ruby scripts/cf_team_migrate.rb --org <slug> --email <you>`, which carries an
  already registered team onto the platform in one run: the organization, a team
  carrying the old `team_id` as its `legacyTeamId` and the old public key, your
  own membership, one contributor alias per roster entry, a repo link, and a
  team API key.

### Changed

- Publishing is three HTTP calls against the artifacts service (declare the run
  and its files, PUT each file to the presigned URL that comes back, complete
  the run), authenticated by a team API key and nothing else. The client carries
  no AWS SDK, no AWS credential, no bucket name and no key prefix.
- `key_prefix` left the run manifest. The service assigns the prefix, so a
  client that invented one would be asserting a location it has no authority
  over.
- `contributors_team.team_id`, `public_key_ed25519` and `contributors[]` are
  explicitly **not** deprecated and have no removal version. They remain what
  the presence and secret-alert capabilities read: this machine's identity
  resolves from them, the telemetry Lambdas verify signatures against the public
  key, and the `cf-teams` table is keyed on `team_id`. A migrated repo carries
  both sets of fields permanently.

### Deprecated

- `contributors_team.artifacts`, the per-team S3 bucket that predates the hosted
  service. Its fields still parse and a repo carrying them still resolves a
  configuration; `platform` wins whenever both are present. Removed at 0.7.0.

### Removed

- `scripts/cf_artifacts_init.rb` and the per-team CloudFront Basic Auth function
  it compiled a credential digest into. Provisioning is now one shared service
  rather than a script run once per team.

### Compatibility

Additive. A `CHANGE.md` with no `platform` block captures no media, builds no
bundle, publishes nothing, and audits, reports and gates exactly as it did under
0.5.0. Publishing stays best effort and separate from the gate: a failed publish
is a named warning on a run whose verdict the four audit lanes alone decided.

## [0.5.0] - 2026-08-01

`contributors_team` is documented for the first time, and gains a
findings-artifact pipeline.

### Added

- `contributors_team` enters the field registry. `team_id`,
  `public_key_ed25519` and `contributors[].id` / `contributors[].name` were
  always read by the code; until now the registry covered only two of the three
  frontmatter blocks.
- `contributors_team.artifacts`, the team's shared findings-artifact area, with
  `enabled`, `bucket`, `region`, `aws_profile`, `distribution_id`, `domain`,
  `manifest_table`, `basic_auth.username` / `basic_auth.ssm_parameter` /
  `basic_auth.secret_ref`, and `media.screenshots` / `media.video` /
  `media.video_fps`.
- `ruby scripts/cf_artifacts_init.rb <team_id>`, one human-run command that
  creates the bucket, the distribution, the Basic Auth CloudFront function and
  the manifest table, then prints the `artifacts` block filled in.

### Changed

- With `artifacts` present, a completed sweep renders its findings as one
  self-contained static HTML page carrying the run's contributor and git
  context, every lane's findings, the browserless lane's full-page screenshots,
  one recording per viewport and one annotated PDF per viewport, uploads the
  bundle to the private bucket behind CloudFront, and rebuilds the team index
  from a DynamoDB listing.

### Security

- No field in the block is a credential. `basic_auth` names an SSM SecureString
  parameter and a 1Password reference, never a value, and the CloudFront
  function enforcing HTTP Basic Auth carries only the SHA-256 digest of that
  credential, because a CloudFront function has no network access and cannot
  fetch a secret at request time.

### Compatibility

Additive and default off. A `CHANGE.md` with no `artifacts` block captures no
media, builds no bundle, uploads nothing, and audits, reports and gates byte for
byte as it did under 0.4.0.

## [0.4.0] - 2026-07-27

One repo can register several genuinely different apps, and a ZAP scope can
travel between deploy targets.

### Added

- `change_config.apps`, a registry of the several genuinely different apps one
  monorepo contains, each pointing at its own config file (conventionally
  `<app-dir>/CHANGE.app.yml`) carrying its own `boot`, `lanes` and `profiles`.
  This is the axis `profiles` deliberately does not cover: a profile changes
  where one audit runs, never what it audits.
- `change_policy.promotion.<branch>.apps`, restricting which apps' passes gate a
  branch. Omitted, every registered enabled app is required, deliberately not a
  diff-derived "affected apps" set.
- `change_run.rb --app NAME` (repeatable), composing with `--profile`.
- `change_run.rb --target-url URL` and `--health-url URL`, overriding the
  resolved boot target at invocation time, so an ephemeral preview deployment's
  url never has to be committed and hand-edited.

### Changed

- `change_config.lanes.zap.targets` entries may be relative and resolve against
  the lane base url, exactly as `a11y.routes` and `browserless.routes` already
  do. An absolute entry behaves exactly as before.
- `change_config.profiles.<profile>.lanes.zap.targets` restates a scope spanning
  two genuinely distinct services, the one case relative paths cannot express.
  `targets` is rejected in a profile override of any other lane.
- A bare sweep runs every registered enabled app and passes only if all of them
  pass. The gate record for a head SHA carries a per-app map and merges across
  separate `--app` runs instead of overwriting, with the existing top-level
  `scope` and `status` retained as the aggregate.
- `change_config.rb doctor` prints each enabled lane's resolved target and warns
  when an absolute lane literal's host differs from the resolved profile's
  `boot.target_url` host. The report meta and gate record carry the resolved
  profile and target, not just the requested profile.

### Compatibility

Additive. A `CHANGE.md` with no `apps` key parses, runs, reports and gates
exactly as it did under 0.3.1. When `apps` is present the root may not also
declare its own `boot`, `lanes` or `profiles`, so adopting the monorepo shape is
a verbatim move of the existing block into one app file.

## [0.3.1] - 2026-07-22

Documentation only, no field-set change.

### Added

- The pre-release identifier convention (`-alpha.N` and `-beta.N`, SemVer
  2.0.0) for floating a target version before it is final.

### Changed

- The `spec_version_mismatch` warning notes when either side of a mismatch is a
  pre-release schema, since a skew against a field set that is still actively
  changing is a different thing from a skew between two stable releases.

## [0.3.0] - 2026-07-22

### Added

- `change_config.lanes.<lane>.basic_auth.username_env` and `.password_env`, and
  the matching profile override, for a browser lane (`a11y`, `browserless`)
  hitting a target behind HTTP Basic Auth. Names of environment variables, never
  values.
- Top-level `spec_version`, compared against the installed toolkit's
  `ChangeSchema::VERSION` at every config load. A mismatch never blocks a run
  but raises a named warning, instead of a field silently not doing what its
  author expected.

### Changed

- Basic Auth is answered through the browser's own authentication hook, never by
  embedding credentials in the url. A `https://user:pass@host` url loads fine,
  but the Fetch spec forbids constructing a request from a url carrying
  credentials, so any same-origin `fetch()` the loaded page makes would throw
  and crash the page.
- Setting `basic_auth` on a non-browser lane (`k6`, `zap`), at the base config
  or in a profile override, is rejected at load rather than silently accepted as
  a credential its author believes is doing something.

## [0.2.0] - 2026-07-22

### Added

- `change_config.profiles`, named deploy-target overrides (a local Docker stack,
  a real staging or production deployment) sharing one audit surface instead of
  a separate `CHANGE.<env>.md` per environment. A profile may set `project`,
  `boot.*`, and a lane's `enabled` and `base_url`, deep-merged over the base
  `change_config`.
- `change_config.default_profile`, and `change_run.rb --profile NAME` to select
  one.
- `change_policy.promotion.<branch>.profile`, scoping a branch's gate to one
  named profile's own recorded pass, so a passing staging run never satisfies a
  production promotion gate.

## [0.1.0] - 2026-07-21

Initial pre-release specification, dogfooded end to end against real consumer
repos before its first tagged release.

### Added

- The single-file `CHANGE.md` frontmatter, consolidating the mechanical config
  (formerly a separate `.cf/change.yml`) and the governance policy into
  `change_config` and `change_policy` blocks alongside the prose body.
- Authenticated browserless checks and Figma visual alignment: `routes[]` as a
  mapping with `path`, `auth` and `figma`, a lane-level `auth` login flow, and a
  `figma` pixel-diff block.
- `boot.env_file`, sourcing a compose `build.args` entry's `${VAR}`
  interpolation into the `boot.up` subprocess environment.
- `lanes.browserless.auth.steps[]`, a multi-step login where each step carries
  its own `url`, `fields[]`, `submit_selector`, `wait_for_selector` and
  `timeout_ms`. This covers a login needing more than one form, such as an OTP
  flow that submits an email and then a code from a second form, with a field's
  value resolved from `env` or from a `code_source` that polls an HTTP endpoint
  live rather than reading, storing or logging the code on the host.
