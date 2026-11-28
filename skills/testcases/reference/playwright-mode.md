# Playwright mode for the testcases lane

`lanes.testcases.mode: playwright` runs the project's own Playwright suite as
the deterministic regression check. It is the same `testcases` lane, so
`require_testcases`, the gate store, scheduled lanes, the artifact bundle, the
history ledger and flake triage all keep working. YAML suite mode stays the
default and is untouched.

The runner is host Node: the project's own `npx playwright test`, with the
project's own installed `@playwright/test`. The browser is cf's pinned
browserless container, reached over the Chrome DevTools Protocol. cf adds the
pinned browser, the trust rule, one lane verdict and the history; it does not
add a Playwright of its own, and it never downloads one.

## Config

```yaml
change_config:
  lanes:
    testcases:
      mode: playwright
      playwright:
        config: playwright.config.ts   # default
        grep: "@gate"                  # optional, tags only
      trust_paths: [ "e2e/", "playwright.config.ts", "support/" ]
```

- `playwright.config` is a repo-relative path to the Playwright config.
- `playwright.grep` is passed to `--grep`. Select by tag: put `@gate` in a test
  title or in its `tag` option and name it here.
- `trust_paths` is required. The lane refuses to run, before any Node starts,
  when it does not cover the config file or when it covers only the config.
  After the list pass it also refuses when any selected spec file is outside it.
  The reason is plain: `npx playwright test` runs project code on the host, so
  the files that code comes from must be named as trusted.
- `auth:` and `personas:` are not used by this mode. Use Playwright's own
  `storageState` (below).

## How a run goes

1. Static checks, no Node: the config exists, it is inside the repo, it is
   covered by `trust_paths`, and `node_modules/@playwright/test` is installed.
   The installed version is the one used; doctor prints it.
2. The list pass: `npx --no-install playwright test --list` with a small
   reporter owned by cf (`scripts/playwright_probe_reporter.cjs`). It reports
   each project's browser and every selected test's file. No browser exists
   yet. A Firefox or WebKit project in the selection, a spec outside
   `trust_paths`, or zero selected tests ends the run here.
3. The browser: one pinned browserless container (the run's own when
   `change_run` already started one). cf exports `CF_BROWSER_WS`, a CDP
   endpoint, and `CF_BASE_URL`, the app as the container reaches it.
4. The real run: `npx --no-install playwright test --config <cfg>
   --reporter=json [--grep <tag>]` from the repo root. The JSON report is written
   to `playwright.json` in the run's artifact dir and normalized into the
   verdict below.

## The fixture override

Playwright's own `connect` route does not work against browserless. Connect over
CDP instead, with a worker-scoped `browser` fixture. This is the whole change:

```ts
// support/test.ts
import { test as base, chromium } from '@playwright/test'
export const test = base.extend({
  browser: [async ({}, use) => {
    const ws = process.env.CF_BROWSER_WS
    const browser = ws ? await chromium.connectOverCDP(ws) : await chromium.launch()
    await use(browser)
    await browser.close()
  }, { scope: 'worker' }],
})
export { expect } from '@playwright/test'
```

Outside cf (`CF_BROWSER_WS` unset) the same fixture launches a local Chromium,
so a developer runs the suite the way they always did.

### Migrating specs to the fixture

Specs change one import:

```ts
// before
import { test, expect } from '@playwright/test'
// after
import { test, expect } from './support/test'
```

A one-liner for a flat `e2e/` dir (adjust the relative path for nested dirs):

```sh
grep -rl "from '@playwright/test'" e2e | xargs sed -i '' "s#from '@playwright/test'#from '../support/test'#"
```

A project that already extends `test` composes the override into its own
`base.extend({ ... })` instead: copy the `browser:` entry next to its other
fixtures.

### Base URL and networking

Read the base URL from the environment in the Playwright config:

```ts
use: { baseURL: process.env.CF_BASE_URL },
```

The browser runs in a container, so `CF_BASE_URL` is the address as the
container sees it. The container reaches the host app through the same
`host.docker.internal` route the browserless lane uses. Do not hard-code
`localhost` in a spec: inside the container that is the container.

## Chromium only

v1 drives Chromium over CDP. After the list pass, any selected project whose
browser is `firefox` or `webkit` (by `browserName` or by a `devices` preset such
as `Desktop Safari`) fails the lane with a finding that names the project. cf
never swaps the browser silently. Remove the project from the selection with
`playwright.grep` or by splitting the config, or run it outside cf. A
non-Chromium project that has no selected test does not trip this.

## The verdict

One lane status is computed from the process and the reporter, independent of
the per-test findings, so an infrastructure failure fails the lane even when no
test failed.

| Input | Lane result |
|---|---|
| Exit 0 and no unexpected result | pass, subject to the rows below |
| Exit non-zero with no failing test in the report | fail: runner error (global setup, config, web server) |
| Reporter `errors[]` non-empty | fail: one finding per error |
| JSON missing, empty or unparseable | fail: unparseable reporter output |
| Interrupted run, the lane deadline, or a test `interrupted` or `timedOut` | fail: incomplete run |
| Zero tests selected | fail: empty selection |
| `test.fail()` that failed | pass |
| `test.fail()` that passed | fail |
| Skipped (`test.skip`, `fixme`) | not counted; listed in the report |
| Every selected test skipped | fail: nothing executed |
| No executed test passed | fail: no passing test |
| Failed, then passed on retry | pass, recorded as flaky, routed to flake triage |
| Quarantined, `until` in the future, failed | pass with a quarantined note |
| Quarantined, `until` today or past, or unparseable | no quarantine; the real result counts, plus a warning |

Test identity is project name, spec file path and title path (describe titles
and the test title, joined with `>`). Retries aggregate into one result per
identity. Parameterized tests are distinct by title. The same title twice in one
file and project is two tests, the second suffixed `(#2)`.

## Quarantine

A known-flaky test is shielded for a bounded time with an annotation:

```ts
test('uploads an avatar', {
  annotation: { type: 'quarantine', description: 'avatar CDN flaky; until=2026-12-15' },
}, async ({ page }) => { /* ... */ })
```

The lane reads it from the JSON report. Until the date, a failure of that test
passes the lane with a note that names the reason and the date. The test still
runs and still reports. On the date itself, after it, or when the date cannot
be read as `YYYY-MM-DD`, the shield is gone: the real result counts and the
lane adds a warning saying so. Flake triage proposes this annotation for a test
that flips between pass and fail; it never edits a spec.

## Tags

- `@gate`: name it in `playwright.grep` to gate on a subset while a suite is
  adopted in stages.
- `@readonly`: marks tests that never change app state. Incident and overnight
  tooling select it for runs against a live system.

## Personas with storageState

Log in once in a Playwright setup project, save the session with
`storageState`, and give each persona's project `use: { storageState: ... }`.
This replaces YAML personas; it is the standard Playwright pattern and cf does
not wrap it.

## Versions

The runner version is the project's. Doctor prints the installed version and
warns when `mode: playwright` is set and `@playwright/test` is missing. The
lane always runs `npx --no-install`, so a missing install fails loudly instead
of downloading something. Keep Playwright current enough for your Node: an old
Playwright can hang loading an ESM config on a new Node, and the list pass has
a deadline so a hang fails the lane rather than stalling it.

## History

Each test becomes one record in the run's `case-results.jsonl`, keyed
`playwright/<project> :: <file> :: <title path>`, and the existing report path
appends it to the project's history ledger and runs flake triage over it. The
case hash is the spec file's content, so editing a spec starts a fresh history
for its tests.
