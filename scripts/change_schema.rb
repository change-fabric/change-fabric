#!/usr/bin/env ruby
# frozen_string_literal: true

# The canonical registry of the CHANGE.md frontmatter schema: its version and
# every field the change-fabric parser accepts. This is the single machine
# -readable source of truth that both the parsing code and the human-facing
# reference doc (skills/change/reference/CHANGE-frontmatter-spec.md) are checked
# against. The drift test (test/change_schema_spec_test.rb) fails if the doc and
# this registry disagree on the field set or the version, so a schema change
# cannot land without updating both.
#
# VERSION is the schema's own semver, independent of the cf skills toolkit's own
# version (which is carried by the repo's skills/v* release tags, not by any
# file in the tree; see ARCHITECTURE.md). Bump it only when a CHANGE.md
# frontmatter field is added, removed, or renamed, and record the change in the
# spec doc's changelog. A field-set change without a matching version bump, or a
# version bump the doc does not reflect, is exactly what the drift test catches.
require_relative 'figma_url'

module ChangeSchema
  VERSION = '0.41.0'

  # The six lanes, the authoritative list the config validator enforces: five
  # dockerized audit lanes plus a host-run command lane (0.17.0).
  LANES = %w[k6 a11y zap browserless testcases command].freeze

  # The only top-level key an app config file (change_config.apps.<app>.config,
  # 0.4.0) may declare. Governance is repo-wide and lives only in the root
  # CHANGE.md; a change_policy: block in an app file is rejected at load rather
  # than silently ignored, since its author would otherwise believe it was
  # doing something.
  APP_FILE_TOP_KEYS = %w[change_config].freeze

  # Root change_config keys that become an error once change_config.apps
  # (0.4.0) is present: a root that is simultaneously a registry and an app
  # makes --app meaningless for that app and makes
  # change_policy.promotion.<ref>.profile ambiguous about whose profile is
  # meant.
  ROOT_APP_MODE_FORBIDDEN = %w[boot lanes profiles default_profile].freeze

  # Every accepted frontmatter field, as a dotted path. Placeholder segments are
  # literal and appear identically in the spec doc so the two match exactly:
  #   <lane>    any of the LANES above
  #   <ref>     a promotion target under promotion: an unprefixed key (or
  #             branch:<name>) is a git branch, gated at merge time; a
  #             tag:<glob> key is a tag pattern, gated at tag-push time
  #             (0.9.0; formerly <branch>, since only branches were
  #             promotion targets before this version)
  #   <profile> any name under change_config.profiles
  #   <app>     any name under change_config.apps (an app in a monorepo, 0.4.0)
  #   <schedule> any name under change_config.schedules (0.20.0)
  #   <persona> any name under change_config.lanes.testcases.personas (0.22.0)
  #   <flags>, <metrics>, <cohort>, <rollout>, <verdict_source> (0.24.0): any
  #             name under that change_config.delivery map
  #   <runner>, <backup>, <window>, <op>, <param> (0.29.0): any name under that
  #             change_config.runners, backups, maintenance.windows, operations
  #             or an op's params map
  #   []        a field on each item of a list
  FIELDS = [
    # The one field outside both change_config: and change_policy: (0.3.0):
    # the schema version a CHANGE.md was authored against, compared against
    # this constant at config load to catch a toolkit/file version skew that
    # would otherwise surface later as a confusing silently-ignored field.
    'spec_version',
    # The other field outside both change_config: and change_policy: (0.12.0):
    # overrides where cf:inbox's agent-handoff state lives for this repo. Read
    # directly from the frontmatter by InboxPaths, never through ChangeConfig,
    # so a malformed change_config: or change_policy: block never affects it.
    'inbox_root',
    # scheduled_lanes (0.35.0): the third top-level field outside both
    # change_config: and change_policy:. Lanes a repo runs on a cadence or on
    # request through scripts/scheduled_lane.rb, with an optional flag matrix
    # and result sinks. Read directly from the frontmatter by ScheduledLane, so
    # a malformed change_config: block never affects it.
    'scheduled_lanes[].id',
    'scheduled_lanes[].run',
    'scheduled_lanes[].result_file',
    'scheduled_lanes[].deployed_sha_cmd',
    'scheduled_lanes[].cadence',
    'scheduled_lanes[].timeout_minutes',
    'scheduled_lanes[].dispatch_inputs',
    'scheduled_lanes[].matrix.mode',
    'scheduled_lanes[].matrix.touched_cmd',
    'scheduled_lanes[].matrix.flip_cmd',
    'scheduled_lanes[].matrix.revert_cmd',
    'scheduled_lanes[].matrix.read_cmd',
    'scheduled_lanes[].matrix.list_on_cmd',
    'scheduled_lanes[].matrix.ledger_cmd',
    'scheduled_lanes[].matrix.ledger_credential_env',
    'scheduled_lanes[].matrix.lock_group',
    'scheduled_lanes[].matrix.max_flags',
    'scheduled_lanes[].matrix.revert_headroom_seconds',
    'scheduled_lanes[].matrix.settle_seconds',
    'scheduled_lanes[].matrix.forbid_envs',
    'scheduled_lanes[].sinks[].type',
    'scheduled_lanes[].sinks[].labels',
    'scheduled_lanes[].sinks[].assignee_on_app_failure',
    'scheduled_lanes[].sinks[].assignee_on_infra_failure',
    'scheduled_lanes[].sinks[].cmd',
    # change_config: mechanical target-app details the audit lanes read.
    'change_config.project',
    'change_config.boot.up',
    'change_config.boot.down',
    'change_config.boot.network',
    'change_config.boot.target_url',
    'change_config.boot.health.url',
    'change_config.boot.health.expect_status',
    'change_config.boot.health.timeout_seconds',
    'change_config.boot.env_file',
    # 0.17.0: the names boot.up and boot.down may see beyond the minimal base
    # environment, and an optional limit on each step.
    'change_config.boot.env',
    'change_config.boot.timeout_seconds',
    # add_hosts, ignore_https_errors (0.15.0): reaching a local HTTPS dev app
    # from the browser container, profile-overridable like the rest of boot.
    'change_config.boot.add_hosts',
    'change_config.boot.ignore_https_errors',
    'change_config.lanes.<lane>.enabled',
    'change_config.lanes.<lane>.base_url',
    # basic_auth (0.3.0): only meaningful on a browser lane (a11y, browserless);
    # k6 and zap never read it and a config setting it there is rejected.
    'change_config.lanes.<lane>.basic_auth.username_env',
    'change_config.lanes.<lane>.basic_auth.password_env',
    # wait_for (0.10.0): the readiness contract a browser lane waits on before
    # it grades a page, replacing a bare networkidle2 timing heuristic. The
    # wait condition is the contract; the timeout is only the failure mode.
    # The code shipped ahead of this registry (it was written under a phase
    # forbidden to bump the schema), so these rows document behavior that was
    # already live rather than announcing new behavior.
    'change_config.lanes.<lane>.wait_for.load_state',
    'change_config.lanes.<lane>.wait_for.selector',
    'change_config.lanes.<lane>.wait_for.url_contains',
    'change_config.lanes.<lane>.wait_for.url_matches',
    'change_config.lanes.<lane>.wait_for.timeout_ms',
    # retries (0.10.0): a lane's own retry budget, 0 by default. Also shipped
    # ahead of this registry. A gate that re-runs until green is not a gate,
    # so nothing retries unless a lane asks; a finding that only stopped
    # failing on a later attempt is recorded flaky beside its real status.
    'change_config.lanes.<lane>.retries',
    'change_config.lanes.k6.script',
    'change_config.lanes.k6.env',
    'change_config.lanes.k6.thresholds.http_req_failed',
    'change_config.lanes.k6.thresholds.http_req_duration',
    'change_config.lanes.k6.scenario.window',
    'change_config.lanes.k6.scenario.assumptions',
    'change_config.lanes.k6.scenario.funnel[].stage',
    'change_config.lanes.k6.scenario.funnel[].value',
    'change_config.lanes.k6.scenario.funnel[].rate',
    'change_config.lanes.k6.scenario.expected_peak',
    'change_config.lanes.k6.scenario.tested_to',
    'change_config.lanes.k6.scenario.tested_rate',
    'change_config.lanes.k6.scenario.safety_margin',
    'change_config.lanes.k6.scenario.overload',
    'change_config.lanes.k6.scenario.comparison',
    'change_config.lanes.a11y.routes',
    'change_config.lanes.a11y.threshold',
    # a11y.auth (0.11.0): the same login-flow block browserless.auth defines,
    # field for field, because a page behind a login has to be reached before
    # axe can say anything true about it. The lane logs in once, in the scan
    # page, before the route loop; there is no per-route opt-in, since an a11y
    # route is a plain path string and a logged-in session costs a public route
    # nothing.
    'change_config.lanes.a11y.auth.login_url',
    'change_config.lanes.a11y.auth.email_env',
    'change_config.lanes.a11y.auth.password_env',
    'change_config.lanes.a11y.auth.email_selector',
    'change_config.lanes.a11y.auth.password_selector',
    'change_config.lanes.a11y.auth.submit_selector',
    'change_config.lanes.a11y.auth.wait_for_selector',
    'change_config.lanes.a11y.auth.timeout_ms',
    'change_config.lanes.a11y.auth.steps[].url',
    'change_config.lanes.a11y.auth.steps[].fields[].selector',
    'change_config.lanes.a11y.auth.steps[].fields[].env',
    'change_config.lanes.a11y.auth.steps[].fields[].code_source.url',
    'change_config.lanes.a11y.auth.steps[].fields[].code_source.pattern',
    'change_config.lanes.a11y.auth.steps[].fields[].code_source.timeout_ms',
    'change_config.lanes.a11y.auth.steps[].fields[].code_source.poll_interval_ms',
    'change_config.lanes.a11y.auth.steps[].submit_selector',
    'change_config.lanes.a11y.auth.steps[].wait_for_selector',
    'change_config.lanes.a11y.auth.steps[].timeout_ms',
    'change_config.lanes.zap.targets',
    'change_config.lanes.zap.strict',
    'change_config.lanes.zap.auth',
    # lanes.zap.mode (0.20.0): baseline (passive, the default) or
    # full (an active scan). full is accepted only inside a schedule override
    # whose profile sets allow_active_scan: true.
    'change_config.lanes.zap.mode',
    'change_config.lanes.browserless.routes',
    'change_config.lanes.browserless.routes[].path',
    'change_config.lanes.browserless.routes[].auth',
    'change_config.lanes.browserless.routes[].figma.file_key',
    'change_config.lanes.browserless.routes[].figma.node_id',
    'change_config.lanes.browserless.routes[].figma.viewport',
    # routes[].wait_for (0.10.0): one route's own readiness contract, same shape
    # as lanes.<lane>.wait_for above, overriding the lane-wide one field by
    # field. Also shipped ahead of this registry.
    'change_config.lanes.browserless.routes[].wait_for',
    # routes[].states[] (0.32.0): named UI states of a route, each reached from
    # a fresh load, whose layout stability the lane grades.
    'change_config.lanes.browserless.routes[].states',
    'change_config.lanes.browserless.routes[].states[].name',
    'change_config.lanes.browserless.routes[].states[].click',
    'change_config.lanes.browserless.routes[].states[].ready',
    'change_config.lanes.browserless.routes[].states[].watch',
    'change_config.lanes.browserless.routes[].states[].tolerance_px',
    'change_config.lanes.browserless.routes[].states[].timeout_ms',
    # cell_isolation / locale (0.10.0), likewise already live: each
    # viewport-by-route cell gets its own browser context unless a stateful
    # flow opts out, and the pinned locale keeps a rendering from depending on
    # whichever machine ran the sweep.
    'change_config.lanes.browserless.cell_isolation',
    'change_config.lanes.browserless.locale',
    'change_config.lanes.browserless.viewports[].name',
    'change_config.lanes.browserless.viewports[].width',
    'change_config.lanes.browserless.viewports[].height',
    'change_config.lanes.browserless.auth.login_url',
    'change_config.lanes.browserless.auth.email_env',
    'change_config.lanes.browserless.auth.password_env',
    'change_config.lanes.browserless.auth.email_selector',
    'change_config.lanes.browserless.auth.password_selector',
    'change_config.lanes.browserless.auth.submit_selector',
    'change_config.lanes.browserless.auth.wait_for_selector',
    'change_config.lanes.browserless.auth.timeout_ms',
    'change_config.lanes.browserless.auth.steps[].url',
    'change_config.lanes.browserless.auth.steps[].fields[].selector',
    'change_config.lanes.browserless.auth.steps[].fields[].env',
    'change_config.lanes.browserless.auth.steps[].fields[].code_source.url',
    'change_config.lanes.browserless.auth.steps[].fields[].code_source.pattern',
    'change_config.lanes.browserless.auth.steps[].fields[].code_source.timeout_ms',
    'change_config.lanes.browserless.auth.steps[].fields[].code_source.poll_interval_ms',
    'change_config.lanes.browserless.auth.steps[].submit_selector',
    'change_config.lanes.browserless.auth.steps[].wait_for_selector',
    'change_config.lanes.browserless.auth.steps[].timeout_ms',
    'change_config.lanes.browserless.figma.token_env',
    'change_config.lanes.browserless.figma.max_diff_percent',
    # change_config.lanes.testcases (0.10.0): the deterministic regression lane.
    # Cases are never inline here: `suites` is a list of globs naming sidecar
    # suite files (e.g. qa/checkout.cf-testcases.yml) that live beside the code
    # they test and carry their own schema (ChangeSuiteSchema, and its own
    # spec doc and drift test). What belongs in CHANGE.md is only which suites
    # this repo gates on and where they are pointed.
    'change_config.lanes.testcases.suites',
    'change_config.lanes.testcases.tags',
    'change_config.lanes.testcases.gate_tags',
    'change_config.lanes.testcases.viewport.name',
    'change_config.lanes.testcases.viewport.width',
    'change_config.lanes.testcases.viewport.height',
    'change_config.lanes.testcases.timeout_ms',
    # launch_args (0.16.0): extra Chromium flags for the browser the lane's
    # cases run in, passed through browserless's `launch` query parameter.
    'change_config.lanes.testcases.launch_args',
    # parallel (0.21.0): cases run at once, one browserless call each.
    'change_config.lanes.testcases.parallel',
    # mode (0.37.0): `suite` (default) or `playwright`, the project's own
    # Playwright suite run on host Node against cf's pinned browser over CDP.
    'change_config.lanes.testcases.mode',
    'change_config.lanes.testcases.playwright.config',
    'change_config.lanes.testcases.playwright.grep',
    # trust_paths (0.37.0): the globs that must cover the Playwright config and
    # the spec directory, or the lane refuses to run project code.
    'change_config.lanes.testcases.trust_paths',
    # 0.17.0: the host-run command lane's entries.
    'change_config.lanes.command.commands[].name',
    'change_config.lanes.command.commands[].run',
    'change_config.lanes.command.commands[].env',
    'change_config.lanes.command.commands[].timeout_seconds',
    'change_config.lanes.command.commands[].artifacts',
    'change_config.lanes.command.commands[].profiles',
    'change_config.lanes.command.commands[].retries',
    # trust_paths (0.23.0): globs whose files fold into the entry's trust
    # digest, beside the files its run string names.
    'change_config.lanes.command.commands[].trust_paths',
    # testcases.auth: the same login-flow block browserless.auth already
    # defines, field for field, because a case behind a login has to get
    # through the same login. Expanded rather than cross-referenced so the
    # registry stays one flat list of accepted paths.
    'change_config.lanes.testcases.auth.login_url',
    'change_config.lanes.testcases.auth.email_env',
    'change_config.lanes.testcases.auth.password_env',
    'change_config.lanes.testcases.auth.email_selector',
    'change_config.lanes.testcases.auth.password_selector',
    'change_config.lanes.testcases.auth.submit_selector',
    'change_config.lanes.testcases.auth.wait_for_selector',
    'change_config.lanes.testcases.auth.timeout_ms',
    'change_config.lanes.testcases.auth.steps[].url',
    'change_config.lanes.testcases.auth.steps[].fields[].selector',
    'change_config.lanes.testcases.auth.steps[].fields[].env',
    'change_config.lanes.testcases.auth.steps[].fields[].code_source.url',
    'change_config.lanes.testcases.auth.steps[].fields[].code_source.pattern',
    'change_config.lanes.testcases.auth.steps[].fields[].code_source.timeout_ms',
    'change_config.lanes.testcases.auth.steps[].fields[].code_source.poll_interval_ms',
    'change_config.lanes.testcases.auth.steps[].submit_selector',
    'change_config.lanes.testcases.auth.steps[].wait_for_selector',
    'change_config.lanes.testcases.auth.steps[].timeout_ms',
    # expired_when (0.22.0): the declared probe that says a case's session
    # ended mid-run, so the persona logs in again. No probe, no detection.
    'change_config.lanes.testcases.auth.expired_when.selector',
    'change_config.lanes.testcases.auth.expired_when.probe_url',
    'change_config.lanes.testcases.auth.expired_when.expect_status',
    # personas (0.22.0): named logins for the testcases lane, each the same
    # login-flow block as testcases.auth (which is the `default` persona).
    # A case picks one with `persona:` in its suite file.
    'change_config.lanes.testcases.personas',
    'change_config.lanes.testcases.personas.<persona>.login_url',
    'change_config.lanes.testcases.personas.<persona>.email_env',
    'change_config.lanes.testcases.personas.<persona>.password_env',
    'change_config.lanes.testcases.personas.<persona>.email_selector',
    'change_config.lanes.testcases.personas.<persona>.password_selector',
    'change_config.lanes.testcases.personas.<persona>.submit_selector',
    'change_config.lanes.testcases.personas.<persona>.wait_for_selector',
    'change_config.lanes.testcases.personas.<persona>.timeout_ms',
    'change_config.lanes.testcases.personas.<persona>.steps[].url',
    'change_config.lanes.testcases.personas.<persona>.steps[].fields[].selector',
    'change_config.lanes.testcases.personas.<persona>.steps[].fields[].env',
    'change_config.lanes.testcases.personas.<persona>.steps[].fields[].code_source.url',
    'change_config.lanes.testcases.personas.<persona>.steps[].fields[].code_source.pattern',
    'change_config.lanes.testcases.personas.<persona>.steps[].fields[].code_source.timeout_ms',
    'change_config.lanes.testcases.personas.<persona>.steps[].fields[].code_source.poll_interval_ms',
    'change_config.lanes.testcases.personas.<persona>.steps[].submit_selector',
    'change_config.lanes.testcases.personas.<persona>.steps[].wait_for_selector',
    'change_config.lanes.testcases.personas.<persona>.steps[].timeout_ms',
    'change_config.lanes.testcases.personas.<persona>.expired_when.selector',
    'change_config.lanes.testcases.personas.<persona>.expired_when.probe_url',
    'change_config.lanes.testcases.personas.<persona>.expired_when.expect_status',
    # change_config.design (0.13.0): per-project design governance. tokens.css
    # stays the one design source; Figma is an optional evidence bridge named
    # by URL; parity says which areas must match Figma and which diverge on
    # purpose; roast and critic_rounds tune the paid and unpaid critics.
    # Validated by ChangeSchema.design_errors below, read by DesignConfig.
    'change_config.design.tokens',
    'change_config.design.tailwind',
    'change_config.design.figma.url',
    'change_config.design.figma.variables_snapshot',
    'change_config.design.figma.code_connect',
    'change_config.design.parity.default',
    'change_config.design.parity.areas[].match',
    'change_config.design.parity.areas[].status',
    'change_config.design.parity.areas[].reason',
    'change_config.design.roast.auto',
    'change_config.design.roast.target',
    'change_config.design.roast.rounds',
    'change_config.design.roast.max_usd',
    'change_config.design.roast.model',
    'change_config.design.roast.kind',
    'change_config.design.roast.audience',
    'change_config.design.critic_rounds',
    # change_config.test_quality (0.39.0): report-only test-quality hints.
    # risky_paths are repo-relative globs a repo declares risky (auth, money,
    # data migrations); test_signals.rb risk reports the changed paths that
    # match. Nothing blocks on it. Validated by ChangeSchema.test_quality_errors.
    'change_config.test_quality.risky_paths',
    # design targets (0.18.0): one entry per app with its own design system in
    # a monorepo. Each names the live theme, the presentational components, a
    # durable kit package that renders them, an optional output path and an
    # optional reference app to compare prototypes against. The flat keys
    # above stay valid as shorthand for one target named `default`; setting
    # flat tokens/tailwind together with targets is an error.
    'change_config.design.default_target',
    'change_config.design.targets.<target>.app',
    'change_config.design.targets.<target>.source',
    'change_config.design.targets.<target>.theme',
    'change_config.design.targets.<target>.components',
    'change_config.design.targets.<target>.kit',
    'change_config.design.targets.<target>.output',
    'change_config.design.targets.<target>.reference.base_url',
    'change_config.design.targets.<target>.reference.routes[].path',
    'change_config.design.targets.<target>.reference.routes[].mask',
    'change_config.design.targets.<target>.reference.auth',
    # change_config.execution / outbound / trackers (0.19.0): wiring for plan
    # phases run by an agent outside the harness, the one outbound send path
    # every effect goes through, and the issue tracker a tracker policy talks
    # to. Validated by ExecutionConfigSchema; the fixed limits (roast target
    # at least 9, at most 4 rounds, at most $2 per run) are enforced there.
    #   <adapter> any name under change_config.execution.adapters
    #   <channel> one of github, slack, jira
    #   <tracker> any name under change_config.trackers
    'change_config.execution.ledger_dir',
    'change_config.execution.adapters.<adapter>.kind',
    'change_config.execution.adapters.<adapter>.repo',
    'change_config.execution.adapters.<adapter>.trigger_label',
    'change_config.execution.adapters.<adapter>.label_after_create',
    'change_config.execution.adapters.<adapter>.bot_login',
    'change_config.execution.adapters.<adapter>.design_ref',
    'change_config.execution.adapters.<adapter>.ask_markers',
    'change_config.execution.adapters.<adapter>.failure_markers',
    'change_config.outbound.spend_usd_cap',
    'change_config.outbound.hold_flush_minutes',
    'change_config.outbound.stale_hold_hours',
    'change_config.outbound.roast_target',
    'change_config.outbound.roast_rounds',
    'change_config.outbound.templates',
    'change_config.outbound.channels.<channel>.deliver',
    'change_config.outbound.channels.<channel>.provider',
    'change_config.outbound.channels.<channel>.channel',
    'change_config.outbound.channels.<channel>.tracker',
    'change_config.trackers.<tracker>.kind',
    'change_config.trackers.<tracker>.site',
    'change_config.trackers.<tracker>.provider',
    'change_config.trackers.<tracker>.project',
    # change_config.delivery (0.24.0): progressive-delivery wiring, the flag
    # adapters, metric sources, cohorts, verdict sources and rollouts a
    # consumer's own controller reads. Validated by ChangeDeliverySchema.
    'change_config.delivery.flags.<flags>.kind',
    'change_config.delivery.flags.<flags>.argv',
    'change_config.delivery.flags.<flags>.cwd',
    'change_config.delivery.flags.<flags>.timeout_s',
    'change_config.delivery.flags.<flags>.environments.<profile>',
    'change_config.delivery.flags.<flags>.path',
    'change_config.delivery.flags.<flags>.intents.kind',
    'change_config.delivery.flags.<flags>.intents.path',
    'change_config.delivery.flags.<flags>.intents.argv',
    'change_config.delivery.flags.<flags>.intents.cwd',
    'change_config.delivery.flags.<flags>.intents.timeout_s',
    'change_config.delivery.flags.<flags>.discover.argv',
    'change_config.delivery.flags.<flags>.discover.cwd',
    'change_config.delivery.flags.<flags>.discover.timeout_s',
    'change_config.delivery.metrics.<metrics>.kind',
    'change_config.delivery.metrics.<metrics>.url',
    'change_config.delivery.metrics.<metrics>.provider',
    'change_config.delivery.metrics.<metrics>.service',
    'change_config.delivery.metrics.<metrics>.flag_attribute',
    'change_config.delivery.metrics.<metrics>.cohort_attribute',
    'change_config.delivery.metrics.<metrics>.error_source',
    'change_config.delivery.metrics.<metrics>.argv',
    'change_config.delivery.metrics.<metrics>.cwd',
    'change_config.delivery.metrics.<metrics>.timeout_s',
    'change_config.delivery.metrics.<metrics>.path',
    'change_config.delivery.cohorts.<cohort>.kind',
    'change_config.delivery.cohorts.<cohort>.ids',
    'change_config.delivery.cohorts.<cohort>.segment',
    'change_config.delivery.cohorts.<cohort>.percent',
    'change_config.delivery.cohorts.<cohort>.hash_key',
    'change_config.delivery.verdict_sources.<verdict_source>.kind',
    'change_config.delivery.verdict_sources.<verdict_source>.path',
    'change_config.delivery.verdict_sources.<verdict_source>.argv',
    'change_config.delivery.verdict_sources.<verdict_source>.cwd',
    'change_config.delivery.verdict_sources.<verdict_source>.timeout_s',
    'change_config.delivery.rollouts.<rollout>.owner',
    'change_config.delivery.rollouts.<rollout>.flag',
    'change_config.delivery.rollouts.<rollout>.flags',
    'change_config.delivery.rollouts.<rollout>.metrics',
    'change_config.delivery.rollouts.<rollout>.profile',
    'change_config.delivery.rollouts.<rollout>.source',
    'change_config.delivery.rollouts.<rollout>.revision',
    'change_config.delivery.rollouts.<rollout>.stages[].cohort',
    'change_config.delivery.rollouts.<rollout>.stages[].dwell_minutes',
    'change_config.delivery.rollouts.<rollout>.stages[].min_requests',
    'change_config.delivery.rollouts.<rollout>.stages[].advance',
    # change_config.profiles (0.2.0): named deploy-target overrides sharing one
    # audit surface. A profile may only set project, boot.*, and a lane's
    # enabled/base_url, never its routes/thresholds/viewports, so one CHANGE.md
    # keeps a single documented audit shape across every environment instead of
    # a parallel schema per profile.
    'change_config.default_profile',
    'change_config.profiles.<profile>.project',
    'change_config.profiles.<profile>.boot.up',
    'change_config.profiles.<profile>.boot.down',
    'change_config.profiles.<profile>.boot.network',
    'change_config.profiles.<profile>.boot.target_url',
    'change_config.profiles.<profile>.boot.health.url',
    'change_config.profiles.<profile>.boot.health.expect_status',
    'change_config.profiles.<profile>.boot.health.timeout_seconds',
    'change_config.profiles.<profile>.boot.env_file',
    'change_config.profiles.<profile>.boot.env',
    'change_config.profiles.<profile>.boot.timeout_seconds',
    'change_config.profiles.<profile>.boot.add_hosts',
    'change_config.profiles.<profile>.boot.ignore_https_errors',
    # profiles.<profile>.allow_active_scan (0.20.0): the per
    # -profile opt-in an active ZAP scan needs before it may target the
    # profile. Absent or false, every zap.mode: full aimed at it is refused.
    'change_config.profiles.<profile>.allow_active_scan',
    'change_config.profiles.<profile>.lanes.<lane>.enabled',
    'change_config.profiles.<profile>.lanes.<lane>.base_url',
    'change_config.profiles.<profile>.lanes.<lane>.basic_auth.username_env',
    'change_config.profiles.<profile>.lanes.<lane>.basic_auth.password_env',
    # profiles.<profile>.lanes.zap.targets (0.4.0): the one lane field a
    # profile may restate, for a ZAP scope spanning two genuinely distinct
    # services that a relative-path targets entry cannot express.
    'change_config.profiles.<profile>.lanes.zap.targets',
    # profiles.<profile>.lanes.browserless.auth (0.8.0): a login url and its
    # credential env vars are how a profile's environment is reached, not
    # what gets audited once the login succeeds, the same *where* vs *what*
    # distinction basic_auth and targets above already rest on. Deep-merges
    # over the base auth block, so a profile can restate just the field that
    # differs (e.g. only timeout_ms) without repeating the rest.
    'change_config.profiles.<profile>.lanes.browserless.auth.login_url',
    'change_config.profiles.<profile>.lanes.browserless.auth.email_env',
    'change_config.profiles.<profile>.lanes.browserless.auth.password_env',
    'change_config.profiles.<profile>.lanes.browserless.auth.email_selector',
    'change_config.profiles.<profile>.lanes.browserless.auth.password_selector',
    'change_config.profiles.<profile>.lanes.browserless.auth.submit_selector',
    'change_config.profiles.<profile>.lanes.browserless.auth.wait_for_selector',
    'change_config.profiles.<profile>.lanes.browserless.auth.timeout_ms',
    'change_config.profiles.<profile>.lanes.browserless.auth.steps[].url',
    'change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].selector',
    'change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].env',
    'change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].code_source.url',
    'change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].code_source.pattern',
    'change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].code_source.timeout_ms',
    'change_config.profiles.<profile>.lanes.browserless.auth.steps[].fields[].code_source.poll_interval_ms',
    'change_config.profiles.<profile>.lanes.browserless.auth.steps[].submit_selector',
    'change_config.profiles.<profile>.lanes.browserless.auth.steps[].wait_for_selector',
    'change_config.profiles.<profile>.lanes.browserless.auth.steps[].timeout_ms',
    # profiles.<profile>.lanes.testcases.auth (0.10.0): the same where-vs-what
    # exception 0.8.0 made for browserless.auth. A profile may say where a
    # case's environment is reached (base_url, basic_auth, auth), never what
    # the case checks: suites, tags, gate_tags and viewport stay shared across
    # every profile, so one CHANGE.md keeps one documented regression surface.
    'change_config.profiles.<profile>.lanes.testcases.auth.login_url',
    'change_config.profiles.<profile>.lanes.testcases.auth.email_env',
    'change_config.profiles.<profile>.lanes.testcases.auth.password_env',
    'change_config.profiles.<profile>.lanes.testcases.auth.email_selector',
    'change_config.profiles.<profile>.lanes.testcases.auth.password_selector',
    'change_config.profiles.<profile>.lanes.testcases.auth.submit_selector',
    'change_config.profiles.<profile>.lanes.testcases.auth.wait_for_selector',
    'change_config.profiles.<profile>.lanes.testcases.auth.timeout_ms',
    'change_config.profiles.<profile>.lanes.testcases.auth.steps[].url',
    'change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].selector',
    'change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].env',
    'change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].code_source.url',
    'change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].code_source.pattern',
    'change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].code_source.timeout_ms',
    'change_config.profiles.<profile>.lanes.testcases.auth.steps[].fields[].code_source.poll_interval_ms',
    'change_config.profiles.<profile>.lanes.testcases.auth.steps[].submit_selector',
    'change_config.profiles.<profile>.lanes.testcases.auth.steps[].wait_for_selector',
    'change_config.profiles.<profile>.lanes.testcases.auth.steps[].timeout_ms',
    # profiles.<profile>.lanes.a11y.auth (0.11.0): the same where-vs-what
    # exception, for the same reason. A profile may point the login at its own
    # environment; routes and threshold stay shared.
    'change_config.profiles.<profile>.lanes.a11y.auth.login_url',
    'change_config.profiles.<profile>.lanes.a11y.auth.email_env',
    'change_config.profiles.<profile>.lanes.a11y.auth.password_env',
    'change_config.profiles.<profile>.lanes.a11y.auth.email_selector',
    'change_config.profiles.<profile>.lanes.a11y.auth.password_selector',
    'change_config.profiles.<profile>.lanes.a11y.auth.submit_selector',
    'change_config.profiles.<profile>.lanes.a11y.auth.wait_for_selector',
    'change_config.profiles.<profile>.lanes.a11y.auth.timeout_ms',
    'change_config.profiles.<profile>.lanes.a11y.auth.steps[].url',
    'change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].selector',
    'change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].env',
    'change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].code_source.url',
    'change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].code_source.pattern',
    'change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].code_source.timeout_ms',
    'change_config.profiles.<profile>.lanes.a11y.auth.steps[].fields[].code_source.poll_interval_ms',
    'change_config.profiles.<profile>.lanes.a11y.auth.steps[].submit_selector',
    'change_config.profiles.<profile>.lanes.a11y.auth.steps[].wait_for_selector',
    'change_config.profiles.<profile>.lanes.a11y.auth.steps[].timeout_ms',
    # change_config.schedules (0.20.0): named schedules that run
    # some lanes on a clock against one profile, separate from the per-PR
    # sweep. A schedule's per-lane override is keyed by lane name and takes
    # that lane's own fields; zap.mode and k6.script are the two it exists for.
    'change_config.schedules.<schedule>.cron',
    'change_config.schedules.<schedule>.profile',
    'change_config.schedules.<schedule>.runner',
    'change_config.schedules.<schedule>.lanes',
    'change_config.schedules.<schedule>.zap.mode',
    'change_config.schedules.<schedule>.k6.script',
    # change_config.apps (0.4.0): a registry of the several genuinely
    # different apps one monorepo contains, each with its own config file
    # (change_config.apps.<app>.config). See the "change_config.apps" section
    # of the spec doc; an app file's own change_config: block accepts every
    # field documented above except change_config.apps.* itself.
    'change_config.apps.<app>.config',
    'change_config.apps.<app>.path',
    'change_config.apps.<app>.description',
    'change_config.apps.<app>.enabled',
    # change_policy: machine-checkable governance the merge gate enforces.
    'change_policy.protected_branches',
    # protected_refs (0.9.0): the superset of protected_branches that
    # also accepts tag:<glob> entries (trunk + tag releases). Unioned with
    # protected_branches and with every key under promotion:, never replacing
    # either. A repo with no tag: entries anywhere is bit-for-bit unaffected.
    'change_policy.protected_refs',
    'change_policy.gate.require_change_pass',
    # gate.require_on / gate.trunk (0.14.0): when the cf:change gate applies to
    # a PR merge. every_merge (the default, and the pre-0.14.0 behavior) gates
    # every merge into a protected branch; promotion gates only environment
    # promotions, and a PR merge into trunk is never one. Tags are always
    # promotions, so promotion never relaxes a tag rule.
    'change_policy.gate.require_on',
    'change_policy.gate.trunk',
    'change_policy.promotion.<ref>.review_required',
    'change_policy.promotion.<ref>.self_review_allowed',
    'change_policy.promotion.<ref>.require_change_pass',
    'change_policy.promotion.<ref>.ci_gate',
    'change_policy.promotion.<ref>.ci_skippable',
    # change_policy.promotion.<ref>.profile (0.2.0): scopes this promotion
    # target's require_change_pass gate to one named change_config profile's
    # own recorded run, instead of any profile-less comprehensive run.
    'change_policy.promotion.<ref>.profile',
    # promotion.<ref>.apps (0.4.0): restricts which change_config.apps
    # entries' comprehensive passes gate this promotion target. Omitted,
    # every registered enabled app is required.
    'change_policy.promotion.<ref>.apps',
    # promotion.<ref>.environment (0.9.0): human label for this
    # promotion target, used in deny messages and doctor output. Defaults to
    # the key itself; most useful when a tag pattern (tag:release/*/v*) does
    # not read as an environment name on its own.
    'change_policy.promotion.<ref>.environment',
    # promotion.<ref>.require_trunk_ancestor (0.9.0): tag rules only.
    # The tagged commit must be an ancestor of (or equal to) the named
    # branch. Restores what branch topology encoded structurally (a commit is
    # on staging by construction) for a trunk topology, where it must be
    # stated instead of derived.
    'change_policy.promotion.<ref>.require_trunk_ancestor',
    # promotion.<ref>.require_prior_tag (0.9.0): tag rules only. A
    # published tag matching this glob must already point at the same
    # commit: the trunk-topology equivalent of "production only merges from
    # staging".
    'change_policy.promotion.<ref>.require_prior_tag',
    # promotion.<ref>.require_testcases (0.10.0): additionally requires the
    # recorded comprehensive pass for this ref to carry a passing testcases
    # lane, so a repo can state that a merge here is gated on its regression
    # cases specifically and not only on the aggregate verdict.
    'change_policy.promotion.<ref>.require_testcases',
    # promotion.<ref>.require_scheduled (0.20.0): an opt-in
    # freshness gate; the named schedule must have passed within
    # max_age_days. Off unless a rule sets it; PR merges never wait on it.
    'change_policy.promotion.<ref>.require_scheduled.<schedule>.max_age_days',
    # require_approval_proof (0.25.0): local accepts any verified approval
    # proof, remote only one carrying a console receipt; unset, a record with
    # no proof still passes with a warning. An invalid proof always fails.
    'change_policy.require_approval_proof',
    # approval_pins (0.26.0): the console receipt key fingerprint
    # (sha256:<hex> of its SubjectPublicKeyInfo DER) and rpId the local pins
    # must equal under require_approval_proof: passkey. Read from the base or
    # default branch, never the working tree.
    'change_policy.approval_pins.receipt_key_fingerprint',
    'change_policy.approval_pins.rp_id',
    # approvers (0.41.0): several approval consoles, each its own rp_id and
    # receipt key; any listed approver satisfies the gate. Mutually exclusive
    # with approval_pins, which stays the one-approver shorthand.
    'change_policy.approvers[].id',
    'change_policy.approvers[].rp_id',
    'change_policy.approvers[].receipt_key_fingerprint',
    'change_policy.admin_bypass.allowed',
    'change_policy.admin_bypass.require_change_pass',
    'change_policy.admin_bypass.conditions',
    # admin_bypass.carve_out_paths (0.26.0): globs (File.fnmatch with
    # FNM_PATHNAME, ** crossing directories) naming the files whose change
    # makes a PR a carve-out, read from the PR base policy.
    'change_policy.admin_bypass.carve_out_paths',
    # required_checks and required_check_app_id (0.40.0): the check runs GitHub
    # CI must pass at the exact head, and the app that must have posted them,
    # verified by the merge guard and the ready bar. Read from the PR base.
    'change_policy.required_checks',
    'change_policy.required_check_app_id',
    # required_check_workflows.<context> (0.40.0): the workflow file path
    # (.github/workflows/<file>) whose run alone may satisfy that context.
    'change_policy.required_check_workflows.<context>',
    # change_policy.trackers.<tracker> (0.19.0): the per-project tracker
    # workflow, validated by TrackerPolicy. Roles only, never a person.
    #   <event> a cf event (dispatch, agent_started, asked, pr_opened, merged,
    #           staging_passed, escalated) or release:<ref>
    #   <state> any entry of change_policy.trackers.<tracker>.states
    'change_policy.trackers.<tracker>.states',
    'change_policy.trackers.<tracker>.transitions.<event>.to',
    'change_policy.trackers.<tracker>.transitions.<event>.comment',
    'change_policy.trackers.<tracker>.transitions.<event>.evidence',
    'change_policy.trackers.<tracker>.evidence.deploy_run.workflow',
    'change_policy.trackers.<tracker>.evidence.check.source',
    'change_policy.trackers.<tracker>.evidence.check.argv',
    'change_policy.trackers.<tracker>.evidence.check.cwd',
    'change_policy.trackers.<tracker>.evidence.check.timeout_s',
    'change_policy.trackers.<tracker>.evidence.check.name',
    'change_policy.trackers.<tracker>.evidence.check.prompt',
    'change_policy.trackers.<tracker>.handoffs.<state>',
    'change_policy.trackers.<tracker>.locks.estimates',
    'change_policy.trackers.<tracker>.locks.move_between_boards',
    'change_policy.trackers.<tracker>.locks.rename',
    # change_config.runners, backups, maintenance and operations plus
    # change_policy.prod_guard (0.29.0): the bounded prod runner. Validated by
    # ChangeProdSchema with schema-fixed floors.
    'change_config.runners.<runner>.kind',
    'change_config.runners.<runner>.workflow',
    'change_config.runners.<runner>.environments.<profile>',
    'change_config.runners.<runner>.oidc_roles.<profile>',
    'change_config.runners.<runner>.region',
    'change_config.runners.<runner>.claim_role',
    'change_config.runners.<runner>.claim_table',
    'change_config.runners.<runner>.reconcile_role',
    'change_config.backups.<backup>.kind',
    'change_config.backups.<backup>.target',
    'change_config.backups.<backup>.targets.<profile>',
    'change_config.backups.<backup>.provider',
    'change_config.backups.<backup>.snapshot.argv',
    'change_config.backups.<backup>.snapshot.timeout_s',
    'change_config.backups.<backup>.verify.argv',
    'change_config.backups.<backup>.verify.timeout_s',
    'change_config.backups.<backup>.pitr.required_hours',
    'change_config.backups.<backup>.pitr_source',
    'change_config.backups.<backup>.restore_probe.schedule',
    'change_config.backups.<backup>.restore_probe.argv',
    'change_config.backups.<backup>.restore_probe.timeout_s',
    'change_config.backups.<backup>.restore_probe.max_age_days',
    'change_config.backups.<backup>.restore_probe.oidc_roles.<profile>',
    'change_config.maintenance.windows.<window>.cron',
    'change_config.maintenance.windows.<window>.duration_minutes',
    'change_config.maintenance.windows.<window>.tz',
    'change_config.maintenance.enter.argv',
    'change_config.maintenance.enter.timeout_s',
    'change_config.maintenance.verify.argv',
    'change_config.maintenance.verify.timeout_s',
    'change_config.maintenance.exit.argv',
    'change_config.maintenance.exit.timeout_s',
    'change_config.operations.<op>.class',
    'change_config.operations.<op>.runner',
    'change_config.operations.<op>.argv',
    'change_config.operations.<op>.cwd',
    'change_config.operations.<op>.params.<param>.type',
    'change_config.operations.<op>.params.<param>.pattern',
    'change_config.operations.<op>.params.<param>.per_environment',
    'change_config.operations.<op>.backup',
    'change_config.operations.<op>.maintenance',
    'change_config.operations.<op>.online_safe.reason',
    'change_config.operations.<op>.verify.argv',
    'change_config.operations.<op>.verify.timeout_s',
    'change_config.operations.<op>.timeout_s',
    'change_config.operations.<op>.estimate.minutes',
    'change_config.operations.<op>.estimate.cost_usd',
    'change_config.operations.<op>.staging_first',
    'change_config.operations.<op>.row_threshold',
    'change_policy.prod_guard.approval.via',
    'change_policy.prod_guard.approval.factors',
    'change_policy.prod_guard.approval.proof',
    'change_policy.prod_guard.approval.ttl_minutes',
    'change_policy.prod_guard.dispatch_gate',
    'change_policy.prod_guard.require_staging_first',
    'change_policy.prod_guard.refuse_without_pitr',
    'change_policy.prod_guard.max_concurrent_ops',
    # change_policy.delivery (0.24.0): the governance joined to each
    # change_config.delivery rollout by name: guards, pacing, checkpoints
    # and the breach response, with floors ChangeDeliverySchema enforces.
    'change_policy.delivery.require_rollout',
    'change_policy.delivery.verdicts.max_telemetry_age_s',
    'change_policy.delivery.verdicts.heartbeat_max_gap_minutes',
    'change_policy.delivery.notify.dm',
    'change_policy.delivery.notify.page',
    'change_policy.delivery.one_way_door_paths',
    'change_policy.delivery.rollouts.<rollout>.guards.new_5xx_on_flagged_spans.max',
    'change_policy.delivery.rollouts.<rollout>.guards.new_exceptions_on_flagged_spans.max',
    'change_policy.delivery.rollouts.<rollout>.guards.p95_ms_vs_baseline.max_ratio',
    'change_policy.delivery.rollouts.<rollout>.guards.p95_ms_vs_baseline.baseline',
    'change_policy.delivery.rollouts.<rollout>.pacing.advance',
    'change_policy.delivery.rollouts.<rollout>.pacing.money_affecting',
    'change_policy.delivery.rollouts.<rollout>.human_checkpoints',
    'change_policy.delivery.rollouts.<rollout>.on_breach.immediate',
    'change_policy.delivery.rollouts.<rollout>.on_breach.then',
    'change_policy.delivery.rollouts.<rollout>.on_breach.triage.fix_budget_minutes',
    'change_policy.delivery.rollouts.<rollout>.on_breach.triage.fix_attempts',
    'change_policy.delivery.rollouts.<rollout>.on_breach.triage.gate.kind',
    'change_policy.delivery.rollouts.<rollout>.on_breach.triage.gate.min_score',
    'change_policy.delivery.rollouts.<rollout>.on_breach.triage.notify',
    'change_policy.delivery.rollouts.<rollout>.on_breach.triage.page_human_when',
    'change_policy.delivery.rollouts.<rollout>.on_breach.triage.dispatch_timeout_minutes',
    'change_policy.delivery.rollouts.<rollout>.on_breach.triage.ack_timeout_minutes',
    'change_policy.delivery.rollouts.<rollout>.on_breach.triage.reenable.after',
    'change_policy.delivery.rollouts.<rollout>.on_breach.triage.reenable.cohort',
    # contributors_team: (0.5.0) the third top-level block. It registers the
    # repo with a contributors team and, under `artifacts`, with that team's
    # shared findings-artifact area. The first three fields predate this
    # version in the code (contributors_team.rb has always read them) and are
    # documented here for the first time, so the registry finally covers every
    # frontmatter key change-fabric reads rather than only two of the three
    # blocks.
    'contributors_team.team_id',
    'contributors_team.public_key_ed25519',
    'contributors_team.contributors[].id',
    'contributors_team.contributors[].name',
    # contributors_team.organization / .team (0.6.0): the repo's team on the
    # hosted platform, by slug. Committed rather than derived from the API key
    # because they name the team in a form a human reading the file recognises,
    # and because together they are the Keychain account the key is stored
    # under.
    'contributors_team.organization',
    'contributors_team.team',
    # contributors_team.platform (0.6.0): publishing through the hosted
    # artifacts service. Its presence is what turns per-run artifact publishing
    # on, and what makes this the primary shape when the deprecated
    # `artifacts:` block below is also present. Nothing here is a credential:
    # `api_key_env` names the env var a team API key arrives in, never the key,
    # and `basic_auth` names env vars for the staging-wide fence in front of the
    # API, never their values. No bucket, prefix, or distribution appears here
    # at all: the service owns every one of them.
    'contributors_team.platform.enabled',
    'contributors_team.platform.api_url',
    'contributors_team.platform.api_key_env',
    'contributors_team.platform.team_id',
    'contributors_team.platform.basic_auth.username_env',
    'contributors_team.platform.basic_auth.password_env',
    'contributors_team.platform.media.screenshots',
    'contributors_team.platform.media.video',
    'contributors_team.platform.media.video_fps',
    # contributors_team.artifacts (0.5.0, DEPRECATED at 0.6.0, removed at
    # 0.7.0): the per-team S3 + CloudFront area a team provisioned for itself
    # before the hosted service existed. Still parsed, so a repo that has not
    # migrated still resolves a configuration and still builds its bundle, but
    # `platform:` above supersedes it and wins whenever both are present.
    'contributors_team.artifacts.enabled',
    'contributors_team.artifacts.bucket',
    'contributors_team.artifacts.region',
    'contributors_team.artifacts.aws_profile',
    'contributors_team.artifacts.distribution_id',
    'contributors_team.artifacts.domain',
    'contributors_team.artifacts.manifest_table',
    'contributors_team.artifacts.basic_auth.username',
    'contributors_team.artifacts.basic_auth.ssm_parameter',
    'contributors_team.artifacts.basic_auth.secret_ref',
    'contributors_team.artifacts.media.screenshots',
    'contributors_team.artifacts.media.video',
    'contributors_team.artifacts.media.video_fps'
  ].freeze
  # Scheduled lanes (0.35.0).
  SCHEDULED_LANE_KEYS = %w[id run result_file deployed_sha_cmd cadence timeout_minutes dispatch_inputs matrix sinks].freeze
  SCHEDULED_LANE_CADENCES = %w[nightly weekly dispatch-only].freeze
  SCHEDULED_LANE_DISPATCH_INPUTS = %w[ref lanes matrix release_tag approved_keys].freeze
  SCHEDULED_LANE_ID = /\A[a-z0-9][a-z0-9-]*\z/
  MATRIX_MODES = %w[off touched-one-at-a-time].freeze
  MATRIX_KEYS = %w[mode touched_cmd flip_cmd revert_cmd read_cmd list_on_cmd ledger_cmd ledger_credential_env lock_group
                   max_flags revert_headroom_seconds settle_seconds forbid_envs].freeze
  MATRIX_REQUIRED_CMDS = %w[touched_cmd flip_cmd revert_cmd read_cmd list_on_cmd ledger_cmd lock_group].freeze
  SINK_TYPES = %w[github_issue release_comment chat_dm].freeze
  SINK_KEYS = %w[type labels assignee_on_app_failure assignee_on_infra_failure cmd].freeze
  # An environment a matrix may never touch, whatever forbid_envs says.
  PROTECTED_ENVS = %w[production].freeze
  # The test_quality block's accepted keys (0.39.0).
  TEST_QUALITY_KEYS = %w[risky_paths].freeze
  # The design block's accepted keys and parity statuses (0.13.0).
  DESIGN_KEYS = %w[tokens tailwind figma parity roast critic_rounds default_target targets].freeze
  # Design targets (0.18.0).
  DESIGN_TARGET_KEYS = %w[app source theme components kit output reference].freeze
  DESIGN_TARGET_SOURCES = %w[tokens tailwind css].freeze
  DESIGN_REFERENCE_KEYS = %w[base_url routes auth].freeze
  DESIGN_ROUTE_KEYS = %w[path mask].freeze
  # A reference.auth block takes the lane login-flow shape
  # (lanes.browserless.auth), so a secret is only ever named by an env var.
  REFERENCE_AUTH_KEYS = %w[login_url email_env password_env email_selector password_selector
                           submit_selector wait_for_selector timeout_ms steps].freeze
  REFERENCE_AUTH_STEP_KEYS = %w[url fields submit_selector wait_for_selector timeout_ms].freeze
  REFERENCE_AUTH_FIELD_KEYS = %w[selector env code_source].freeze
  REFERENCE_AUTH_CODE_SOURCE_KEYS = %w[url pattern timeout_ms poll_interval_ms].freeze
  REFERENCE_AUTH_LANES = %w[browserless a11y testcases].freeze
  ENV_NAME = /\A[A-Z_][A-Z0-9_]*\z/
  TARGET_NAME = /\A[a-z0-9][a-z0-9_-]{0,62}\z/
  DESIGN_FIGMA_KEYS = %w[url variables_snapshot code_connect].freeze
  DESIGN_PARITY_KEYS = %w[default areas].freeze
  DESIGN_AREA_KEYS = %w[match status reason].freeze
  DESIGN_ROAST_KEYS = %w[auto target rounds max_usd model kind audience].freeze
  # The artifact kinds a roast judges against: video (explainer, promo, demo) and
  # text (email, doc, pr, post). A storyboard review.kind is video only.
  VIDEO_REVIEW_KINDS = %w[explainer promo demo].freeze
  REVIEW_KINDS = (VIDEO_REVIEW_KINDS + %w[email doc pr post]).freeze
  PARITY_STATUSES = %w[must_match intentional unreviewed].freeze
  # The accepted change_policy.gate.require_on values (0.14.0).
  GATE_SCOPES = %w[every_merge promotion].freeze
  GATE_KEYS = %w[require_on trunk require_change_pass].freeze

  APPROVAL_PROOF_LEVELS = %w[local remote passkey].freeze
  RECEIPT_KEY_FINGERPRINT = /\Asha256:[0-9a-f]{64}\z/
  # The GitHub App id of GitHub Actions, the default required_check_app_id.
  GITHUB_ACTIONS_APP_ID = 15_368

  def self.approval_proof_errors(policy)
    return [] unless policy.is_a?(Hash)

    errors = []
    if policy.key?('require_approval_proof') && !APPROVAL_PROOF_LEVELS.include?(policy['require_approval_proof'])
      errors << "change_policy.require_approval_proof must be one of #{APPROVAL_PROOF_LEVELS.join(', ')}"
    end
    errors + approval_pins_errors(policy) + carve_out_paths_errors(policy) + required_checks_errors(policy)
  end

  # change_policy.approval_pins (0.26.0): required under passkey, and when
  # present both fields must be well formed. change_policy.approvers (0.41.0)
  # satisfies the passkey requirement in its place; the two are mutually
  # exclusive.
  def self.approval_pins_errors(policy)
    return [ 'change_policy: approvers and approval_pins are mutually exclusive' ] if policy.key?('approvers') && policy.key?('approval_pins')
    return approvers_proof_errors(policy) if policy.key?('approvers')

    pins = policy['approval_pins']
    if pins.nil?
      return policy['require_approval_proof'] == 'passkey' ? [ 'change_policy.approval_pins is required by require_approval_proof: passkey' ] : []
    end
    return [ 'change_policy.approval_pins must be a mapping' ] unless pins.is_a?(Hash)

    errors = []
    errors << 'change_policy.approval_pins.receipt_key_fingerprint must be sha256:<64 hex>' unless receipt_key_fingerprint?(pins['receipt_key_fingerprint'])
    errors << 'change_policy.approval_pins.rp_id must be a host name' unless approval_rp_id?(pins['rp_id'])
    errors
  end

  # approvers requires passkey: a toolkit older than 0.41.0 ignores the key,
  # and at any other level would read the repo as unpinned and accept any console.
  def self.approvers_proof_errors(policy)
    errors = approvers_errors(policy['approvers'])
    errors << 'change_policy.approvers requires require_approval_proof: passkey' unless policy['require_approval_proof'] == 'passkey'
    errors
  end

  APPROVER_KEYS = %w[id rp_id receipt_key_fingerprint].freeze
  APPROVER_ID = /\A[a-z0-9][a-z0-9_-]{0,31}\z/
  # The id a legacy approval_pins console is given, so no listed one may take it.
  LEGACY_APPROVER_ID = 'default'

  def self.receipt_key_fingerprint?(value) = value.is_a?(String) && value.match?(RECEIPT_KEY_FINGERPRINT)
  def self.approval_rp_id?(value) = value.is_a?(String) && value.match?(/\A[a-z0-9-]+(\.[a-z0-9-]+)*\z/)

  # change_policy.approvers (0.41.0): a non-empty list of { id, rp_id,
  # receipt_key_fingerprint }, each field unique across the list.
  def self.approvers_errors(list)
    return [ 'change_policy.approvers must be a non-empty list' ] unless list.is_a?(Array) && !list.empty?

    errors = list.each_with_index.flat_map { |entry, index| approver_errors(entry, "change_policy.approvers[#{index}]") }
    return errors unless errors.empty?

    APPROVER_KEYS.filter_map do |key|
      dupes = list.map { |entry| entry[key] }.tally.select { |_, count| count > 1 }.keys
      "change_policy.approvers[].#{key} must be unique (repeated: #{dupes.join(', ')})" unless dupes.empty?
    end
  end

  def self.approver_errors(entry, field)
    return [ "#{field} must be a mapping" ] unless entry.is_a?(Hash)
    return [ "#{field} must have exactly the keys #{APPROVER_KEYS.join(', ')}" ] unless entry.keys.map(&:to_s).sort == APPROVER_KEYS.sort

    errors = []
    errors << "#{field}.id must be a lowercase slug of up to 32 characters" unless entry['id'].is_a?(String) && entry['id'].match?(APPROVER_ID)
    errors << "#{field}.id must not be #{LEGACY_APPROVER_ID}, which names an approval_pins console" if entry['id'] == LEGACY_APPROVER_ID
    errors << "#{field}.rp_id must be a host name" unless approval_rp_id?(entry['rp_id'])
    errors << "#{field}.receipt_key_fingerprint must be sha256:<64 hex>" unless receipt_key_fingerprint?(entry['receipt_key_fingerprint'])
    errors
  end

  def self.carve_out_paths_errors(policy)
    bypass = policy['admin_bypass']
    return [] unless bypass.is_a?(Hash) && bypass.key?('carve_out_paths')

    paths = bypass['carve_out_paths']
    return [] if paths.is_a?(Array) && paths.all? { |path| path.is_a?(String) && !path.strip.empty? }

    [ 'change_policy.admin_bypass.carve_out_paths must be a list of non-empty glob strings' ]
  end

  # The one shape test for change_policy.required_checks (0.40.0): a list,
  # possibly empty, of non-empty strings. The validator and ChangePolicy (and
  # so the merge guard) both ask it, so they cannot disagree.
  def self.required_checks_valid?(checks)
    checks.is_a?(Array) && checks.all? { |check| check.is_a?(String) && !check.strip.empty? }
  end

  def self.required_check_app_id_valid?(id) = id.is_a?(Integer) && id.positive?

  def self.required_check_workflows_valid?(map)
    map.is_a?(Hash) && map.all? { |name, path| [ name, path ].all? { |value| value.is_a?(String) && !value.strip.empty? } }
  end

  # change_policy.required_checks (0.40.0) and required_check_app_id.
  def self.required_checks_errors(policy)
    errors = []
    if policy.key?('required_checks') && !required_checks_valid?(policy['required_checks'])
      errors << 'change_policy.required_checks must be a list of check run names'
    end
    if policy.key?('required_check_app_id') && !required_check_app_id_valid?(policy['required_check_app_id'])
      errors << 'change_policy.required_check_app_id must be a positive integer'
    end
    if policy.key?('required_check_workflows') && !required_check_workflows_valid?(policy['required_check_workflows'])
      errors << 'change_policy.required_check_workflows must map each check run name to a workflow file path'
    end
    errors
  end

  # Every problem with change_policy.gate.require_on / gate.trunk, as messages
  # naming the field. Empty when both are absent or valid.
  def self.gate_errors(policy)
    return [] unless policy.is_a?(Hash) && policy.key?('gate')

    gate = policy['gate']
    return [ 'change_policy.gate must be a mapping' ] unless gate.is_a?(Hash)

    errors = unknown_keys(gate, GATE_KEYS, 'change_policy.gate')
    if gate.key?('require_on') && !GATE_SCOPES.include?(gate['require_on'])
      errors << "change_policy.gate.require_on must be one of #{GATE_SCOPES.join(', ')}"
    end
    errors << 'change_policy.gate.trunk must be a non-empty string' if gate.key?('trunk') && !present?(gate['trunk'])
    if gate.key?('require_change_pass') && !boolean?(gate['require_change_pass'])
      errors << 'change_policy.gate.require_change_pass must be a boolean'
    end
    errors
  end

  # Every problem with a change_config.design block, as messages naming the
  # field. Empty when the block is absent or valid. Shared by ChangeConfig's
  # validator and DesignConfig so the rules live in one place.
  #
  # apps is the list of change_config.apps names a target's `app` may link
  # (0.18.0). Passing :unchecked skips that one check, for a caller that only
  # holds the design block; every other rule still applies.
  def self.design_errors(design, apps: :unchecked)
    return [] if design.nil?
    return [ 'change_config.design must be a mapping' ] unless design.is_a?(Hash)

    errors = unknown_keys(design, DESIGN_KEYS, 'change_config.design')
    errors.concat(targets_errors(design, apps))
    errors << 'change_config.design.tokens must be a string' if design.key?('tokens') && !design['tokens'].is_a?(String)
    errors << 'change_config.design.tailwind must be a boolean' if design.key?('tailwind') && !boolean?(design['tailwind'])
    errors.concat(figma_errors(design['figma'])) if design.key?('figma')
    errors.concat(parity_errors(design['parity'])) if design.key?('parity')
    errors.concat(roast_errors(design['roast'])) if design.key?('roast')
    if design.key?('critic_rounds') && !int_in?(design['critic_rounds'], 1..5)
      errors << 'change_config.design.critic_rounds must be an integer from 1 to 5'
    end
    errors
  end

  # Every problem with a change_config.test_quality block (0.39.0), as messages
  # naming the field. Empty when the block is absent or valid.
  def self.test_quality_errors(block)
    return [] if block.nil?

    field = 'change_config.test_quality'
    return [ "#{field} must be a mapping" ] unless block.is_a?(Hash)

    errors = unknown_keys(block, TEST_QUALITY_KEYS, field)
    errors.concat(risky_paths_errors(block['risky_paths'], "#{field}.risky_paths")) if block.key?('risky_paths')
    errors
  end

  def self.risky_paths_errors(paths, field)
    return [ "#{field} must be a list of repo-relative globs" ] unless paths.is_a?(Array)

    paths.each_with_index.filter_map do |glob, index|
      problem = risky_glob_problem(glob)
      "#{field}[#{index}] #{problem}" if problem
    end
  end

  def self.risky_glob_problem(glob)
    return 'must be a non-empty string' unless present?(glob)
    return 'must be repo-relative, not absolute' if glob.start_with?('/', '~') || glob.match?(/\A[A-Za-z]:/)
    return 'must use / separators, not a backslash' if glob.include?('\\')
    return 'must not contain a ".." segment' if glob.split('/').include?('..')

    nil
  end

  # change_config.design.targets and default_target (0.18.0).
  def self.targets_errors(design, apps)
    field = 'change_config.design'
    errors = []
    targets = design['targets']
    if design.key?('targets')
      return [ "#{field}.targets must be a non-empty mapping" ] unless targets.is_a?(Hash) && !targets.empty?

      flat = %w[tokens tailwind].select { |k| design.key?(k) }
      unless flat.empty?
        errors << "#{field} sets both #{flat.map { |k| "#{field}.#{k}" }.join(' and ')} and #{field}.targets; " \
                  'the flat form is shorthand for one target, so move it into a target entry'
      end
      targets.each { |name, target| errors.concat(target_errors(name.to_s, target, apps)) }
    end
    errors.concat(default_target_errors(design, targets))
  end

  def self.default_target_errors(design, targets)
    return [] unless design.key?('default_target')

    field = 'change_config.design.default_target'
    return [ "#{field} must be a non-empty string" ] unless present?(design['default_target'])
    return [ "#{field} requires change_config.design.targets" ] unless targets.is_a?(Hash)
    return [] if targets.key?(design['default_target'])

    [ "#{field} names unknown target '#{design['default_target']}' (known: #{targets.keys.join(', ')})" ]
  end

  def self.target_errors(name, target, apps)
    field = "change_config.design.targets.#{name}"
    errors = []
    errors << "#{field}: target name must match #{TARGET_NAME.source}" unless name.match?(TARGET_NAME)
    return errors << "#{field} must be a mapping" unless target.is_a?(Hash)

    errors.concat(unknown_keys(target, DESIGN_TARGET_KEYS, field))
    errors << "#{field}.source must be one of #{DESIGN_TARGET_SOURCES.join(', ')}" unless DESIGN_TARGET_SOURCES.include?(target['source'])
    errors << "#{field}.theme must be a non-empty string" unless present?(target['theme'])
    %w[components kit output].each do |key|
      errors << "#{field}.#{key} must be a non-empty string" if target.key?(key) && !present?(target[key])
    end
    errors.concat(target_app_errors(field, target, apps))
    errors.concat(reference_errors(target['reference'], "#{field}.reference")) if target.key?('reference')
    if target['reference'].is_a?(Hash) && target['reference']['auth'].is_a?(String) && !target.key?('app')
      errors << "#{field}.reference.auth names a lane, which needs #{field}.app to say whose lane"
    end
    errors
  end

  def self.target_app_errors(field, target, apps)
    return [] unless target.key?('app')
    return [ "#{field}.app must be a non-empty string" ] unless present?(target['app'])
    return [] if apps == :unchecked || Array(apps).map(&:to_s).include?(target['app'])

    [ "#{field}.app names '#{target['app']}', which is not an entry of change_config.apps" ]
  end

  def self.reference_errors(reference, field)
    return [ "#{field} must be a mapping" ] unless reference.is_a?(Hash)

    errors = unknown_keys(reference, DESIGN_REFERENCE_KEYS, field)
    errors << "#{field}.base_url must be a non-empty string" if reference.key?('base_url') && !present?(reference['base_url'])
    routes = reference['routes']
    if !routes.is_a?(Array) || routes.empty?
      errors << "#{field}.routes must be a non-empty list"
    else
      routes.each_with_index { |route, i| errors.concat(reference_route_errors(route, "#{field}.routes[#{i}]")) }
    end
    errors.concat(reference_auth_errors(reference['auth'], "#{field}.auth")) if reference.key?('auth')
    errors
  end

  def self.reference_route_errors(route, field)
    return [ "#{field} must be a mapping" ] unless route.is_a?(Hash)

    errors = unknown_keys(route, DESIGN_ROUTE_KEYS, field)
    errors << "#{field}.path must be a string starting with /" unless route['path'].is_a?(String) && route['path'].start_with?('/')
    if route.key?('mask') && !(route['mask'].is_a?(Array) && route['mask'].all? { |m| present?(m) })
      errors << "#{field}.mask must be a list of CSS selectors"
    end
    errors
  end

  # reference.auth is either the string name of a lane whose auth block the
  # linked app already defines (for example `browserless`), or a login-flow
  # block of the lane shape. Secrets appear only as env var names: a literal
  # credential key is an unknown key, and every *_env / env value must be an
  # env var name.
  def self.reference_auth_errors(auth, field)
    return [] if auth.is_a?(String) && REFERENCE_AUTH_LANES.include?(auth)
    if auth.is_a?(String)
      return [ "#{field} names '#{auth}', which is not a login-driving lane (#{REFERENCE_AUTH_LANES.join(', ')})" ]
    end

    return [ "#{field} must be a lane name or a login-flow mapping" ] unless auth.is_a?(Hash)

    errors = unknown_keys(auth, REFERENCE_AUTH_KEYS, field)
    errors.concat(env_name_errors(auth, field))
    steps = auth.fetch('steps', [])
    return errors << "#{field}.steps must be a list" unless steps.is_a?(Array)

    steps.each_with_index { |step, i| errors.concat(auth_step_errors(step, "#{field}.steps[#{i}]")) }
    errors
  end

  def self.auth_step_errors(step, field)
    return [ "#{field} must be a mapping" ] unless step.is_a?(Hash)

    errors = unknown_keys(step, REFERENCE_AUTH_STEP_KEYS, field)
    fields = step.fetch('fields', [])
    return errors << "#{field}.fields must be a list" unless fields.is_a?(Array)

    fields.each_with_index do |entry, i|
      sub = "#{field}.fields[#{i}]"
      next errors << "#{sub} must be a mapping" unless entry.is_a?(Hash)

      errors.concat(unknown_keys(entry, REFERENCE_AUTH_FIELD_KEYS, sub))
      errors.concat(env_name_errors(entry, sub))
      source = entry['code_source']
      errors.concat(unknown_keys(source, REFERENCE_AUTH_CODE_SOURCE_KEYS, "#{sub}.code_source")) if source.is_a?(Hash)
    end
    errors
  end

  def self.env_name_errors(hash, field)
    hash.select { |k, _| k.to_s == 'env' || k.to_s.end_with?('_env') }.filter_map do |key, value|
      next if value.is_a?(String) && value.match?(ENV_NAME)

      "#{field}.#{key} must name an env var (#{ENV_NAME.source}), never carry a literal value"
    end
  end

  def self.figma_errors(figma)
    field = 'change_config.design.figma'
    return [ "#{field} must be a mapping" ] unless figma.is_a?(Hash)

    errors = unknown_keys(figma, DESIGN_FIGMA_KEYS, field)
    if figma.key?('url') && FigmaUrl.parse(figma['url']).nil?
      errors << "#{field}.url is not a Figma file URL: #{figma['url'].inspect}"
    end
    errors << "#{field}.variables_snapshot must be a string" if figma.key?('variables_snapshot') && !figma['variables_snapshot'].is_a?(String)
    errors << "#{field}.code_connect must be a boolean" if figma.key?('code_connect') && !boolean?(figma['code_connect'])
    errors
  end

  def self.parity_errors(parity)
    field = 'change_config.design.parity'
    return [ "#{field} must be a mapping" ] unless parity.is_a?(Hash)

    errors = unknown_keys(parity, DESIGN_PARITY_KEYS, field)
    if parity.key?('default') && !PARITY_STATUSES.include?(parity['default'])
      errors << "#{field}.default must be one of #{PARITY_STATUSES.join(', ')}"
    end
    areas = parity.fetch('areas', [])
    return errors << "#{field}.areas must be a list" unless areas.is_a?(Array)

    areas.each_with_index { |area, i| errors.concat(area_errors(area, "#{field}.areas[#{i}]")) }
    errors
  end

  def self.area_errors(area, field)
    return [ "#{field} must be a mapping" ] unless area.is_a?(Hash)

    errors = unknown_keys(area, DESIGN_AREA_KEYS, field)
    errors << "#{field}.match must be a non-empty string" unless present?(area['match'])
    errors << "#{field}.status must be one of #{PARITY_STATUSES.join(', ')}" unless PARITY_STATUSES.include?(area['status'])
    if area['status'] == 'intentional' && !present?(area['reason'])
      errors << "#{field}.reason is required when status is intentional"
    end
    errors
  end

  def self.roast_errors(roast)
    field = 'change_config.design.roast'
    return [ "#{field} must be a mapping" ] unless roast.is_a?(Hash)

    errors = unknown_keys(roast, DESIGN_ROAST_KEYS, field)
    errors << "#{field}.auto must be a boolean" if roast.key?('auto') && !boolean?(roast['auto'])
    if roast.key?('target') && !(roast['target'].is_a?(Numeric) && roast['target'].between?(0, 10))
      errors << "#{field}.target must be a number from 0 to 10"
    end
    errors << "#{field}.rounds must be an integer of at least 1" if roast.key?('rounds') && !int_in?(roast['rounds'], 1..)
    if roast.key?('max_usd') && !(roast['max_usd'].is_a?(Numeric) && roast['max_usd'].positive?)
      errors << "#{field}.max_usd must be a number greater than 0"
    end
    errors << "#{field}.model must be a string or null" if roast.key?('model') && !nullable_string?(roast['model'])
    errors.concat(roast_review_errors(roast, field))
  end

  def self.roast_review_errors(roast, field)
    errors = []
    errors << "#{field}.kind must be one of #{REVIEW_KINDS.join(', ')} or null" if roast.key?('kind') && !(roast['kind'].nil? || REVIEW_KINDS.include?(roast['kind']))
    errors << "#{field}.audience must be a string or null" if roast.key?('audience') && !nullable_string?(roast['audience'])
    errors
  end

  # Every problem with a top-level scheduled_lanes list (0.35.0), as messages
  # naming the field. Empty when the list is absent or valid.
  def self.scheduled_lanes_errors(lanes)
    return [] if lanes.nil?
    return [ 'scheduled_lanes must be a list' ] unless lanes.is_a?(Array)

    errors = lanes.each_with_index.flat_map { |lane, index| scheduled_lane_errors(lane, "scheduled_lanes[#{index}]") }
    ids = lanes.filter_map { |lane| lane['id'] if lane.is_a?(Hash) }
    dupes = ids.tally.select { |_, count| count > 1 }.keys
    errors << "scheduled_lanes repeats id(s): #{dupes.join(', ')}" unless dupes.empty?
    errors
  end

  def self.scheduled_lane_errors(lane, field)
    return [ "#{field} must be a mapping" ] unless lane.is_a?(Hash)

    errors = unknown_keys(lane, SCHEDULED_LANE_KEYS, field)
    errors << "#{field}.id must match #{SCHEDULED_LANE_ID.source}" unless lane['id'].is_a?(String) && lane['id'].match?(SCHEDULED_LANE_ID)
    %w[run result_file].each { |key| errors << "#{field}.#{key} is required (a non-empty string)" unless present?(lane[key]) }
    errors << "#{field}.deployed_sha_cmd must be a non-empty string" if lane.key?('deployed_sha_cmd') && !present?(lane['deployed_sha_cmd'])
    errors << "#{field}.cadence must be one of #{SCHEDULED_LANE_CADENCES.join(', ')}" unless SCHEDULED_LANE_CADENCES.include?(lane['cadence'])
    errors << "#{field}.timeout_minutes is required (an integer from 1 to 360)" unless int_in?(lane['timeout_minutes'], 1..360)
    errors.concat(dispatch_input_errors(lane['dispatch_inputs'], field)) if lane.key?('dispatch_inputs')
    errors.concat(matrix_errors(lane['matrix'], "#{field}.matrix")) if lane.key?('matrix')
    errors.concat(sinks_errors(lane['sinks'], "#{field}.sinks")) if lane.key?('sinks')
    errors
  end

  def self.dispatch_input_errors(inputs, field)
    unless inputs.is_a?(Array) && inputs.all?(String)
      return [ "#{field}.dispatch_inputs must be a list of #{SCHEDULED_LANE_DISPATCH_INPUTS.join(', ')}" ]
    end

    unknown = inputs - SCHEDULED_LANE_DISPATCH_INPUTS
    unknown.empty? ? [] : [ "#{field}.dispatch_inputs lists unknown input(s): #{unknown.join(', ')}" ]
  end

  def self.matrix_errors(matrix, field)
    return [ "#{field} must be a mapping" ] unless matrix.is_a?(Hash)

    errors = unknown_keys(matrix, MATRIX_KEYS, field)
    errors << "#{field}.mode must be one of #{MATRIX_MODES.join(', ')}" unless MATRIX_MODES.include?(matrix['mode'])
    MATRIX_REQUIRED_CMDS.each do |key|
      errors << "#{field}.#{key} is required when mode is touched-one-at-a-time" if matrix['mode'] == 'touched-one-at-a-time' && !present?(matrix[key])
      errors << "#{field}.#{key} must be a non-empty string" if matrix.key?(key) && !present?(matrix[key])
    end
    %w[flip_cmd revert_cmd].each do |key|
      errors << "#{field}.#{key} must contain {flag}" if present?(matrix[key]) && !matrix[key].include?('{flag}')
    end
    errors.concat(matrix_number_errors(matrix, field))
    errors.concat(matrix_env_errors(matrix, field))
    errors
  end

  def self.matrix_number_errors(matrix, field)
    errors = []
    errors << "#{field}.max_flags must be an integer from 1 to 50" if matrix.key?('max_flags') && !int_in?(matrix['max_flags'], 1..50)
    %w[settle_seconds revert_headroom_seconds].each do |key|
      errors << "#{field}.#{key} must be an integer from 0 to 3600" if matrix.key?(key) && !int_in?(matrix[key], 0..3600)
    end
    errors
  end

  def self.matrix_env_errors(matrix, field)
    errors = []
    if matrix.key?('forbid_envs')
      forbid = matrix['forbid_envs']
      if !forbid.is_a?(Array) || !forbid.all?(String)
        errors << "#{field}.forbid_envs must be a list of environment names"
      elsif (PROTECTED_ENVS - forbid.map(&:downcase)).any?
        errors << "#{field}.forbid_envs must keep #{PROTECTED_ENVS.join(', ')}"
      end
    end
    cred = matrix['ledger_credential_env']
    if matrix.key?('ledger_credential_env') && !(cred.is_a?(String) && cred.match?(ENV_NAME))
      errors << "#{field}.ledger_credential_env must be an environment variable name"
    end
    errors
  end

  def self.sinks_errors(sinks, field)
    return [ "#{field} must be a list" ] unless sinks.is_a?(Array)

    sinks.each_with_index.flat_map { |sink, index| sink_errors(sink, "#{field}[#{index}]") }
  end

  def self.sink_errors(sink, field)
    return [ "#{field} must be a mapping" ] unless sink.is_a?(Hash)

    errors = unknown_keys(sink, SINK_KEYS, field)
    errors << "#{field}.type must be one of #{SINK_TYPES.join(', ')}" unless SINK_TYPES.include?(sink['type'])
    errors << "#{field}.cmd is required for chat_dm" if sink['type'] == 'chat_dm' && !present?(sink['cmd'])
    if sink.key?('labels') && !(sink['labels'].is_a?(Array) && sink['labels'].all? { |label| present?(label) })
      errors << "#{field}.labels must be a list of non-empty strings"
    end
    %w[assignee_on_app_failure assignee_on_infra_failure].each do |key|
      errors << "#{field}.#{key} must be a non-empty string" if sink.key?(key) && !present?(sink[key])
    end
    errors
  end

  def self.unknown_keys(hash, allowed, field)
    unknown = hash.keys.map(&:to_s) - allowed
    unknown.empty? ? [] : [ "#{field} sets unknown key(s): #{unknown.join(', ')}" ]
  end

  def self.nullable_string?(value) = value.nil? || value.is_a?(String)
  def self.boolean?(value) = [ true, false ].include?(value)
  def self.int_in?(value, range) = value.is_a?(Integer) && range.cover?(value)
  def self.present?(value) = value.is_a?(String) && !value.strip.empty?
end
