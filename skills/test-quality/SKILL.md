---
name: cf:test-quality
group: rubrics
review: true
description: Test-quality rubric - a test earns its place by failing when the behavior breaks. Applied in the stage 2 review when test files change; also a cf:roast lens and invocable directly.
auto:
  min_level: strict
  paths:
    - "**/test/**"
    - "**/tests/**"
    - "**/spec/**"
    - "**/__tests__/**"
    - "**/e2e/**"
    - "**/*.{test,spec}.{js,jsx,mjs,cjs,ts,tsx,mts,cts}"
    - "**/*_test.rb"
    - "**/test_*.py"
    - "**/*Test.php"
lens:
  keywords: [test, tests, coverage, mock, flaky, assertion, mutation, regression]
---

# Test quality

A test earns its place by failing when the behavior breaks. Coverage and a green run prove neither.

- Name the break. Each test fails for one specific, plausible bug, and its name says which. If no realistic change to the code under test would turn it red, rewrite or delete it.
- Take expected values from the spec, the issue, or a hand-worked example, never from running the code and pasting what it returned. A pasted value makes a characterization test; label it as one.
- Assert on outcomes: returned values, stored state, calls made with their arguments. A status code alone, "does not throw", or a bare call count is not an outcome.
- Mock only boundaries you do not own or cannot run: network, clock, randomness, paid APIs. Never mock the module the test claims to cover. When a mock stands in for a side effect, verify the call and its arguments.
- A bug-fix test fails on the old code with an assertion failure, not an import or setup error, and passes on the fix.
- Do not delete or loosen an assertion, or change an expected value, to get green. If the requirement changed, cite it in the PR.
- Cover inputs that differ in kind: empty, boundary, invalid, and the error path, not three variants of the happy path.
- Integration tests use the real database and HTTP layer where the repo can run them, and read state back after a write.
- End-to-end tests assert what the user sees and what was stored, wait on conditions instead of sleeps, and hard-code no ids or timestamps.

Also flag focused or skipped tests left in, tests with no assertion, tautologies and weakened assertions. `test_signals.rb` reports these from the diff.
