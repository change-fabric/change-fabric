# Skills

Each subdirectory is a Claude Code skill (`SKILL.md` with YAML frontmatter).
`install.rb` symlinks every one into `~/.claude/skills/`, so they are all
invocable directly (e.g. `/cf:refactoring`). Re-running it also prunes its own
stale links: a symlink into this repo's `skills/` with no matching source (a
renamed or deleted skill) is removed, while real dirs and links into other
repos are left alone.

Directory names stay plain and portable (no colons committed to git). The
`cf:` namespace lives only in each skill's frontmatter `name:`, which is what
`SkillRegistry` and Claude Code resolve by; `install.rb` names the symlink from
that single source. `cf` itself is the namespace root and stays unprefixed.

Skills fall into two kinds, by whether they carry an `auto:` block.

## Command skills (manually invoked)

A skill with no `auto:` block is a command: it runs only when you invoke it, and
the hooks never surface it. These are verbs the agent performs on demand.

| Skill | Does |
|---|---|
| `cf` | Manual two-question picker for both session axes: merge mode and away mode. Sets and enforces both. |
| `cf:local-only` | Direct command: sets merge mode to local only. No push, no PR. |
| `cf:merge-ready` | Direct command: sets merge mode to merge ready. Push branch, open PR, ensure CI green, stop before merging. |
| `cf:admin-bypass` | Direct command: sets merge mode to admin bypass. Push, open PR, then squash-merge via admin bypass once CI is green. |
| `cf:yolo` | Direct command: sets merge mode to yolo. Commit and push straight to the target branch, never `gh pr create`. |
| `cf:away` | Direct command: sets away mode on. Stops asking questions, takes the recommended or safe default, and reports what was assumed. |
| `cf:active` | Direct command: sets away mode off, so the agent asks normally again. |
| `cf:refactor` | Refactors a scope you name (PR, branch, repo, file, or glob), routing each file through the auto-firing skills that cover it. |
| `cf:code-review` | Reviews a scope you name (PR, branch, files, or a feature description), verifies each candidate finding in an isolated worktree, and posts only what survives. Posts by default (`--signoff` asks first); on a second round it posts one consolidated root-cause review instead of more inline comments. |
| `cf:secret-intake` | Stages a secret the user pastes into a short-lived upload page in their own AWS account; the bucket is deleted on every exit path and only status lines are printed. Pushes it to an env file, SSM, or the paid-key store. Agent reads of `.env` files are denied toolkit-wide. |
| `cf:enroll` | Enrolls the paid API keys installed skills need, one question per provider: the `cf_keys.rb` snippet in the user's own terminal (default), confirm-inherit of an ancestor key, the cf:secret-intake page (fallback), or a 1 or 7 day deferral. Paid skills load it on a missing or expired key. Never asks for a key in chat. |
| `cf:pulse` | Background acceleration and integrity review of a long run: a deterministic integrity check plus a budgeted, read-only reviewer pass over accel, integrity, stall and scope lenses. Findings need evidence and a verified `serves` quote; only a P0 integrity finding interrupts. Claude Code only; engages on its own once activated, `/cf:pulse off` opts out; a plan's `pulse-allow: <acts>` line lets it apply those reversible acts itself. |
| `cf:ctx` | Captures, recalls, and lists durable project context in the shim-owned .ctx store. |
| `cf:prune` | Post-merge cleanup: fast-forwards the trunk and prunes merged branches and worktrees, local and remote, asking before it discards unmerged work or deletes any remote branch. |
| `cf:compute` | Remote AWS compute under a hard monthly cap: requests a full-suite gate run of one commit on CodeBuild or EC2, waits for it, and verifies its signed verdict, refusing before any AWS write when the run could pass the cap. |
| `cf:resolve-threads` | Resolves every unresolved review thread on a PR, each evaluated in its own isolated worktree with the run's other threads and earlier fixes in view; fixes every instance of the bug class, dismisses, or defers to a human, then replies, resolves and pushes by default (`--signoff` asks first). Recurring feedback triggers a root-cause pass: a small cause is fixed in one commit, a large one starts cf:plan. |
| `cf:qa` | Exploratory QA from the engineer lens: free text becomes a charter you confirm, then an observe-act pass in an ephemeral browserless container scoped by the branch diff, triaged into bug, by-design, cant-reproduce or needs-info, with a handoff bundle and `summary.md`. Never a gate, never in CI. Deterministic replay is `cf:testcases`. |
| `cf:uat` | Exploratory UAT from the business lens: a story and its acceptance criteria (PR body, issue or free text) become a charter you confirm, then each criterion is walked as the real user persona in an ephemeral browserless container with one verdict per criterion (met, not-met, unclear) and evidence. Writes a bundle (`handoff.md`, `handoff.pdf`, screenshots, `session.webm`) with secrets redacted. Never a gate, never in CI. |
| `cf:screenshot` | Captures before/after screenshots of every configured route and viewport at two git refs, keeps only the pairs that pixel-differ, uploads them to GitHub, and splices them into the pull request body's Demo section. |
| `cf:change` | Runs the deterministic, config-driven release-gate sweep (six lanes: five dockerized audit lanes, k6 load, axe-core a11y, OWASP ZAP pentest, browserless responsive UX and committed test cases, plus a host-run command lane for the project's own checks) against a project's root `CHANGE.md` (its `change_config:` frontmatter), aggregates a CSV+Markdown report on the Desktop, and records a pass/fail gate for the head commit. |
| `cf:drive` | Drives a PR to an approved, green state end to end. `thorough` (default) interviews the owner, writes a review-and-QA planning set, and prints a handoff prompt for a fresh session. `quick` sweeps review threads, runs a relevance-gated local quality loop, predicts CI locally, then pushes, waits for real CI, and posts an approval; it runs straight through by default (`--signoff` adds checkpoints), and stops to start cf:plan when review feedback recurs. |
| `cf:k6` | Runs just the k6 load/burst lane of the change-fabric platform against a project's config. |
| `cf:a11y` | Runs just the axe-core accessibility lane of the change-fabric platform against a project's config. |
| `cf:zap` | Runs just the OWASP ZAP penetration-test lane of the change-fabric platform against a project's config. |
| `cf:testcases` | Runs just the deterministic regression lane of the change-fabric platform: runs the repo's Playwright suite (or the deprecated YAML suites) and grades each test. `migrate` converts YAML suites to Playwright specs with a parity proof; `--verify-fix` proves a fix spec fails on base and passes on head. On a failed grade it reports the override command instead of asking (`--signoff` asks). |
| `cf:color` | Direct command: audits a repo's token file against a minimal four-color palette doctrine and reports the palette, token errors, and light/dark contrast. Opt-in, for when you are driving a color outcome. |
| `cf:design` | Adversarial, opinionated design-system command: drafts a DESIGN.md and companion tokens.css from a PRD, SOW, brief, or an existing app, sends four background critic agents (usability via cf:usability, accessibility, brand, simplicity) at the existing system and the draft, grills the user on contested calls for up to 3 rounds, then rewrites DESIGN.md wholesale. Lint via `design_tokens.rb`. |
| `cf:usability` | Nielsen's ten usability heuristics (1994) as an inspection rubric with own-words observable checks. Auto-fires on UI edits (markup, styles, components, templates, DESIGN.md, walkthrough storyboards) and is invocable directly; cf:prototyping, cf:design, cf:prototype, and cf:walkthrough load it by name instead of carrying their own list. |
| `cf:prototyping` | Reference skill loaded by name by cf:design, cf:prototype, and cf:walkthrough: frames each mock around its design question (Houde and Hill), picks the lowest fidelity that answers it, writes testable hypotheses, and supplies a design-time WCAG 2.2 subset (AA required, AAA advisory). Heuristics come from cf:usability. |
| `cf:fractal` | Reference skill loaded by name by cf:design, cf:prototype, cf:walkthrough, and cf:roast: self-similarity as an observable rubric (one module set, grid unit, and scale ratio repeated at every level; structure that survives phone to desktop; consistent nesting and rhythm). Never overrides cf:usability or WCAG. |
| `cf:prototype` | Static HTML/CSS mock screens from DESIGN.md tokens, with realistic client-side state via a shared vanilla JS mock store seeded from `data/seed.json`. Phosphor UI icons and Simple Icons logos from integrity-pinned tarballs, gpt-image-2.6-sunburst imagery cached by hash; renders stills, then records scripted motion as PNG frames under a controlled clock in the pinned browserless container. |
| `cf:diagram` | Hand-placed standalone SVG diagrams (architecture, flow, sequence, state, ER, timeline, swimlane, layers) from a skill-owned grammar, theme-aware and accessible, using project tokens when present. Gated on a Ruby linter (`scripts/diagram_lint.rb`) that measures text in the pinned browserless container, for up to three fix rounds. Invoked by name only. |
| `cf:explain` | Short visual decks from a cf:plan directory, a PR or a commit range: a self-contained HTML deck plus a 16:9 PDF, every claim traced to a plan line or a code line, facts separated from assumptions, gated by a deterministic check (`scripts/explainer_check.rb`) before render. Technical and stakeholder audiences. Invoked by name. |
| `cf:chart` | Standalone SVG data charts (bar, stacked-bar, line, schedule, table, scatter, heatmap) rendered deterministically from a chart.json spec on cf:diagram's skin and palette. Gated on a Ruby linter (`scripts/chart_lint.rb`) that runs the shared SVG checks plus chart checks, including mark geometry against the spec. Invoked by name, or loaded by cf:plan and cf:drive thorough. |
| `cf:walkthrough` | Flagship: turns a PRD, SOW, brief, or existing app into a narrated MP4 walkthrough without building the app. Composes cf:design and cf:prototype, writes storyboard.json with present-tense shipped-product narration and an ASSUMPTIONS.md sidecar, generates ElevenLabs narration and music, and composes with FFmpeg in pinned containers. Draft then final; single scenes regenerate from cached keys. |
| `cf:narrate` | Narration from text, a script file, or a storyboard.json (all scenes or `--scene <id>`): ElevenLabs audio, alignment JSON, and SRT cached by `audio_key`, with a cost estimate before any paid call. Voice, model, and format overridable. Paid, user-invoked only (never auto-applied); loaded by cf:walkthrough. Backed by `scripts/elevenlabs.rb`. |
| `cf:image` | Still images from a prompt or prompt file with the OpenAI Images API (`gpt-image-2.6-sunburst`): optional `--ref` images for consistency across shots and `--edit` with `--mask`, cached by content key, with a cost estimate and a `--max-usd` ceiling before any paid call. Never for UI screenshots (screens are HTML/CSS in cf:prototype). Paid, user-invoked only (never auto-applied); loaded by cf:prototype and cf:walkthrough. Backed by `scripts/image.rb`. |
| `cf:roast` | Multi-round UX roast, a sub-skill of cf:design: an OpenAI vision critic returns a scored, prioritized JSON roast of screenshots, Claude accepts or rebuts and applies fixes, and the loop stops when no P0 or P1 is open, at a no-progress stop, or at a round cap (the score is advisory). Rounds logged to `roast/`, cached by content key, with a cost estimate and `--max-usd` ceiling. Paid, user-invoked only (never auto-applied). |
| `cf:b-roll` | B-roll from one local still: animates it into a short silent clip with the Gemini Interactions API (`gemini-omni-1.1-flash`, image to video only, never UI), cached by content key, with a cost estimate and explicit ceiling before any paid call and a Ken Burns or static fallback so a failed generation never blocks a render. Usable alone; loaded by cf:walkthrough. Backed by `scripts/b_roll.rb`. |
| `cf:music` | Music from a prompt plus duration, a composition plan, or a storyboard.json sized to its timeline: an ElevenLabs track cached by `music_key`, with a cost estimate before any paid call. Paid, user-invoked only (never auto-applied); loaded by cf:walkthrough. Backed by `scripts/elevenlabs.rb`. |
| `cf:sweep` | Sweeps a repo's open feature PRs and plans how to land them as a group, covering merge order, conflict mitigations, migration sequencing, and a per-contributor trust policy persisted across runs. Runs in `auto` mode by default; merge mode still gates every merge. |
| `cf:brainstorm` | Divergent step before cf:plan: frames the problem, generates options in parallel from three fixed lenses plus one topic lens, clusters them into named concepts, culls a shortlist with one capped cf:roast doc round, lets the user pick, lands brainstorm.md in the plan dir, then chains into cf:plan in the same session with `--seed`. `--no-plan` prints the `/cf:plan ... --seed` line instead. Never writes the plan itself. |
| `cf:imagine` | Imagines 3 to 5 divergent creative directions for any it, merges picks, converges over critic rounds into a docs/creative record. Free by default; `--images` and `--roast` are paid opt-ins. |
| `cf:plan` | Researches a goal with background worker-role agents, grills the user with AskUserQuestion until the judgment calls are settled, then lands a plan.md, a 4000-character-capped goal.md, and a runnable workflow.js under `$CF_PLANS_ROOT` (default `~/.claude/cf/plans`), plus a handoff prompt for a separate session to execute. |
| `cf:overnight` | Unattended overnight build, ship and validate cycle ending in numbered cf:walkthrough drafts: reads the repo's rules into a typed capability manifest with sources and denials, asks four decisions once, then ships one unit at a time under every existing gate. Execution is disabled in this release; only `--dry-run` runs. Backed by `scripts/overnight_plan.rb` and `scripts/overnight_store.rb`. |
| `cf:status` | Arms a recurring self-status ping on a real cron loop (`/cf:status [<minutes>]`) and prints a red/yellow/green progress line per active work item on each `/cf:status tick`, only when something changed, stopping itself once every item is green. |
| `cf:epic` | Defines, checks, and reports on a cross-repo epic: one `epic.md` pointing at per-repo cf:plan sets. `define` writes the file, `check [--order]` validates it and prints the dependency layers, `status` shows done, blocked, in progress, and next per phase from evidence, `drift` finds plans that moved, and `replan` applies a human-approved diff only. Backed by the `scripts/epic_*.rb` scripts. |
| `cf:incident` | Runs a production incident cycle kept outside git: opens a record under `~/.claude/cf/incidents/`, drafts a rollback script from the repo's own runbook for the human to run, scopes a hotfix through cf:drive quick and cf:change, verifies production read-only, and writes an RCA with tracked follow-ups. Never runs a prod command or pushes a tag. Backed by `scripts/incident_store.rb`. |

`cf:refactor` reuses the routing below by shelling out to `skill_route.rb`
(`scripts/skill_route.rb`, copied to the shim bin but not wired as a hook): it
maps a changeset's files to the skills that match, so a one-shot refactor
applies the same rubrics the per-edit hooks would.

`scripts/thread_history.rb` reads a PR's review history from
GitHub (rounds per reviewer, earlier fixes, a prior cf:code-review round)
for cf:resolve-threads and cf:code-review.

## Auto-firing skills

A skill becomes **auto-firing** by adding an `auto:` block to its frontmatter.
The cf shim then surfaces it without anyone invoking it:

- **Per-edit routing** (`skill_inject.rb`, PostToolUse) is deterministic
  file-type matching. On every edit whose path matches, the skill's body is
  injected once per session. This is "runs on every Ruby change, no matter
  what" - it does not depend on project detection.
- **Project fingerprint** (`skill_detect.rb`, SessionStart) is a deterministic
  marker-file scan that announces which skills apply, once per session. Project
  type is a file-presence question (`Gemfile`, `*.gemspec`), so it needs no LLM.
- **Review** runs a model against the changed files. Every matching skill is
  reviewed; the scope only frames what counts as in-bounds. `all_code` and
  `extensions` skills review code (the prompt tells the reviewer to skip files
  that merely look like code), while `all_files` skills (`cf:ai-slop`) review
  every changed file, prose and documentation included. As you edit,
  `skill_inject.rb` queues every changed file each matching skill covers, except
  files in a detached-HEAD linked worktree, the disposable kind cf:resolve-threads
  and cf:code-review create per finding, which are never published. A linked
  worktree on a branch is publishable and stays reviewed. `skill_review.rb` (Stop)
  and `review_gate.rb` (PreToolUse on push or PR create) both read the queue
  without draining it and block or deny while it is non-empty and not capped for
  the current batch fingerprint, handing the agent a fixed prompt - the skill's
  principles plus the changed file list - to run a classifier-role background-agent review.
  Only `review_ack.rb` drains the queue. `stop_hook_active` still bounds
  intra-turn looping, and the per-file content hash still makes the
  review -> fix -> re-edit loop converge. The hook writes the prompt; the agent
  runs the review.
- **Authoring reminders** (`slop_remind.rb`, PreToolUse) surface `cf:ai-slop` when a
  Bash command is about to write a commit message, branch name, or PR title/body,
  so the rubric applies to authored text, not just file contents.

### `auto:` keys

| Key | Meaning |
|---|---|
| `extensions` | File extensions (no dot) that trigger per-edit surfacing |
| `paths` | Globs matched against the path or any path suffix (e.g. `**/DESIGN.md`; used by `cf:usability`) |
| `basenames` | Exact filenames that trigger surfacing (e.g. `Rakefile`) |
| `detect` | Glob markers, relative to project root, that mark the skill active at SessionStart |
| `all_code` | `true` = matches every code file via the central extension list (used by `cf:refactoring`) |
| `all_files` | `true` = matches every edited file, code or prose (used by `cf:ai-slop`) |
| `require` | Gate: globs or `{dep: [names]}` the project must satisfy (used by `cf:nextjs`, `cf:railway`) |
| `min_level` | Least strict doctrine level (`lean`, `standard`, `strict`) at which the rubric is surfaced while authoring. Unset: `lean` for most rubrics, `strict` for a `review: true` rubric, which is otherwise review-time only |

## CI diff-grep checks

Most skills' "CI enforcement" section ships a one-line idiom a downstream repo
pastes into its own CI: diff the PR's changed files down to a pathspec, then
grep the result for a forbidden pattern. The old form piped `git diff` into
`xargs -I{} git grep`, which is fail-open: `xargs` runs zero times on an empty
input, so the check exits 0 (pass) instead of reporting that it never grepped
anything, and a bare `git grep` with no file arguments silently scans the
whole repository rather than the diff. The canonical form below is fail-closed
instead: every step that cannot produce a trustworthy answer fails the check
rather than passing it.

<!-- CI-DIFF-GREP-IDIOM-START -->
```bash
# CI diff-grep idiom: fails closed. One copy here; each skill's one-liner is
# this same shape, inlined and specialized with its own pathspecs and pattern.
#
# Resolve the base ref explicitly and fail if it cannot be resolved (an
# absent origin/HEAD, a missing BASE_REF override, or a shallow clone without
# the commit) instead of letting an unresolved ref silently diff against
# nothing.
base=$(git rev-parse --verify --quiet "${BASE_REF:-origin/HEAD}^{commit}") &&
# Collect the changed-file list into a temp file so git diff's own exit
# status survives (a process substitution would need bash 4.4's `wait -n`,
# and macOS still ships bash 3.2).
l=$(mktemp) &&
trap 'rm -f "$l"' EXIT &&
# -z plus a NUL-delimited read handles any filename, including ones with
# spaces or newlines, on bash 3.2. --no-renames keeps a rename-plus-edit from
# hiding a changed line under its old name. --diff-filter=AM scopes to
# added/modified files. --merge-base scopes the diff to the PR's actual
# changes (not everything that happened on the base branch since) and errors
# on a shallow clone instead of silently under- or over-matching, so CI needs
# actions/checkout with fetch-depth: 0.
git diff -z --name-only --no-renames --diff-filter=AM --merge-base "$base" -- __PATHSPECS__ >"$l" &&
# Read the NUL-delimited list into an array (requires bash, not POSIX sh).
f=() && while IFS= read -r -d "" p; do f+=("$p"); done <"$l" &&
# An empty file list is a pass (nothing in scope to flag), but git grep with
# no path arguments scans the whole repo, so the empty case must be handled
# explicitly rather than falling through to a bare git grep.
{ [ ${#f[@]} -eq 0 ] || {
    # GIT_LITERAL_PATHSPECS=1 makes every array entry a literal filename, not
    # a pathspec pattern, so a filename that happens to look like a glob
    # cannot change what gets grepped.
    # git grep's exit status: 0 = match found, 1 = no match, 2+ = error (bad
    # pattern, I/O failure). Only 1 is a pass; 0 and 2+ both fail the check.
    # The status is captured through `|| s=$?` so a clean grep's exit 1 does
    # not abort a runner that enables errexit (GitHub Actions runs bash -e).
    s=0
    GIT_LITERAL_PATHSPECS=1 git grep -nP "__PAT__" -- "${f[@]}" || s=$?
    [ $s -eq 1 ]
  };
}
```
<!-- CI-DIFF-GREP-IDIOM-END -->

`BASE_REF` overrides the default `origin/HEAD` (set it, or run
`git remote set-head origin -a`, when CI has no symbolic HEAD for origin).

Site 7 (`skills/pdf-rendering/SKILL.md`) chains two `git grep` passes over the
same file list instead of one: stage one narrows to files matching one
pattern (`-l`, exit 0 or 1 both acceptable, 2+ fails), stage two re-greps only
that narrowed list for a second pattern (`-L`, lists files *lacking* a match,
which exits 0 whenever it lists anything, so the check judges the list's
emptiness, not just the exit status).
