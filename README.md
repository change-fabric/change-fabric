# change-fabric

The canonical source for the `cf` toolkit: the system-wide Claude Code skills
and hooks that enforce a house design rubric, gate pushes and merges on a
completed review, and run the dockerized `cf:change` audit lanes. What is
installed on a machine is what is in this repo; `install.rb` makes the live
install match the tree.

The repo also holds the `CHANGE.md` spec that `cf:change` reads, and the site
that publishes it at [changefabric.org](https://changefabric.org).

## What is in here

Everything is a Claude Code skill under the `cf:` namespace, plus the hooks that
surface them. Skills come in two kinds.

**Commands you invoke.** `cf` sets the session's merge mode. `cf:change` runs
the release-gate sweep, six lanes: five dockerized audit lanes (k6 load,
axe-core accessibility, OWASP ZAP pentest, browserless responsive UX,
committed test cases) plus a host-run command lane for the project's own
checks, against a repo's
root `CHANGE.md`, and records a pass or fail for the head commit. `cf:drive`
takes a PR to approved and green. `cf:code-review`, `cf:qa`,
`cf:resolve-threads`, `cf:refactor`, `cf:prune` and `cf:ctx` cover the rest of
the PR lifecycle.

**The flagship: `cf:walkthrough`.** It turns a PRD, SOW, brief, or an existing
app into a narrated MP4 walkthrough without building the app. It composes
`cf:design` (an opinionated DESIGN.md), `cf:prototype` (static HTML/CSS mock
screens with realistic client-side state, recorded in the pinned browserless
container), and `cf:prototyping`, `cf:usability`, and `cf:fractal` for method and rubric,
then adds ElevenLabs narration and music and composes deterministically with
FFmpeg. Single scenes regenerate from cached content keys.

**Rubrics that fire on their own.** Most skills carry an `auto:` block and
surface without being asked: on an edit to a matching file, on a project
fingerprint at session start, or as a review when a turn ends. `cf:refactoring` on
code and `cf:ai-slop` on every file you author load automatically; `cf:nextjs`,
`cf:docker`, and `cf:turbo-workspaces` load when detected. The rest are review-time rubrics.

The hooks are the enforcement half. They ask for a merge mode at session start,
deny host-daemon commands before the tool call runs, and gate
a push or a protected-branch merge on a completed review.

[`skills/README.md`](skills/README.md) is the full inventory and explains the
two kinds properly. Individual skills document themselves in their own
`SKILL.md`.

## Install

With Homebrew:

```sh
brew tap change-fabric/cf
brew install change-fabric
change-fabric-install
```

`brew install` stages the toolkit under Homebrew's prefix and puts one command,
`change-fabric-install`, on your `PATH`. Running it does the wiring. Homebrew
cannot do that step for you: it runs formula install and post-install hooks with
`$HOME` pointed at a temp directory, inside a sandbox that denies writes to your
real home, so nothing a formula does there would survive.

Without Homebrew, clone and run the installer directly:

```sh
git clone https://github.com/change-fabric/change-fabric.git
ruby change-fabric/install.rb
```

Either path generates host-specific skills, links Claude discovery entries into
`~/.claude/skills`, and wires hooks into
`~/.claude/settings.json` (backed up alongside it as `settings.json.bak`), and
mirrors into `~/.pi` and `~/.config/opencode` when present. GitHub Copilot gets
portable-named skill copies (`cf-x`) in `~/.copilot/skills`; skills only, no hooks. The installer needs
Ruby 3.2 or newer (the bundled scripts use `Data`; CI runs 3.4), takes no
input, and is idempotent.

Codex gets managed skills in `~/.agents/skills`. Invoke `$cf-roast`,
`$cf-merge-ready`, etc., or select through `/skills`. **`/cf:roast` and other
Claude slash names are not registered Codex commands.** Pi uses
`/skill:cf-roast`; OpenCode and Copilot use their native skill interfaces.

The installer also wires native Claude, Codex CLI, and Copilot CLI lifecycle
adapters and the Pi/OpenCode extensions. Codex hooks must pass Codex's own trust
review (`/hooks`) and feature configuration before they run. Installation does
not grant trust or change permissions. Cloud/editor/desktop surfaces require
separate verification; file presence does not establish active hooks.

Merge mode and availability use a shared runtime under
`~/.local/share/change-fabric/bin` with state at
`~/.local/state/change-fabric`, isolated by host, project, and session. Legacy
Claude mode state is read as a compatibility fallback. Other CF subsystem
stores remain in their existing locations.

**Re-run `ruby install.rb` after each clone update**, or
`change-fabric-install` after a Homebrew upgrade. Generated skills and the Pi and
OpenCode host extensions refresh; the extensions are copied under
`~/.local/share/change-fabric/extensions`, and any file you edited there moves to
`~/.local/share/change-fabric/backups/` instead of being overwritten.
User-owned skill collisions survive. Codex may need a new session to refresh
discovery and hook trust review after changed hook definitions.

The installer adds `~/.local/bin/cf` when that name is unowned; add
`~/.local/bin` to PATH if necessary. It preserves an existing foreign `cf`.
From the checkout, diagnostics always work as:

```sh
ruby scripts/cf_cli.rb doctor --host codex
ruby scripts/cf_cli.rb doctor --host codex --json
```

The report separates installed files, configured adapters, version evidence,
and live-test scope. See [ARCHITECTURE.md](ARCHITECTURE.md) for host
portability.

## Verify the install

The installer prints the hook directory, every skill it linked, and the settings
file it wrote. Two checks confirm it from the outside:

```sh
ls -l ~/.claude/skills | grep -c 'cf:'           # skill symlinks, expect dozens
grep -c '.claude/cf/bin' ~/.claude/settings.json  # wired hooks, expect > 0
```

Then start a new `claude` session in any git repo. Before it answers anything,
CF's SessionStart adapter states the current merge mode. Use `/cf` to choose
another mode. That context is the check that hooks are firing. Hooks are read once at session
start, so a session that was already open when you installed will not show it.

## Troubleshooting

**BREAKING: a paid skill exits 4 after upgrading.** Paid API keys are now per
project. `OPENAI_API_KEY`, `ELEVEN_LABS_API_KEY`, `ELEVENLABS_API_KEY`,
`GEMINI_API_KEY`, `TYPESAFE_API_KEY`, `CF_SECRETS_ENV` and the old
`secrets.yml` pointer file are ignored (a set variable gets one warning naming
it, never its value). Re-enroll
each project from your own terminal, or enroll once at a parent folder and
confirm inheriting it per project:

```sh
ruby ~/.claude/cf/bin/cf_keys.rb enroll openai --dir ~/code/app
ruby ~/.claude/cf/bin/cf_keys.rb status --dir ~/code/app
```

See [key enrollment](skills/enroll/reference/key-enrollment.md).

**A paid skill exits 4 with `"reason":"revoked"` or exits 1 with a
`cf_key_error` line.** The provider rejected the call. Revoked (401 or 403)
means enroll a new key with the printed snippet. Otherwise the line names the
class (`quota_exhausted`, `rate_limited`, `bad_request`, `server`) and the next
step; a quota is never retried and a rate limit is retried three times first.
See [provider failures](skills/enroll/reference/key-enrollment.md#provider-failures).

**The agent is denied a read of `.env` after upgrading.** By design: agent
file tools and shell commands are denied on `.env` and `.env.<suffix>` files
in every project where cf is installed. `.env.example`, `.env.sample` and
`.env.template` stay readable. Edit the file yourself, or stage the value with
`cf:secret-intake` and have the agent run
`ruby ~/.claude/cf/bin/secret_intake.rb push NAME --to env:<path>`. See
[secret intake](skills/secret-intake/SKILL.md).

**Hooks error or stop firing after `brew upgrade ruby`.** The hook commands in
`settings.json` name a Ruby interpreter by path, and a Ruby upgrade moves it.
Re-run the installer.

**A `cf:` skill is not found, or the links look broken.** The symlinks point at
a source tree that moved, was deleted, or (on Homebrew) was replaced by an
upgrade. List the broken ones with

```sh
find ~/.claude/skills -maxdepth 1 -type l ! -exec test -e {} \; -print
```

and re-run the installer.

**A new skill from a release never appeared.** Same cause: the upgrade staged
it, nothing linked it. Re-run the installer.

**You already have a hand-rolled `~/.claude`.** The installer only touches what
it owns. It removes and rewrites hook entries whose command names
`~/.claude/cf/bin` (or the pre-rename `~/.claude/pst/bin`) and leaves every other
hook and every other settings key alone, after backing the file up. In
`~/.claude/skills` it prunes only symlinks pointing into this repo's `skills/`,
leaving real directories and links into other repos untouched.

**`~/.claude/settings.json.bak` is not a pre-cf settings file.** It is rewritten
on every install run, so it holds the state from just before the most recent
one, which already had cf hooks in it.

## Contributing

Merging to `main` stages work; nothing is released until the matching tag is
pushed. Three tracks (the toolkit, the spec, and the site) each release on their
own tag. See [RELEASING.md](RELEASING.md) for the full model and the runbook,
and [AGENTS.md](AGENTS.md) for the rules this repo holds itself to.

### From a merged PR to somebody's machine

`RELEASING.md` covers cutting a release. This is what happens after, for the
toolkit track, and how much of it is automatic.

1. Your PR merges to `main`. Nothing is released. No user sees the change.
2. A maintainer pushes a `skills/vX.Y.Z` tag by hand. Workflows never push tags.
3. The tag fires two independent workflows. `release-skills.yml` publishes a
   GitHub Release covering the commits since the previous toolkit tag.
   `bump-tap-formula.yml` runs `brew bump-formula-pr` against
   [`change-fabric/homebrew-cf`](https://github.com/change-fabric/homebrew-cf)
   and opens a PR there bumping the formula's `url`, `version` and `sha256` to
   the new tag's release tarball. They are separate on purpose, so a tap failure
   never blocks the release.
4. **A human reviews and merges that tap PR.** Nothing is automatic here.
   Until it merges, `brew upgrade change-fabric` still resolves to the previous
   release.
5. A user runs `brew upgrade change-fabric`, then `change-fabric-install`. Both
   steps are theirs to take; Homebrew's sandbox rules out doing the second one
   for them.

So a change reaches a machine only after a merge, a tag, a tap-PR merge, and a
user upgrading. A clone install skips steps 2 through 4 entirely and picks the
change up on the next `git pull` plus `ruby install.rb`.

## Docs

The spec and the platform docs live at
[changefabric.org](https://changefabric.org).
