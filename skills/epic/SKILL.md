---
name: cf:epic
group: workflow
description: Defines, checks, and reports on a cross-repo epic, one epic.md pointing at cf:plan sets landed in several repos. define, check, and status read plan files and PR evidence; drift finds violations; replan proposes plan changes and applies them only on a human yes. Thin wrapper over the epic scripts.
---

# CF Epic

A thin front end for the epic scripts in `~/.claude/cf/bin/`. An epic is one
markdown file with YAML frontmatter that points at per-repo cf:plan sets that
already exist; it never copies their content. Every result below comes from a
script, never from a guess.

Trigger: `/cf:epic define <slug>`, `/cf:epic check <slug> [--order]`,
`/cf:epic status <slug> [--json]`, `/cf:epic drift <slug> [--json]`,
`/cf:epic replan <slug>`. The target is a slug, or a path to an
`epic.md`.

## define

1. Ask with `AskUserQuestion` for the goal, the success criteria (id, text,
   owning plan), the constraints, the repos (`owner/name`), the plans
   (id, repo, `dir` as `<area>/<slug>`), and the edges between phases
   (`P1#Phase 2` to `P2#Phase 1`). A plan that does not exist yet comes from
   `/cf:plan` first; record its returned dir.
2. Refuse when the epic already exists: `ruby -e 'require
   File.expand_path("~/.claude/cf/bin/epic_store"); path =
   EpicStore.path_for(ARGV[0]); abort "exists: #{path}" if File.exist?(path)'
   <slug>`.
3. Write it atomically through the store, the file text on stdin: `ruby -e
   'require File.expand_path("~/.claude/cf/bin/epic_store");
   EpicStore.write_atomic(EpicStore.path_for(ARGV[0]), $stdin.read)' <slug>`.
   Frontmatter keys: `goal`, `epic_rev: 1`, `repos`, `constraints`, `criteria`
   (`{id, text, owner: <area>/<slug>}`), `plans`, `edges` (`{from, to}`); the
   body is free prose. Leave `digests` out; step 4 records them.
4. Run check and fix every problem it names, then record the baseline plan
   digests with `ruby ~/.claude/cf/bin/epic_replan.rb baseline <slug>`, so
   drift and replan can tell when a plan moves. Only then report the epic as
   defined.

## check

`ruby ~/.claude/cf/bin/epic_check.rb [--order] [--plans-root DIR] <slug|path>`

Prints one `<kind>: <detail>` line per problem and `epic_check: clean`; exit
0 clean, 1 problems, 2 no such epic. With `--order` and a clean epic it prints
the dependency layers, nodes in one layer can land in parallel; with problems
it prints them instead. Report the output verbatim.

## status

`ruby ~/.claude/cf/bin/epic_status.rb [--json] [--plans-root DIR] <slug|path>`

Read-only. Prints each phase node under `done`, `blocked`, `in_progress`,
`next`, `pending`, or `unknown` with its PR, derived from cf:sweep stack
records, `Plan-Phase:` trailers, and real PR state. A node with more than one
linked PR reads `unknown`. Report the output verbatim; never set a state by
judgment.

## drift

`ruby ~/.claude/cf/bin/epic_drift.rb [--json] [--plans-root DIR] <slug|path>`

Read-only and deterministic. Prints one `<kind>: <detail>` line per finding
(out-of-scope repo, merged without PR, stale digest, orphan criterion, edge
violated, path overlap, missing work) and `unknown_evidence:` lines for
evidence it could not read; `epic_drift: clean` when there is nothing. Exit 0
clean, 1 findings or unknown evidence, 2 no such epic. Discovery covers only
PRs linked to a plan phase; the closing note says so. Report the output
verbatim; never dismiss a finding or fill in unknown evidence by judgment.

## replan

Two steps, and the second needs a human yes.

1. Propose. Author candidate files yourself (a candidate `epic.md` and/or
   candidate `plan.md` files; the script never invents content), then run
   `ruby ~/.claude/cf/bin/epic_replan.rb propose --reason TEXT [--changed REF]...
   [--candidate-epic FILE] [--candidate-plan ID=FILE]... [--plans-root DIR]
   <slug|path>`. A `REF` is a plan id or a `<plan_id>#Phase N` node; the
   affected set is those plus everything downstream. It writes
   `replan-<n>.md` and `replan-<n>.diff` beside the epic and changes nothing
   else. Show the human the proposal and the diff.
2. Ask with `AskUserQuestion` whether to apply proposal `<n>`. Only on an
   explicit yes, run `ruby ~/.claude/cf/bin/epic_replan.rb apply --approved
   [--plans-root DIR] <slug|path> <n>`. Never pass `--approved` on your own
   judgment, on a prior yes for a different proposal, or because the diff
   looks safe. On a no, stop and leave the proposal on disk.

`apply` rechecks every recorded hash, validates the staged result with
plan_check and epic_check, then swaps the files in, restoring the originals on
any failure. Exit 0 applied, 1 refused, 2 no such epic. Report the output
verbatim.

## Boundaries

- Writes the epic file on `define`, and the epic and plan files only through
  `replan apply` after a human yes. `check`, `status`, and `drift` only
  read, and `replan propose` writes only its own `replan-<n>` files.
- Run `check` before `status` or `drift`: a result over a broken epic is not
  evidence.

## Example

A synthetic epic lives at `test/fixtures/epic/clean/epic.md` in the cf
checkout; try `check --order --plans-root test/fixtures/epic/clean/plans`
against it.
