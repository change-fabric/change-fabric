# Advisory mutation lane

Mutation testing on the files a change touches, run as one cf:change command
entry. It is advisory: nothing here gates a push or a merge. The pilot decides
later, from the experiment, whether any score earns a threshold.

Facts below were read from the Stryker packages at `@stryker-mutator/core`
10.1.1 (Apache-2.0), whose JSON report follows `mutation-testing-report-schema`
3.8.4, and from the Stryker configuration docs. The lane has not been run end to
end against a real repo yet; the pilot run does that.

## TypeScript setup (Stryker)

- Runner: `@stryker-mutator/vitest-runner` (options `vitest.configFile`,
  `vitest.dir`, `vitest.related`) or `@stryker-mutator/jest-runner` (option
  `jest.configFile`).
- Changed files only. Stryker has no `--since` flag. Pass the changed source
  files to `--mutate` (a comma separated list), taken from
  `git diff --name-only --diff-filter=AM <base>...HEAD`. `--incremental` with
  its stored file also works for a single run, but never use it for the paired
  run below: reused results would hide the difference between the two runs.
- `thresholds.break` stays `null` (its default), so Stryker never exits 1 on a
  score. The JSON reporter writes `reports/mutation/mutation.json`; its file name
  is a config-file option only, so the wrapper copies each report after a run.
- Do not mutate test files, and exclude generated code with `!` patterns in
  `--mutate`.

## The CHANGE.md entry

The profile must be defined under `change_config.profiles` and the entry must
carry `profiles: [mutation]`. An entry without `profiles` runs on every push in
stage 1; an entry with `profiles` is skipped on an unprofiled run and under any
other profile, and a skip is a passing finding.

```yaml
change_config:
  default_profile: local
  profiles:
    local: {}
    mutation: { lanes: { command: { enabled: true } } }
  lanes:
    command:
      enabled: true
      commands:
        - name: mutation-changed
          run: "scripts/mutation-changed.sh"
          timeout_seconds: 3600
          artifacts: ["reports/mutation/**"]
          profiles: [mutation]
```

A profile may set only `profiles.<profile>.lanes.command.enabled`, so the
`mutation` shape above is the whole of it. A non-empty `profiles` block makes a
bare `change_run.rb all` (the merge gate's own run) raise unless a default
profile resolves, so a repo with no profiles yet adds the empty `local` profile
and `default_profile: local` along with `mutation`; a repo that already has
profiles adds only `mutation`. Run only this entry with
`ruby ~/.claude/cf/bin/change_run.rb all --profile mutation`. A `run` that is a
script file is covered by the entry's trust digest; add `trust_paths` for any
file the script sources.

## The paired run

A killing test's error class does not show that a mutant dies without an
assertion: a mutant can throw inside code that only an assertion argument
reaches, and an assertion can fail with a non-assertion error. The only direct
evidence is a second run of the same mutants against the same tests with the
assertions removed. A mutant killed there dies by crash alone.
`scripts/mutation_report.rb` never classifies a kill from a failure message.

1. Full run: the mutation tool on the changed files with the real tests. Keep
   the JSON report, the tool version, the config, the commit and the `--mutate`
   list.
2. Strip: write a copy of each covering test file with every assertion call
   replaced by an expression that still evaluates its arguments and asserts
   nothing. Setup, teardown, mocks and the calls under test stay. A test file
   containing a test whose assertion state is unknown cannot be stripped
   reliably, so it is left out and listed as excluded.
3. Baselines: on unmutated code the real suite passes and the stripped suite
   passes. If either fails, classification is unavailable.
4. Stripped run: the same tool, version, config and `--mutate` list, at the same
   commit. Stryker copies the working directory into its sandbox and has no
   option for a separate test directory, so run it from a second checkout of
   the same commit with the stripped files copied over the real ones (same
   relative paths, so mutant locations match).
5. Repeat: execute each of the two runs twice. A mutant whose status differs
   between the two executions of one run is flaky.
6. Match mutants across runs by a key built from the report, never by the
   tool's id: file path, start line and column, end line and column, mutator
   name, replacement text. A mutant missing from either run, or present twice in
   one run, is unmatched.
7. Exclude and count by reason: unmatched; flaky; a Timeout, CompileError or
   RuntimeError status in either run; Ignored or Pending; mutants in files left
   out at step 2 or 3.
8. Classify the included mutants (stable Killed or Survived in both runs;
   NoCoverage counts as survived). Crash kill: killed in both runs. Assertion
   kill: killed in the full run, survived in the stripped run. Survivor:
   survived in the full run.
9. Score. Raw score is killed in the full run over included. Adjusted score is
   assertion kills over included minus crash kills: what the assertions catch
   among the mutants only an assertion could catch.

The report prints `crash classification: unavailable (<reason>)` and
`adjusted score: unavailable`, with the raw score still shown, when: no stripped
report was given; a baseline failed or was not reported; the report lacks the
location, mutator name or replacement the key needs; more than 2 percent of
mutants are unmatched or flaky (the key sets differ); or the adjusted
denominator is zero. The 2 percent limit is a plan choice, not a finding.

### What the Stryker report carries

Each mutant has `id`, `mutatorName`, `location` (start and end, line and column
from one), `status`, and optional `replacement`, `statusReason`, `killedBy`,
`coveredBy`. `replacement` is optional in the schema, so a report that omits it
cannot be matched and the adjusted score is unavailable. Statuses are `Killed`,
`Survived`, `NoCoverage`, `CompileError`, `RuntimeError`, `Timeout`, `Ignored`
and `Pending`. Stryker's own score counts a Timeout as detected; this lane
excludes it instead, because a hung mutant says nothing about an assertion.

## Wrapper template

Save as `scripts/mutation-changed.sh` in the consumer repo. It always exits 0.
The `strip` command it calls belongs to `test_signals.rb` and may not be
installed yet; the template then skips the stripped run and the report prints
the adjusted score as unavailable.

```sh
#!/bin/sh
# Advisory mutation run on the files changed since BASE. Exits 0 always.
BASE="${MUTATION_BASE:-origin/main}"
TEST_CMD="${MUTATION_TEST_CMD:-npm test}"
CF_BIN="${CF_BIN:-$HOME/.claude/cf/bin}"
OUT=reports/mutation
WORK="$(mktemp -d)"
TREE="$WORK/stripped-tree"
cleanup() { rm -rf "$TREE"; git worktree prune; rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$OUT"

MUTATE="$(git diff --name-only --diff-filter=AM "$BASE"...HEAD | grep -E '\.(ts|tsx)$' | grep -vE '\.(test|spec)\.' | paste -sd, -)"
[ -n "$MUTATE" ] || { echo "no changed source files to mutate"; exit 0; }
TESTS="$(git ls-files | grep -E '\.(test|spec)\.(ts|tsx|js|jsx)$' | paste -sd, -)"

stryker_run() { # dir, label
  (cd "$1" && npx stryker run --mutate "$MUTATE" --reporters json) >"$OUT/$2.log" 2>&1
  cp "$1/reports/mutation/mutation.json" "$OUT/$2.json" 2>/dev/null
}

RB=fail; sh -c "$TEST_CMD" >"$OUT/real-baseline.log" 2>&1 && RB=pass
stryker_run . full1; stryker_run . full2
FULL="$OUT/full1.json,$OUT/full2.json"

SB=unreported; STRIPPED=""
if ruby "$CF_BIN/test_signals.rb" strip --repo . --files "$TESTS" --out "$WORK/stripped" >"$OUT/strip.log" 2>&1 \
   && git worktree add --detach "$TREE" HEAD >/dev/null 2>&1; then
  ln -s "$PWD/node_modules" "$TREE/node_modules"
  cp -R "$WORK/stripped/." "$TREE/"
  SB=fail; (cd "$TREE" && sh -c "$TEST_CMD") >"$OUT/stripped-baseline.log" 2>&1 && SB=pass
  stryker_run "$TREE" stripped1; stryker_run "$TREE" stripped2
  STRIPPED="$OUT/stripped1.json,$OUT/stripped2.json"
else
  echo "stripped run skipped: test_signals.rb strip is unavailable" | tee -a "$OUT/strip.log"
fi

set -- --full "$FULL" --real-baseline "$RB" --stripped-baseline "$SB"
[ -n "$STRIPPED" ] && set -- "$@" --stripped "$STRIPPED"
ruby "$CF_BIN/mutation_report.rb" report "$@" --json >"$OUT/report.json"
ruby "$CF_BIN/mutation_report.rb" report "$@" | tee "$OUT/report.txt"
exit 0
```

The template assumes `strip` writes each stripped file at its repo-relative
path under `--out`. Check that against the installed `test_signals.rb` before
relying on the stripped numbers.

## Other languages (documented patterns, not set up)

- Python: mutmut (BSD-3-Clause). Run it on the changed modules, export its
  results, and map each mutant to the same key fields before pairing.
- PHP: infection (BSD-3-Clause), with `--git-diff-filter=AM` and
  `--git-diff-base` for changed files, and its JSON log for the report.
- Ruby is left out: mutant's `LICENSE` is a proprietary EULA and the license
  decision is pending.
