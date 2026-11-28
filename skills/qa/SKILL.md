---
name: cf:qa
group: lanes
description: "Ad hoc QA pass. Scopes a target (a PR, a feature, a flow) and runs a short browser pass against it in an ephemeral browserless Chromium container, then reports what it found. A placeholder body until the exploratory engine replaces it. Invocable directly."
---

# CF QA

Ad hoc browser testing of a described target. Never auto-fires; invoke directly
with a PR (number, URL or description), a running app or URL, or a described
feature or flow. This body is a placeholder: the exploratory engine replaces it
later. The deterministic regression replay lives in `cf:testcases`
(`/cf:testcases --suite <suite-or-tag>`, `/cf:testcases --verify-fix <PR>
--grep <expr>`), and the release gate in `cf:change`.

Doctrine: `cf:docker` applies. The browser runs in one dedicated, ephemeral,
digest-pinned container per run (`docker run --rm ...`), never a host browser,
never a reused long-lived container.

## Sign-off

Acts by default: posts findings comments without asking. `--signoff` asks before
each. A literal `full auto` or `auto` as the first or last word of the args is
stripped before parsing, with a one-line note that full auto is
already the default. Under away mode `--signoff` is ignored and the run reports that it
assumed the default.

## Steps

1. Scope. Read the target: a PR's diff and description with `gh`, or the
   routes and components a feature names, or the URL. Write a short plan of
   the flows to try, each with the concrete assertion that settles it, and how
   to boot the app and know it is ready (a real health signal, never a fixed
   sleep). If something genuinely blocks the plan (which environment, which
   account, destructive versus read-only), ask once with `AskUserQuestion`,
   at most four questions in one call. Under away mode, take the inferred
   default and report the assumption.
2. Run. Write each flow as a flow file (`base_url` and declarative `steps`;
   verbs and selector syntax are in
   `skills/testcases/reference/suite-file-spec.md`) and run it with
   `ruby ~/.claude/cf/bin/change_flow_run.rb <flow.yml>`, which starts the
   ephemeral browserless container and tears it down even on failure. Never
   hand-write Playwright against a host browser. A value that is a secret comes
   from `env:`; never paste a credential into a flow file or a finding.
3. Report. Summarize in chat: one line per flow, pass or fail, with the
   failing step's label and error as evidence. When the target is a real pull
   request, also post the findings as at most 3 PR comments of at most 640
   characters each, findings only, through `gh`. `--signoff` asks first with
   `AskUserQuestion`.

A flow whose assertion could match more than one element is a plan gap: report
it as a finding rather than silently picking one. A figure that differs on the
first read is re-read once on a fresh visit before it is called a failure.

Nothing here is promoted to a suite, committed, or gated. The result never
records a gate and never blocks a pull request.

## Failure modes

- Docker unavailable, or the browserless image cannot be pulled: report it and
  stop. Do not fall back to an unmanaged host browser.
- The target cannot be determined as anything testable: ask, do not guess.
- The app under test never becomes ready: report the timeout as a finding,
  not a crash.
