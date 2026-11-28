# cf:testcases migrate

Converts a repo's YAML suites (`*.cf-testcases.yml`, deprecated) to Playwright
specs for `mode: playwright`, and proves the two runners agree before anything
is removed. The agent writes the specs; `scripts/change_testcases_migrate.rb`
does every deterministic step. Migration never deletes a YAML file: the human
removes it in the consumer PR.

Run it from the consumer repo on a migration branch. `<S>` is the script,
`ruby ~/.claude/cf/bin/change_testcases_migrate.rb`. Work in a scratch dir
`$W` outside the repo.

## 1. Manifest

```
<S> manifest --config CHANGE.md --out $W/manifest.json
```

One entry per case: `case_key` (`<suite>#<case-id>`), the suggested `title`
(the `acceptance` sentence, then each tag as an `@tag` token), `tags`,
`persona`, `readonly`, `quarantine` (with a ready annotation), `steps`,
`expects` (the count of `expect_*` steps), `selectors`, and the `spec_file`
(`e2e/cf/<suite>.spec.ts`). It lists every persona with its `storage_state`
path. Exit 1 means a suite failed to load: fix that first.

## 2. Write the specs

One spec file per suite at `e2e/cf/<suite>.spec.ts`, one `test` per case, from
the manifest and the case's steps:

- Import `test` and `expect` from the fixture override
  (`reference/playwright-mode.md`), so the browser is cf's pinned container.
- The test title is the manifest `title`: the acceptance sentence is the title
  (E3) and each tag is an `@tag` token in it (E5). A read-only case carries
  `@readonly` (E7).
- Every test carries `{ type: 'cf-case', description: '<suite>#<case-id>' }` in
  its `annotation` option. The manifest maps each case id to exactly one test.
- A case with `quarantine_until` gets the manifest's `quarantine.annotation`.
- Every `expect_*` step becomes at least one `expect(` call. A generated spec
  that asserts less than its case fails parity.
- Personas become `storageState` (E6): a setup project per persona logs in with
  the credential env names the lane config declares and saves the manifest's
  `storage_state` file; the persona's tests set `test.use({ storageState })`.
  `anonymous` uses an empty state. Keep `lanes.testcases.auth` as is.
- Add `e2e/cf/` to `trust_paths`, and `mode: playwright` with
  `playwright.config` once parity passes.

Then check the map and the assertion floor:

```
<S> check-specs --manifest $W/manifest.json --spec e2e/cf/a.spec.ts --spec e2e/cf/b.spec.ts --out $W/spec-check.json
```

Exit 1 lists every case with no test, with more than one, with an annotation
naming no case, or with fewer assertions than expect steps.

## 3. The parity harness

Both runners run against the same app revision, from the consumer's main.

1. Make two worktrees of the consumer repo: `base` (main) and `head` (the
   migration branch tip). Boot nothing by hand: `change_run.rb` boots the app.
2. Overlay the generated specs and support files into both without touching
   application code. It refuses to change any existing file that differs:

   ```
   <S> overlay --from <migration-checkout> --to <worktree> --path e2e/cf --path <support dir>
   ```

3. For each worktree, run the two runners, one at a time. Before each runner
   reset data with the repo's own seed or reset command from `change_config.boot`,
   so neither inherits the other's writes:

   ```
   ruby ~/.claude/cf/bin/change_run.rb testcases --out $W/<side>-yaml        # YAML mode config
   ruby ~/.claude/cf/bin/change_run.rb testcases --out $W/<side>-pw          # playwright mode config
   ```

   The YAML run needs the repo's own `mode: suite` config and the Playwright
   run a config copy with `mode: playwright` (pass it with `--config`).
4. Normalize each result set, recording the app revision and that data was reset:

   ```
   <S> yaml-results --jsonl <out>/testcases-*/case-results.jsonl --revision <sha> --reset --out $W/yaml-<side>.json
   <S> pw-results --report <out>/testcases-*/playwright.json --revision <sha> --reset --out $W/pw-<side>.json
   ```

   Never pass `--reset` unless the reset really ran.
5. Mutation spot-check, per case, on a scratch copy of both the YAML and the
   spec (never the app). `mutate` breaks the first selector the case uses:

   ```
   <S> mutate --kind yaml --file qa/a.cf-testcases.yml --case <id> --out $W/mut/a.cf-testcases.yml
   <S> mutate --kind spec --file e2e/cf/a.spec.ts --case 'a#<id>' --out $W/mut/a.spec.ts
   ```

   Run each runner on its scratch copy, normalize as above, then fold the case's
   result in: `<S> record-mutation --runner yaml|pw --results <file> --case 'a#<id>' --into $W/mutations.json`.
   Exit 1 from `mutate` means the case has no mutable selector: it stays
   unproven.
6. Compare:

   ```
   <S> parity --manifest $W/manifest.json --spec-check $W/spec-check.json \
     --yaml-base $W/yaml-base.json --yaml-head $W/yaml-head.json \
     --pw-base $W/pw-base.json --pw-head $W/pw-head.json \
     --mutations $W/mutations.json --out $W
   ```

## Parity rules

`migration-parity.md` is written to `--out`. A case is proven only when all of:

- it maps to exactly one spec test (a missing or extra mapping fails parity);
- the spec asserts at least as many times as the case has expect steps;
- all four runs (YAML and Playwright, base and head) gave a definitive pass or
  fail, with identical verdicts per revision. Skipped, fixme, incomplete and
  missing results are unproven, never passing;
- both runners failed the case on the selector mutation;
- both runners ran against the same revision per side, with data reset.

Exit 0 only when every case is proven. The repo is not migrated while any case
is unproven. Attach the table to the consumer PR, and record the PR and the
table in `config/testcases_migration.yml` in the cf repo
(`<S> manifest-check` is the gate that release N+1 deletion waits on).

## Verify a fix (`--verify-fix`)

See `SKILL.md`. It uses `change_run.rb testcases --grep`, which replaces the
config's `playwright.grep` for one run and is refused outside scope `testcases`.
