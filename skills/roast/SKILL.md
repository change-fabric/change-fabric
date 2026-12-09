---
name: cf:roast
group: workflow
providers: [openai, elevenlabs]
description: Multi-round roast of a UX, writing, architecture, git diff, or Terraform or AWS infra, optionally through cf rubric lenses. An OpenAI critic returns P0/P1/P2 issues as JSON; Claude accepts or rebuts each and fixes them. Stops when no P0 or P1 is open, on no progress, or at the round cap (12); the score is advisory. Paid, so it runs only when invoked by name or loaded by cf:design, cf:walkthrough, cf:prototype, cf:plan, or cf:drive thorough.
---

# CF roast

Source: the OpenAI Responses API with image input and Structured Outputs, https://developers.openai.com/api/docs/guides/images-vision and https://developers.openai.com/api/docs/guides/structured-outputs (checked 2026-10-28). The usability lens is cf:usability.

A thin command over `ruby ~/.claude/cf/bin/roast.rb`, which makes one critic call per round. Everything judgment-shaped (accept, rebut, fix) is this session's job, not the script's.

## When

Optional, after screens exist: cf:design may roast a draft's mock screens, cf:prototype and cf:walkthrough may roast the stills before recording motion. cf:walkthrough runs this loop by default on every draft render, before any human sees it: one round per draft over keyframes of the draft MP4 plus the narration transcript and captions, a walkthrough rubric, a stop rule of score 8.5 or more with no P0 or P1, 5 rounds, or its run spend cap (`--roast-max-usd`, across rounds, logged in `roast/spend.json`), and changed-scene-only re-renders between rounds. Its `--final` refuses with no roast on record, an open P0 or P1, or an unfinished loop unless `--allow-roast-findings` is passed. The response, fix, and next-draft loop below is the same. It runs on screenshots or on any text file, including a diff (`git diff > change.diff`), a `.tf` file, or an architecture doc. Never without the user knowing it spends money.

## Inputs

- Screenshots: PNG, JPEG, or WebP, one per screen state. For cf:prototype screens use the stills (`prototype_capture.rb --still`); for a running app, capture in browserless.
- Text, instead of or beside screenshots: `--text <file>` (repeatable). See Text roasts.
- A brief: a short text file (the audience, the goal of the screens, the one task that matters, constraints from DESIGN.md). The critic only knows what the brief and pixels tell it.
- `roast/` beside the artifact (the log directory).

`ruby ~/.claude/cf/bin/roast.rb --brief brief.md --shot a.png --shot b.png [options]`

- `--out-dir <dir>` (default `roast`): round logs land here and prior rounds are read from here.
- `--history <dir>`: read prior rounds from another directory (default: the out dir).
- `--round <n>`: default is the next number after the highest logged round.
- `--backend auto|codex|api` (default `auto`; env `CF_ROAST_BACKEND`, the flag wins): which critic runs. `auto` tries the Codex CLI first, under the user's ChatGPT subscription, and falls back to the paid OpenAI API when codex is not installed, not logged in with ChatGPT, out of usage, credits or rate limit, lists no vision-capable model, or the server rejects every ranked model (a rejected model costs no quota, so up to two more are tried). `codex` never falls back; `api` never uses codex. Any other codex failure (schema-invalid output, timeout, crash, an unreadable probe) fails the round by name and never falls back. A codex round costs no USD: the estimate reads `subscription (codex, <model>), no USD`, the spend ledger records `usd 0.0` plus `subscription_tokens`, and `--max-usd` still governs any API fallback. Tiers `sol` and `terra` map to the strongest vision model the live `codex debug models` list offers, ranked by `CODEX_MODEL_RANK` in `scripts/roast_codex.rb` (an unranked model prints one warning line); `--model` or `CF_ROAST_MODEL` is passed through as is. Only the official CLI is used: tokens are never read, and `OPENAI_API_KEY` and cf secrets are scrubbed from its environment. Codex is looked up on PATH; set `CF_ROAST_CODEX` to a command when it is not there (for example `CF_ROAST_CODEX="$HOME/.nvm/versions/node/v24.18.0/bin/codex"`), and `CF_ROAST_CODEX_TIMEOUT` (default 300 seconds) bounds a call. `--video` is API-only: under `auto` it prints `roast: --video is API-only, using API`, under `codex` it refuses by name. cf:walkthrough inherits the backend (`--backend`), and a codex-only run needs no enrolled key.
- `--max-usd <n>` (default 0.5): the ceiling. A call that would pass it is refused before any request.
- `--transcript <file>`: narration and caption text the critic reads next to the frames; it joins the cache key.
- The review contract, required: the artifact declares what it is. `--kind explainer|promo|demo|email|doc|pr|post|arch|code|infra|fidelity`, `--audience <text>`, and `--purpose <outcome>` (repeatable, the outcomes a viewer must be able to state afterward), or `--storyboard <storyboard.json>` to read its `review` object (`kind`, `audience`, `purpose`). Precedence per key: flags, then the storyboard, then `change_config.design.roast.kind` and `.audience` in CHANGE.md. The script refuses (exit 1, before any call) when audience or purpose resolves empty. The critic runs a purpose test, not a generic first-visit test: per outcome pass, partial, or fail in `purpose_test` (`thirty_second_test` keeps the overall verdict). Score anchors: 3 fails its audience, 5 has a blocking flaw for it, 7 serves it with clear fixes left, 9 ship it. An explainer needs no call to action or install link unless a purpose asks; a promo keeps the what, who, next-step test; a demo must show the thing running. The critic is told frames are sampled keyframes and captions may be sidecar srt or vtt, so pass `--transcript` and it will not report missing captions from keyframes alone.
- `--cache <dir>` (default `~/.claude/cf/roasts/<dashed repo path>/`, outside the repo, shared with `--video`; critics an older run cached under `<repo>/.cache/roasts/` move there on the next run, same keys), `--estimate-only`, `--model <name>`, `--effort <level>`. The model resolves through one chain: `--model`, then `CF_ROAST_MODEL`, then the repo config `model`, then the per-kind default (`gpt-6.1-terra` for the text kinds `email`, `doc`, `pr`, `post`, `diff`, `code`, `arch`, `infra`; `gpt-6.1-sol` for screenshots, the walkthrough kinds `explainer`, `promo`, `demo`, and video). Each step accepts the aliases `terra` (`gpt-6.1-terra`) and `sol` (`gpt-6.1-sol`); any other name passes through as a full model ID. Any `--shot` defaults the model to Sol unless `--model`, env or config overrides it. The estimate prices the model that runs; a model with no known price is estimated at Sol rates with a warning line, so it is never underpriced.
- `--effort none|low|medium|high|xhigh|max` (default `medium`) is always sent as `reasoning.effort`. `none` on a Sol model is refused (exit 2). The cache key gains an effort field only when the effort is not `medium`, so rounds cached before this flag existed still hit.

`roast.rb decide --out-dir roast [--cap 12]` prints `roast decision: stop|continue: <reason>`, then `p2: <N> logged to <dir>/p2-ledger.jsonl` and `followups: <ids or none>`, from the latest logged round, so the stop rule is not re-derived by hand. `--target` is still accepted, prints a warning and is ignored. On a stop it writes the P2 ledger beside the rounds.

Settings from CHANGE.md: when the repo's root `CHANGE.md` sets `change_config.design.roast`, its keys fill in for absent flags: `rounds` for `decide` (`--cap`; `target` is deprecated and ignored), `max_usd` for the ceiling (`--max-usd`), `model` for the critic (an alias or full ID; `--model` and `CF_ROAST_MODEL` both win over it), `kind` and `audience` as review defaults. A flag given always wins; a key left unset keeps this script's default. `--repo <dir>` names the repo (default the working directory). `roast.rb settings [--repo <dir>]` prints the resolved `auto`, `rounds`, `max_usd`, and `model`; a loading skill (cf:design, cf:prototype, cf:walkthrough) skips the roast when `auto` is false, the same as `--no-roast`. A malformed block is a named failure (exit 1).

Exit codes: 0 ok, 1 a named failure (ceiling, missing key, HTTP error, invalid reply, missing file, missing audience or purpose, sensitive term), 2 usage, 3 kind ambiguous, 4 enroll a key.

## Text roasts

`--text <file>` (repeatable) sends text to the critic next to or instead of `--shot` images; give at least one of the two. Text kinds: `email` (is the ask, the deadline, and why it matters to the reader clear; length, tone, what could land badly), `doc`, `pr`, `post`, plus three CLI-only kinds: `arch` (a production architecture: reliability, scalability, maintainability), `code` (a unified diff: correctness risk and smells, `where` is file:line), and `infra` (Terraform or AWS config: change safety, security, cost, reliability). The CLI-only kinds take `--kind` or inference (a diff infers `code`, a `.tf` file `infra`, an `## Architecture` heading `arch`); CHANGE.md `roast.kind` does not accept them yet. Audience and purpose are still required; the score anchors, 8.5 target, and spend cap are unchanged. Each issue's `where` is a quoted phrase or paragraph number (a screen or scene for visuals); older rounds and response files that say `screen` still work.

`/cf:roast --text draft.md --kind email --audience "Finance leads at a mid-size firm" --purpose "Approve the budget by Friday"`

Kind inference: when no flag, storyboard, or CHANGE.md names a kind, roast infers one from cheap cues (a storyboard's narration; a `.eml`, `Subject:`/`To:` headers, or a greeting for email; a test plan or `Closes #n` for pr; hashtags for post; several headings for doc), prints `roast kind: <kind> (inferred, confidence ...)`, and proceeds. `roast.rb infer --text FILE | --storyboard FILE` previews it. Image-only input with no cues stays kind-less. If the cues do not settle on one kind, it exits 3 with `roast: kind is ambiguous: candidates X, Y; pass --kind` and spends nothing. Resolve that with AskUserQuestion (the candidates as options), and ask for a missing audience or purpose the same way, then re-run with the answer as a flag. Under away mode take the top candidate and report the assumption.

Privacy: before any call, the brief, `--text` files, the transcript, and prior rounds (in `--video` mode too) are scanned against the project's sensitive terms: the global `~/.claude/cf/sensitive_terms.txt` plus `~/.claude/cf/sensitive_terms.d/<key>.txt`, where `<key>` is the project's absolute path with slashes turned to dashes (the `--project DIR`, else the git toplevel of the cwd, else the cwd). One term per line, case-insensitive, either file skipped when absent; `CF_SENSITIVE_TERMS_FILE` replaces both. A match refuses with exit 1 and the count of terms matched, never the term, unless `--allow-sensitive` is passed; do not pass it without the user's say-so.

## Fidelity roasts

`--kind fidelity` with `--pair proto.png=ref.png` (repeatable; a pair implies the kind) compares a prototype still with a still of the production app it extends, for a monorepo design target (spec 0.18.0). Each pair sends the prototype then the reference, and the brief lists the pairing. The critic judges design-system fidelity only: type, spacing and layout, components, color, and the app shell. It ignores data content, copy, and masked regions. Audience and purpose default to the app's own team and "each prototype still reads as a screen of the production app"; flags still win. CLI-only: CHANGE.md `roast.kind` does not accept it. The sensitive-terms scan and the printed estimate run before the call as usual; reference stills come from `prototype_reference.rb` into the ignored `.cache/reference/<target>/` and are never published. In cf:prototype the loop logs to `roast/fidelity/`, stops at no open P0 or P1, a no-progress stop, or the round cap under the same stop rule below, and its stop is the stills sign-off.

`/cf:roast --brief brief.md --pair .cache/stills/analytics/000001.png=.cache/reference/portal/admin-analytics.png --out-dir roast/fidelity`

## Lenses

A lens is the body of a cf rubric skill (for example cf:terraform, cf:aws, cf:refactoring) added to the critic prompt as an extra rubric. cf:simplicity, the anti-over-engineering rubric, is a lens only: it has no `auto:` block, so the path router never suggests it and it applies only when named with `--lens cf:simplicity`. `--lens NAME` (repeatable) takes `aws` or `cf:aws`. Ruby routes, a classifier-role agent culls:

1. Run `ruby ~/.claude/cf/bin/roast.rb infer --text FILE...` and read the `roast lenses suggested:` line, the rubric skills whose paths match the inputs (including the `+++ b/` paths inside a diff). Nothing is applied silently.
2. If candidates exist and the user named no lens, run one Agent (subagent_type general-purpose, model {{model:classifier}}, description starting `[role:classifier]`, foreground). Give it the input file paths and each candidate's `~/.claude/skills/cf:NAME/SKILL.md`. Ask for a JSON list of the candidates whose rubric clearly applies to the input, with a one-line reason each. Drop any name it returns that is not in the candidate list.
3. Pass each kept name as `--lens cf:NAME`. A lens the user named always applies, culled or not.
4. cf:plan step 7b selects its plan-roast lenses through `plan_lenses.rb` (cf:simplicity plus up to 3 routed), and culls them with one tools-off `claude -p --model {{model:classifier}} --max-turns 1` call (`--cull`), not debited against the roast budget.
5. Only `group: rubrics` skills are lenses; any other name exits 2. Lenses apply to stills, text, and `--video` roasts; in video mode they append to the video rubric as they do for stills. Lens bodies join the cache key, the estimate, and the sensitive-term scan.

## Video mode

`roast.rb --video walkthrough.mp4 --brief brief.md [--transcript walkthrough.vtt]` roasts a finished video as a whole. It pairs with the stills roast: stills check each screen up close, video mode checks what only plays in motion. Its model resolves through the same chain as stills (`--model`, `CF_ROAST_MODEL`, repo config, the video default `gpt-6.1-sol`), with `CF_ROAST_VIDEO_MODEL` as a video-only override checked after `--model` and ahead of `CF_ROAST_MODEL`. `--effort` and `--repo` work as for stills. The API takes no video, so ffmpeg samples the MP4 at about 1.5 fps, 1280px wide, and every frame goes in one request, in order, each labelled with its mm:ss time. The narration cues come from the .vtt next to the MP4 unless `--transcript` names another file.

The rubric covers narration against the picture, pacing, abrupt cuts, cursor motion, voice and music balance (inferred from the cues, since the critic cannot hear), whether the story holds for the audience in the brief, and text readability as it plays. A craft section (`RoastVideo::CRAFT_RUBRIC`, adapted in our own words from the MIT video-editing checklists, notice in `THIRD_PARTY_NOTICES`) judges composition, type, density, motion grammar, and hook and close; craft issues start their problem with `craft: <area>:`. The reply is the stills JSON plus a `timestamp` (mm:ss) on every issue.

It reads the same history (stills rounds and earlier video rounds with their responses), prints the estimate first, refuses past `--max-usd` (default 0.5), and caches by model, effort (when not medium), brief, transcript, history, and the MP4 sha256. It writes `roast/round-N.video.json` (with `craft: { version, master_sha256 }`, the SHA-256 of the MP4 it watched) and `roast/round-N.video.md`, where N defaults to the latest stills round. Respond in `round-N.video.response.json`, same shape as the stills response. A 2-minute video is about 180 frames and roughly $0.40.

## Audio roasts

`roast.rb --audio CLIP.mp3 [--audio CLIP2.mp3]... --brief brief.txt` roasts a batch of narration clips, each with WebVTT captions, until every clip is client ready. Source: Chat Completions with `input_audio` and `gpt-transcribe`, https://developers.openai.com/api/docs/guides/audio-chat-completions and https://developers.openai.com/api/docs/guides/speech-to-text (checked 2026-11-17).

Inputs and pairing. Captions pair by position (`--vtt`, one per `--audio`) or as the sibling `<stem>.vtt`; a bound alignment pairs the same way (`--alignment`, or `<stem>.alignment.json`). A missing VTT, a count mismatch, or a flag that disagrees with an existing sibling exits 2. `--out-dir` (default `roast-audio`) holds `batch.json`, the only record of batch membership. Each clip keeps an immutable id, `src-<8 hex of the expanded source path>`. Its current take starts as the source and moves to an approved re-voice, and the source file is never written. Re-running the same `--audio` selection resumes the batch. Adding or dropping a source exits 2 unless you pass `--new-batch`, and naming a take path as `--audio` exits 2.

Each clip runs three stages in order (`--stop-after gate|words|judge`, default judge). One processed run is one attempt (`--max-attempts`, default 4).

1. The gate is free and runs in the pinned FFmpeg container:

| Check | Pass when (flag, default) | Auto-fix |
|---|---|---|
| Guard | at most 20 MB and 600 s | none |
| Format | mp3, `--channels` 1, `--sample-rate` 44100, at least `--min-kbps` 128 | re-encode at `--fix-kbps` 192 |
| Loudness, true peak | `--lufs` -16 +/- `--lufs-tol` 1, at most `--max-tp` -2 dBTP | two-pass loudnorm, TP target `--max-tp` - 1 |
| Source clipping | no clipped samples (`--max-clipped` 0), peak under -0.1 dBFS | none: terminal |
| DC offset | abs at most 0.005 | 20 Hz highpass |
| Noise | RMS at most `--noise-max` -60 dBFS over expected pauses (alignment gaps, `--noise-window S-E`, or cue gaps of 0.2 s or more) | none: terminal; `unverified` with no such pause |
| Edge pad | lead and tail in [`--pad-min` 0.1, `--pad-max` 0.5] s | trim, then pad to the midpoint, with the captions shifted by the measured delta |
| Captions | structure only: ordered, inside speech, no uncaptioned speech | the trim shift; otherwise terminal |

   Fixes go to `<id>/fixed/<id>.a<attempt>.mp3` with a shifted `.vtt` and are gated again. A target still missed after the fix is terminal. `--no-fix` reports without fixing.
2. The word check compares speech against the cue text. With bound alignment it is free, and cue word boundaries are checked to +/-250 ms (timing `verified`). Otherwise one `gpt-transcribe` call, sent with no caption hint, transcribes the gated clip. The reply is cached by audio and model, and timing is `unverified`, shown in the summary but not blocking. Each op (`missing`, `extra`, `substituted`, `cue_timing`) has a stable id and a cue. To excuse a substitution from a transcript, write `<id>/words.response.json` (or pass `--word-response`):

```json
{ "source_id": "src-3f9a1c2b", "inputs": { "audio_sha256": "<gate.json deps>", "vtt_sha256": "<gate.json deps>" },
  "rebuttals": [ { "op_id": "a1b2c3d4e5f6", "reason": "proper_noun", "evidence": "Kubernetes is spelled in the brief" } ] }
```

   Allowed reasons: `proper_noun` (the term is a manifest `pronunciations` key or is spelled in the brief), `number_format` (`"12 = twelve"`, the forms must normalize equal), and `homophone` (`"too/two"`, from a built-in list). Missing, extra, timing and alignment-sourced ops cannot be rebutted. A rebuttal for other inputs, an unknown op, or failing evidence is ignored with a warning.
3. The judge, `gpt-audio-1.5` by default (`--model gpt-audio-mini`), hears the gated clip and judges only prosody, pacing, emphasis and TTS artifacts. It never judges word accuracy, loudness or format. Each issue cites a cue, and Ruby adds its m:ss.s stamp. It sets `revoice` when only a new take can fix the issue. The reply is JSON stated in the prompt, because the model rejects `json_schema`. An invalid reply exits 1 by name, and the raw reply goes to `<id>/raw/`.

Ready means the gate passes, no word errors remain after valid rebuttals, there is no P0 or P1, and the score is at least 9. Every record carries the hashes it was computed from. A change to the audio, captions, alignment, gate flags, rebuttals, brief, model, rubric version or manifest moves the stale record to `<id>/stale/<n>/` before anything reads it. States: `ready`; `retryable` (a stage has work to do); `blocked` (unchanged since its last verdict: needs a re-voice, a caption fix or a rebuttal); `exhausted` (attempts used). The runner skips ready, blocked and exhausted clips without counting an attempt. `summary.md` has one row per clip: state, attempts, gate, words raw/accepted, timing, score, P0/P1 and regen. `roast.rb decide --audio-batch DIR` prints one line per state, then `roast decision: stop|continue: <reason>`. It continues only while a clip is retryable and the ledger can spend.

Spend. Every paid call (transcription, judge, re-voice) first reserves an upper bound in `DIR/spend.json`, under a lock on `DIR/spend.lock`, then settles its real cost. The per-call ceiling is `--max-usd` (default 0.5) and the run cap is `--run-max-usd` (default 1.0) across every clip, round, transcription and re-voice. The judge bound is twice the measured audio rate (`RoastAudioLedger::MEASURED_AUDIO_TOKENS_PER_SECOND`, 10/s) plus one token per prompt byte plus the output cap. Transcription is bounded by the minute, and a re-voice by characters at the ElevenLabs rate. A call that cannot be bounded is refused. A call that settles above its reservation halts the batch until someone recalibrates and clears `halted` by hand. An unreadable ledger counts as the cap reached. `--estimate-only` prints the bounds and spends nothing.

Re-voice. `--manifest` names each clip's text and voice. The flat form is `{ "clips": [ { "file": "intro.mp3", "text": "...", "voice_id": "...", "model": "...", "settings": {...}, "pronunciations": [ { "text": "...", "say": "..." } ] } ] }` (pronunciations as in cf:narrate; a re-voice applies them through an ElevenLabs pronunciation dictionary, and a mispronunciation is not executable until the term has one); cf:narrate's voice and text are the source for it. A directory of per-clip JSON files (`<audio stem>.json`) is read through dotted paths, where `[]` walks an array: `--text-path 'items[].line.text'` joined in `--order-key` order, `--pause-key` (default `pause_ms`) per item, `--voice-path`, `--model-path` and `--settings-path`. Manifest text is scanned for sensitive terms. Every non-ready clip gets `<id>/regen.json` with its reasons, a retake (text, voice, settings with deterministic deltas: an artifact raises stability by 0.15, capped at 0.85; pacing moves speed by 0.05, kept within 0.7 to 1.2), an instruction and an estimate. It is `revoice`, `caption-fix` (timing or structure), or `report-only` (no manifest entry, or text in segments with pauses that one take cannot reproduce). A proposal is executable only while an attempt remains. Deltas build on the settings of the current take, so a second round moves further.

The loop:

1. Run `ruby ~/.claude/cf/bin/roast.rb --audio <clips> --brief <brief> --manifest <manifest> --out-dir roast-audio` (show the `--estimate-only` line first).
2. Read `roast-audio/summary.md`.
3. Fix the free items: captions, and rebuttals with evidence.
4. Once per round, ask with AskUserQuestion "Re-voice these N clips for about $X?", listing each `regen.json` reason and instruction. Never re-voice without that yes.
5. On yes, run `ruby ~/.claude/cf/bin/roast.rb --audio-regen roast-audio --approve <source_id>...`. It re-checks attempts and scans the retake text for sensitive terms (`--allow-sensitive` overrides) at dispatch, and writes `<id>/takes/<id>.t<n>.mp3` with a bound alignment sidecar. Clips not approved are untouched.
6. Re-run the same selection, which resumes the new takes: `ruby ~/.claude/cf/bin/roast.rb --audio <the same source mp3s> --brief <brief> --manifest <manifest> --out-dir roast-audio`.
7. Run `ruby ~/.claude/cf/bin/roast.rb decide --audio-batch roast-audio`; on `continue` go to 2. Raise the cap only on the user's say-so, with `--max-attempts N` on the same selection.

The audio itself cannot be scanned for sensitive terms; the captions and manifest text are. Noise under speech, or in a clip with no pause of 0.2 s or more, is left to the judge.

## The round

1. Run `roast.rb` with `--estimate-only` for round 1 and show the user the `roast estimate:` line. The estimate is a rough token-based planning figure, not a quote. Each later round costs more as history grows.
2. Run it for real. It writes `roast/round-N.json` (the critic's JSON) and `roast/round-N.md` (a readable copy), and prints the score. Every issue also carries `saving`: the critic's estimate of the lines, files, and dependencies the fix would remove (`{"lines": N, "files": N, "deps": N}`, any count null), or null when not applicable. It is an estimate, printed as such in the markdown, never a measured figure; rounds logged before the field existed still load.
Each issue in `round-N.json` carries a stable `id` (`R<round>-<priority>-<n>`, for example `R1-P0-1`; video rounds use `R<round>V-...`) and a top-level `severity`; rounds logged before these fields are read back with the same ids. `--scope film` (alias `as_shipped`, or storyboard `review.scope`) is for filming an app as shipped: the critic grades camera work, framing, pacing, narration accuracy against the picture, and captions, and puts product UI observations in `product_notes`, which is logged in the markdown and never counts toward the score or the P0/P1 stop rule. The scope joins the cache key, so existing cf:walkthrough live-board rounds re-run once under film scope; pass `scope: product` to keep old rounds.

3. Respond to every issue, in your own words, never by rubber-stamping. `roast.rb respond --out-dir roast [--round N] [--video] [--force]` scaffolds `roast/round-N.response.json` from the round file, one entry per issue with `id`, `severity`, `where`, `summary`, and an empty `verdict` and `reason` to fill in (it never overwrites without `--force`). A response matched by `id` needs no `screen` or `problem`. The hand-written shape still works:

```json
{ "responses": [
  { "screen": "home", "problem": "<the critic's problem, short>", "verdict": "accept", "change": "<what you will change>" },
  { "screen": "pricing", "problem": "<...>", "verdict": "rebut", "reason": "<why the critic is wrong, tied to the brief or DESIGN.md>" } ] }
```

   Accept what is right even when it stings. Rebut only with a reason grounded in the brief, DESIGN.md, or the user's stated constraints; a rebuttal with no such ground is an accept. The next round's critic sees these and may hold the line.
4. Apply the accepted fixes to the artifact (screens, DESIGN.md, tokens), keeping to the tokens and the cf:usability, cf:fractal, and cf:prototyping rules (load cf:fractal by name before applying a layout or spacing fix, so a fix reuses an existing module instead of inventing one). Do not touch what the roast did not raise.
5. Re-capture the screenshots, then run `roast.rb decide`. On `continue`, go to step 2 for the next round; on `stop`, finish. When the stop is blocking, report the open P0 as blocking and do not present the run as done. When it printed `followups:`, run the local pass in Open P1s at the stop; never another `roast.rb` round for a P1.

## Stop rule

`roast.rb decide`, the fidelity loop, and `PRINCIPLES.md` share one findings-only rule. The score never enters a condition (it is printed as `Score (advisory)`). Open means a P0 or P1 the response file did not rebut. First matching row on the latest round wins, with cap C (default 12):

| Row | Condition | Result | Reason text |
| --- | --- | --- | --- |
| 1 | no open P0 or P1 | stop, pass | `no open P0/P1` (P2s warn and go to the ledger) |
| 2 | open P0 or P1, below the cap, progress | continue | `open P0 N, P1 M` |
| 3 | open P0, at the cap or no progress | stop, blocking | `<round cap C reached\|no progress: ...>; open P0 blocks` |
| 4 | open P1 only, at the cap or no progress | stop, blocking until the local pass settles it | `<...>; open P1 needs the local follow-up pass`, with followups |

No progress means the open P0 plus P1 count did not drop across two consecutive rounds (earliest at round 3). The user may override the cap. A P0 is never success: report it as blocking. An open P1 earns another paid round until the cap or no progress; past that, no further paid round runs and the P1s go through the local pass below. A P1 the pass resolves or escalates no longer blocks.

## Evidence bar

Every critic issue carries `evidence: { kind, quote, ref }`, kind one of `test`, `invariant`, `policy`, `none`. An answer without it, or with a bad kind, is malformed: the round fails (exit 1, no round file) and is retried, never passed.

The bar covers code reviews only: a round whose inputs were text files inside the `--repo` checkout (source, a diff) and nothing else. The round records this as `evidence_checkable` in `round-N.inputs.json` when it runs. Screenshot, video, and audio rounds, plan or other documents from outside the repo, and rounds with no record keep the plain rule: every open P0 and P1 blocks. Rounds in one history are judged one by one. For a code round, `roast.rb decide` (always given `--repo`, default the working directory, and `--ref <sha>` to read files at the reviewed commit) counts an open P0 or P1 as open only when its evidence verifies:

- `test`: run the cited test with `scripts/fail_before_fix.rb`; when it fails on the base and the finding reproduces, set `"reproduced": true` on the row carrying that issue's id in `round-N.response.json` (or in the `--verdicts` entry).
- `policy`: the quote is in the cited file verbatim.
- `invariant`: `ref` is `path:line` and the quote, line by line, starts at that line. An unresolvable `--ref` is refused.
- `none`, an empty quote, or a quote not found: advisory.

Unverified P0s and P1s print as `advisory (no verified evidence): <ids>`, go into `followups` marked `"advisory": true` for the local pass, and never block. Only a code round's critic is told the bar; every other round is told the field never changes priority, and the two prompts never share a cached answer. `decide` stores the newest round's verified count as `verified_blockers` (with `verified_at`, the commit or working tree) in `round-N.inputs.json`; the no-progress stall reads those stored counts for earlier rounds (a round with none uses its raw open count) and verifies only the newest live. The evidence prompt and schema changed the critic request, so every cached stills and video round re-runs once.

## Stall handoff

A no-progress stop is a stall. `decide` then prints `roast handoff: ...` lines and writes `roast/stall-handoff.json` (round, open counts, artifact, open findings). Each round keeps its artifact paths in `round-N.inputs.json`, so the handoff names them. From then on `roast.rb` refuses every paid round in that `--out-dir`, stills, `--video`, `--audio` and `--audio-regen` alike (exit 1, no critic call). Paid rounds never resume on their own. Only the human resumes them, with `roast.rb resume --out-dir roast --reason '<why>'`: it records the latest round in `roast/stall-resume.json` and clears the handoff, and a new stall then counts only from that round on. Deleting the handoff file alone does not resume. On a stall, launch one background adversarial review agent (`run_in_background`, no paid calls) with the current artifact and the open findings, then run the local P1 pass on what it confirms.

## Open P1s at the stop

On rows 3 and 5, `decide` prints a `followups:` block, one line per open P1 with its id, and upserts them into the top-level `followups` array of `roast/round-N.response.json`, next to `responses`. The mitigation pass belongs to the caller and runs locally with no further paid round.

- Id: `r<round>-i<index>-<hash>`, stable across reruns (index is the issue's 0-based position, hash the first 8 hex of SHA-256 over `where`, a newline, `problem`).
- Fields: `id`, `priority` (always `P1`), `where`, `problem`, `fix`, `outcome` (`pending`, `mitigated`, `unresolved`, `escalated`, `declined_by_human`), `judge_verdict` (`null`, `resolved`, `unresolved`), `attempts` (0 to 2), `escalation_reason`, `note`.
- `scripts/roast_followups.rb` (`RoastFollowups.upsert`) keys by id: a rerun of `decide` appends new ids and never resets an entry whose outcome is not `pending`.
- Every `unresolved` and `escalated` follow-up is listed in the caller's final report, never only recorded in the json.
- cf:walkthrough `--final` refuses a fidelity follow-up still `pending` or `unresolved`.

The pass is code: `RoastFollowups::Pass` in `scripts/roast_followups.rb`, run over `round-N.response.json` as `Pass.new(classify:, ask:, mitigate:, judge:, away:).run(path)`. It never calls `roast.rb`. The caller wires four roles:

- `classify`: a `{{model:classifier}}` agent. It returns `needs_human` (true for judgment calls, taste, scope or money) and a one-line reason. It runs first on every pending follow-up, before any fix.
- `ask`: AskUserQuestion with the follow-up and the reason. Approval carries Patrick's direction into the fix; a decline sets `declined_by_human` and nothing is fixed.
- `mitigate`: a `{{model:worker}}` agent (background when there is more than one P1, else this session) that applies the fix and returns a note. It may return a `decision` when the fix raises a new human question; that goes back through `classify`.
- `judge`: a local `{{model:critic}}` agent, never the paid roast, that reads the fixed artifact and the P1 and answers `resolved` or `unresolved`.
- `away`: true when the session is in away mode (`cf:away`). A follow-up that needs a human becomes `escalated` with its `escalation_reason`; `ask` and `mitigate` are never called for it.

Outcomes: `resolved` gives `mitigated`; `unresolved` retries once (`attempts` 2) and then ends `unresolved`. List every `unresolved`, `escalated` and `declined_by_human` follow-up in the final report.

## Judgment the user keeps

Contested calls (a rebuttal the critic keeps repeating, a fix that conflicts with DESIGN.md) are escalated to the user with AskUserQuestion, not settled silently by either model.

## Keys and cost

`OPENAI_API_KEY` from this project's enrolled key only (env vars are ignored), needed only when a call is made; `--audio-regen` needs the ElevenLabs key the same way. On exit 4 (a `cf_enroll` line), load the installed cf:enroll (`~/.claude/skills/cf:enroll/SKILL.md`; `cf-enroll` on Codex, Copilot, OpenCode and Pi) with that line verbatim, then re-run the step once; see `skills/enroll/reference/key-enrollment.md`. A provider rejection is named, never generic: exit 4 with `"reason":"revoked"` (enroll a new key), or exit 1 with a `cf_key_error` line naming `quota_exhausted` (never retried), `rate_limited` (after 3 attempts), `bad_request` (with the provider message) or `server`, plus the next step to relay; see Provider failures in that file. Never print or write it. The cache key is a hash of the model, the effort when not medium, round, brief, history, and the screenshot and text digests, so a rerun of identical inputs is a cache hit: no call, no key, $0.00. A changed screenshot or a new response file is a new key and a new paid call. Exit 5 means the provider is deferred for this project: relay its one-line `[cf] <provider> deferred until` note and continue without the paid output, never as an error.

Image fit: a shot whose long edge passes 2048px is sent as a downscaled temp copy (lanczos, 2048px long edge) made in the pinned ffmpeg container, with a `roast: <shot> is WxH, sending a wxh copy` note. The original file is untouched and still keys the cache. If the container fails, the round fails by name (exit 1) and nothing is sent.

Answer failures are named. An answer cut off at the output cap prints `truncated at max_output_tokens (4000)`, the retry's estimate, and retries once at 16000 tokens (held to the same ceiling); a second cut fails with `roast response truncated at max_output_tokens`. A refusal fails as `roast critic refused: <text>`; any other incomplete or unparseable answer is named too. Each of these saves the scrubbed raw response to `<out-dir>/raw-<round>.json` so the cause can be read.

## Done when

- Every paid round was preceded by a shown estimate and stayed under the ceiling.
- `roast/` holds round-N.json, round-N.md, and round-N.response.json for each round run.
- The report to the user gives the open P0 and P1 count per round, the advisory score, the stop reason, what was fixed, what was rebutted and why, any open P0, every P1 follow-up with its outcome, and the P2 count with the ledger path.
