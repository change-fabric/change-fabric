# frozen_string_literal: true

require 'base64'
require 'digest'
require 'fileutils'
require 'json'
require 'net/http'
require 'open3'
require 'openssl'
require 'optparse'
require 'tmpdir'
require 'uri'
require_relative 'roast_cap'
require_relative 'design_config'
require_relative 'roast_kind'
require_relative 'roast_image_fit'
require_relative 'roast_codex'
require_relative 'roast_followups'
require_relative 'roast_ledger'
require_relative 'roast_lens'
require_relative 'key_project'
require_relative 'path_canon'
require_relative 'roast_response'
require_relative 'sensitive_terms'
require_relative 'walkthrough_cache'
require_relative 'walkthrough_env'

# cf:roast: the deterministic critic-call CLI. One paid call per round sends the
# screenshots, the brief, and the prior rounds' history to an OpenAI vision model
# and gets back structured JSON (score, prioritized issues, a 30-second-test
# verdict). Claude's own accept/rebut/apply step is the skill's job, not this
# script's. Rounds are logged to a roast/ directory (round-N.json, round-N.md),
# keyed by content so a repeat of the same inputs costs nothing and needs no key.
module Roast
  # gpt-6.1-sol: image input, Responses API, Structured Outputs, per
  # https://developers.openai.com/api/docs/models/gpt-6.1-sol (checked 2026-10-28).
  DEFAULT_MODEL = 'gpt-6.1-sol'
  # Short tier names accepted wherever a model is named (--model, CF_ROAST_MODEL,
  # repo config); any other name passes through unchanged as a full model ID.
  ALIASES = { 'terra' => 'gpt-6.1-terra', 'sol' => 'gpt-6.1-sol' }.freeze
  # The env-or-default model, for direct callers that name no kind. The CLI
  # resolves through Roast.model_for instead.
  MODEL = ALIASES.fetch(ENV.fetch('CF_ROAST_MODEL', DEFAULT_MODEL), ENV.fetch('CF_ROAST_MODEL', DEFAULT_MODEL))
  # reasoning.effort is always sent. medium is the default and stays out of the
  # cache key, so rounds cached before effort existed keep their exact key.
  EFFORTS = %w[none low medium high xhigh max].freeze
  DEFAULT_EFFORT = 'medium'
  RESPONSES_URL = 'https://api.openai.com/v1/responses'
  DEFAULT_CEILING_USD = 0.5
  # DEFAULT_CAP, the one round cap, lives in roast_cap.rb (no requires, so
  # design_config.rb can read it without a load cycle).
  PRIORITIES = %w[P0 P1 P2].freeze
  BLOCKING = %w[P0 P1].freeze
  # What an issue's evidence field may cite. Only test, invariant and policy
  # can make a P0 or P1 block; none is the critic saying it has nothing.
  EVIDENCE_KINDS = %w[test invariant policy none].freeze
  NO_PROGRESS_WINDOW = 2 # consecutive rounds without a drop in open P0+P1
  HANDOFF_FILE = 'stall-handoff.json'
  RESUME_FILE = 'stall-resume.json'
  # Review scopes, by accepted name. film (alias as_shipped) grades the camera
  # work on an app as shipped, not the app's own product design; product (the
  # default when unset) grades everything.
  SCOPES = { 'product' => 'product', 'film' => 'film', 'as_shipped' => 'film' }.freeze
  FILM_SCOPE = <<~TEXT.strip
    Scope: film. The app on screen is already shipped and is not under review. Grade only the film:
    camera work, framing and crop, pacing and cuts, narration accuracy against what is on screen, and
    captions (timing, cue splits, readability). Product UI observations (colors, contrast, component
    design, layout of the app itself, a native safe area) are not issues: put each in product_notes
    instead, where they are logged for the product team and never scored.
  TEXT
  DEFAULT_OUT_DIR = 'roast'
  VERDICTS = %w[pass partial fail].freeze
  # Rough planning figures, not a quote: USD per million tokens (input, output),
  # tokens per image, and the output cap. The estimate stays conservative.
  # Prices: standard tier, https://developers.openai.com/api/docs/pricing (checked 2026-10-28).
  # Only the tiers cf:roast runs; an unknown model is priced at the dearest known
  # rate (Sol) and the estimate line flags it, so it is never underpriced.
  PRICES = { 'gpt-6.1-sol' => { input: 2.0, output: 10.0 }, 'gpt-6.1-terra' => { input: 1.0, output: 5.0 } }.freeze
  # Above this many input tokens OpenAI bills 2x input and 1.5x output for the
  # whole request. Roast prompts stay far under it; the estimate applies it anyway.
  LONG_CONTEXT_TOKENS = 272_000
  IMAGE_TOKENS = 1500
  MAX_OUTPUT_TOKENS = 4000
  # One retry at this cap when the first answer stops at MAX_OUTPUT_TOKENS.
  RETRY_OUTPUT_TOKENS = 16_000
  MIME = { '.png' => 'image/png', '.jpg' => 'image/jpeg', '.jpeg' => 'image/jpeg', '.webp' => 'image/webp' }.freeze
  USAGE = 'usage: roast.rb --brief FILE (--shot IMG... | --text FILE...) [--allow-sensitive] [--history DIR] [--out-dir DIR] [--round N] ' \
          '[--max-usd N] [--backend auto|codex|api] [--model NAME|terra|sol] [--effort none|low|medium|high|xhigh|max] [--cache DIR] [--transcript FILE] [--estimate-only] ' \
          '[--storyboard FILE] [--kind explainer|promo|demo|email|doc|pr|post|arch|code|infra|fidelity] [--pair PROTO.png=REF.png]... [--audience TEXT] [--purpose OUTCOME]... [--scope product|film|as_shipped] [--lens NAME]... [--project DIR] | roast.rb --video MP4 --brief FILE [...] | roast.rb --audio CLIP.mp3 [--audio CLIP2.mp3]... --brief FILE [...] | roast.rb infer [--storyboard FILE] [--text FILE]... | roast.rb decide --out-dir DIR [--cap N] | roast.rb resume --out-dir DIR --reason TEXT | roast.rb decide --audio-batch DIR [--max-attempts N] | roast.rb --audio-regen DIR --approve CLIP_ID... | roast.rb respond --out-dir DIR [--round N] [--video] [--force] [--accept-all | --verdicts FILE] | roast.rb settings [--repo DIR]; ' \
          'flags win over the storyboard review object, which wins over change_config.design.roast in CHANGE.md (--repo DIR, default the working directory)'

  # arch, code and infra are CLI-only: CHANGE.md still validates against
  # ChangeSchema::REVIEW_KINDS and rejects them until a spec release adds them.
  CLI_KINDS = RoastKind::CLI_KINDS
  KINDS = ChangeSchema::REVIEW_KINDS + CLI_KINDS

  # The evidence instruction a code review gets (repo text only, see
  # Cli.repo_text_only?): priority follows evidence the decide step can verify.
  EVIDENCE_BAR = <<~TEXT.strip
    evidence: a finding blocks only with evidence. kind test: a reproducing test, named in ref, that
    the author can run with scripts/fail_before_fix.rb. kind invariant: a demonstrated invariant, with
    ref as path:line and quote as the code text at that line. kind policy: a cited policy line, quoted
    verbatim, with ref as its path or path:line. Otherwise kind none, an empty quote and a null ref.
    An unverifiable claim is a P2 advisory, never a reason to cap the score.
  TEXT
  # Every other round (screens, video, documents from outside the repo): the
  # field is a description only and priority keeps the rule above.
  EVIDENCE_NOTE = 'evidence: kind none, quote a short description of what you saw, ref null. It never changes the priority.'

  SYSTEM_PROMPT = <<~TEXT
    You are a harsh, specific critic of a UX, a narrated walkthrough, a piece of writing (an email,
    a doc, a PR description, a post), a production architecture, a code diff, or infrastructure code.
    Roast it: no praise padding, no vague taste talk. Every issue names where it is (the screen or
    scene for visuals, a quoted phrase or paragraph number for text, file:line for a diff or infra
    code, a component name for an architecture),
    the concrete problem the stated audience would hit, and a concrete fix the author can apply. Prioritize: P0 blocks the audience from the stated
    purpose, P1 badly hurts clarity or trust, P2 is polish.
    saving: estimated lines, files, deps removed if the fix is applied; null when not applicable.
    #{EVIDENCE_NOTE}

    The artifact declares what it is: a review contract gives its kind, its audience, and its purpose,
    a list of outcomes a viewer must be able to state afterward. Judge it against that contract, not
    against a generic product page. Do not dock points for something the contract does not ask for.

    Score 0 to 10 against the stated audience. Anchors: 3 means it fails its audience, 5 means it has a
    blocking flaw for this audience, 7 means it serves its audience with clear fixes left, 9 means ship
    it to this audience.

    Run the purpose test: could the stated audience, after watching or reading, state each listed
    purpose outcome? Report one purpose_test entry per outcome, in order, with a verdict of pass,
    partial, or fail and the evidence (a screen, a cue, or the gap). thirty_second_test is the overall
    verdict of that test: fail if any outcome fails, partial if any is partial, else pass.

    Kind guidance. explainer: it teaches the audience something; it needs no call to action, install
    link, or product naming unless a purpose outcome asks for it. promo: keep the what, who, and
    next-step test in addition to the purpose outcomes; a missing call to action is a real flaw.
    demo: it must show the thing running; a described but unshown capability is a flaw.
    email: is the ask clear, is the deadline stated, and is it clear why it matters to this reader;
    judge length, tone, and anything that could land badly. doc: can the reader find what they need
    from the headings alone, is the order the reader's rather than the author's, and is every claim
    concrete and checkable. pr: does the title and opening say what changed and why, is the test plan
    something a reviewer can run, and are risks and follow-ups named. post: does the first line earn the
    read, is there one clear point and one next step, and is the tone right for the audience and venue.
    arch: judge reliability (single points of failure, failure modes, recovery), scalability
    (bottlenecks, state, limits), and maintainability (coupling, ownership, operability); P0 is a
    design that loses data or cannot meet the stated load. code: judge the diff for correctness risk
    and code smells; cite file:line from the hunk; P0 is a bug or a data or security hazard. infra:
    judge Terraform or AWS config for safety of change (destroy or replace, state), security (IAM,
    exposure, encryption), cost, and reliability; P0 is an outage, data loss, or exposure.
    fidelity: the screens come in pairs, a prototype still then a still of the production app it
    extends. Judge only design-system fidelity: type (family, size, weight, line height), spacing and
    layout grid, components (shape, states, density), color and elevation, and the app shell. Ignore
    data content, copy, and masked regions entirely; different numbers or names are not issues. Name
    each issue's where as the prototype still and the region. P0 is a prototype that reads as a
    different product; P1 is a visible system break (a wrong type scale, a foreign component, an
    off-palette color); 9 means a team member could not tell the prototype from the app.
    When the message carries a Lenses block, apply each lens as an extra rubric alongside the kind, and
    name the lens (for example cf:terraform) at the start of the problem for any issue it raised.
    For text, the purpose outcomes are what the reader must be able to state or do after reading.
    product_notes is a non-blocking list of observations about the product itself; leave it empty
    unless the review contract names a scope that sends product observations there.

    Production facts you cannot see. The frames are sampled keyframes, not the full video, so do not
    infer motion or timing gaps from them alone. Captions may ship as sidecar srt or vtt files rather
    than burned into the frames. When a narration transcript or caption cues are supplied, do not
    report missing captions because none show in the keyframes.

    You are given earlier rounds. Do not repeat an issue that was fixed; hold the line on one the
    author rebutted weakly; accept a rebuttal that is sound and say so in the summary.
    When a narration transcript with captions is given, critique it too: name an issue's where
    as the scene id or the cue it concerns.
  TEXT

  CODE_PROMPT = SYSTEM_PROMPT.sub(EVIDENCE_NOTE, EVIDENCE_BAR).freeze

  # What an issue's fix would remove, as critic estimates: strict mode requires
  # the key, so "not applicable" is a null object or null counts.
  SAVING_KEYS = %w[lines files deps].freeze

  SCHEMA = {
    type: 'object', additionalProperties: false,
    required: %w[score summary issues product_notes thirty_second_test purpose_test],
    properties: {
      score: { type: 'number' },
      summary: { type: 'string' },
      issues: {
        type: 'array',
        items: {
          type: 'object', additionalProperties: false, required: %w[priority where problem fix saving evidence],
          properties: {
            priority: { type: 'string', enum: PRIORITIES },
            where: { type: 'string' }, problem: { type: 'string' }, fix: { type: 'string' },
            saving: {
              type: %w[object null], additionalProperties: false, required: SAVING_KEYS,
              properties: SAVING_KEYS.to_h { |k| [ k.to_sym, { type: %w[integer null] } ] }
            },
            evidence: {
              type: 'object', additionalProperties: false, required: %w[kind quote ref],
              properties: { kind: { type: 'string', enum: EVIDENCE_KINDS }, quote: { type: 'string' }, ref: { type: %w[string null] } }
            }
          }
        }
      },
      product_notes: {
        type: 'array',
        items: {
          type: 'object', additionalProperties: false, required: %w[where note],
          properties: { where: { type: 'string' }, note: { type: 'string' } }
        }
      },
      thirty_second_test: {
        type: 'object', additionalProperties: false, required: %w[verdict reason],
        properties: { verdict: { type: 'string', enum: VERDICTS }, reason: { type: 'string' } }
      },
      purpose_test: {
        type: 'array',
        items: {
          type: 'object', additionalProperties: false, required: %w[outcome verdict reason],
          properties: { outcome: { type: 'string' }, verdict: { type: 'string', enum: VERDICTS }, reason: { type: 'string' } }
        }
      }
    }
  }.freeze

  # The fidelity kind's review contract when none is given: the reader is the
  # app's own team, and the one outcome is that the prototype passes as the app.
  FIDELITY_AUDIENCE = "The production app's own team, who know its design system"
  FIDELITY_PURPOSE = 'Each prototype still reads as a screen of the production app it is paired with'

  class UsageError < StandardError; end
  class CeilingError < StandardError; end
  class RequestError < StandardError; end
  # The review contract (audience, purpose) did not resolve; a RequestError so a
  # caller that already skips a failed round skips this one with the same message.
  class ReviewError < RequestError; end
  # A text input matched the user's sensitive-terms list and was not allowed.
  class SensitiveError < StandardError; end

  module_function

  # The critic prompt: the evidence bar for a code review, the plain priority
  # rule for everything else. Its digest joins the cache key, so the two kinds
  # of round never share a cached answer.
  def system_prompt(evidence_checkable) = evidence_checkable ? CODE_PROMPT : SYSTEM_PROMPT

  def prompt_digest(evidence_checkable) = Digest::SHA256.hexdigest(system_prompt(evidence_checkable))[0, 16]

  # Where an issue sits: `where` (screen, scene, quoted phrase, paragraph), or
  # `screen`, the field earlier rounds and walkthrough response files carry.
  def location(item) = (item['where'] || item['screen']).to_s

  def mime_for(path) = MIME.fetch(File.extname(path).downcase) { raise UsageError, "unsupported image type: #{path}" }

  # Prior rounds from DIR: each round-N.json (the critic) with its optional
  # round-N.response.json (Claude's accept/rebut), ordered by N.
  def load_history(dir)
    return [] unless dir && File.directory?(dir)

    Dir.glob(File.join(dir, 'round-*.json')).filter_map do |path|
      n = File.basename(path)[/\Around-(\d+)\.json\z/, 1]
      next unless n

      response = File.join(dir, "round-#{n}.response.json")
      record = inputs_record(dir, n)
      { round: n.to_i, critic: JSON.parse(File.read(path)),
        response: File.file?(response) ? JSON.parse(File.read(response)) : nil, checkable: record['evidence_checkable'] == true,
        verified_blockers: record['verified_blockers'] }
    end.sort_by { |h| h[:round] }
  end

  # The review contract from its three sources, by key: a flag wins over the
  # storyboard's review object, which wins over change_config.design.roast.
  # Refuses (ReviewError) when audience or purpose resolves empty, or the kind is
  # unknown. A kind no source names stays nil and the critic applies none.
  def resolve_review(flags: {}, storyboard: nil, config: {})
    sources = [ flags, storyboard.is_a?(Hash) ? storyboard.transform_keys(&:to_s).transform_keys(&:to_sym) : {}, config ]
    pick = ->(key) { sources.map { |h| h[key] }.find { |v| !blank_review?(v) } }
    review = { kind: pick.call(:kind), audience: pick.call(:audience)&.to_s&.strip, purpose: Array(pick.call(:purpose)).map { |p| p.to_s.strip }.reject(&:empty?) }
    scope = pick.call(:scope)
    review[:scope] = scope_for(scope) if scope
    check_review!(review)
    review
  end

  # The canonical scope for a name (film for as_shipped); refuses an unknown one.
  # A review with no scope carries no :scope key, so its cache key is unchanged.
  def scope_for(name)
    SCOPES.fetch(name.to_s.strip) { raise ReviewError, "roast refused: scope must be one of #{SCOPES.keys.join(', ')}, got #{name.inspect}" }
  end

  # The critic's issues, each with a stable id (R<round>-<priority>-<n>, n
  # counted per priority in order) and a top-level severity, keeping any id or
  # severity already present. Reads rounds logged before either field existed.
  def normalize_issues(issues, round, prefix: "R#{round}")
    counts = Hash.new(0)
    Array(issues).map do |issue|
      sev = issue['severity'] || issue['priority']
      n = counts[sev] += 1
      issue.merge('id' => issue['id'] || "#{prefix}-#{sev}-#{n}", 'severity' => sev)
    end
  end

  # The critic with normalized issues and a product_notes list (empty when absent).
  def normalize_critic(critic, round, prefix: "R#{round}")
    critic.merge('issues' => normalize_issues(critic['issues'], round, prefix: prefix), 'product_notes' => Array(critic['product_notes']))
  end

  # A response.json scaffold for one round: one entry per issue with its id,
  # severity, where, the problem and a one-line summary, and an empty verdict
  # (accept with a change, or rebut with a reason) for the author to fill in.
  # It matches the RoastResponse row shape the plan validator checks. Product notes are not issues.
  def response_scaffold(critic, round, prefix: "R#{round}")
    entries = normalize_issues(critic['issues'], round, prefix: prefix).map do |i|
      { 'id' => i['id'], 'severity' => i['severity'], 'where' => location(i), 'summary' => summary_of(i['problem']),
        'problem' => i['problem'].to_s, 'verdict' => '', 'change' => '', 'reason' => '' }
    end
    { 'round' => round, 'responses' => entries }
  end

  def summary_of(text, limit: 140)
    line = text.to_s.strip.split(/(?<=[.!?])\s/).first.to_s
    line.size > limit ? "#{line[0, limit - 1].rstrip}~" : line
  end

  # One --pair value as [prototype, reference] paths.
  def parse_pair(value)
    proto, ref = value.to_s.split('=', 2)
    raise UsageError, "--pair needs PROTO.png=REF.png, got #{value.inspect}" if proto.to_s.empty? || ref.to_s.empty?

    [ proto, ref ]
  end

  # The pairing text the fidelity critic reads in the brief, by file name.
  def pair_note(pairs)
    lines = pairs.each_with_index.map { |(p, r), i| "#{i + 1}. prototype #{File.basename(p)} against reference #{File.basename(r)}" }
    "Fidelity pairs, each a prototype still followed by its reference still:\n#{lines.join("\n")}"
  end

  def blank_review?(value) = value.nil? || value.to_s.strip.empty? || (value.respond_to?(:empty?) && value.empty?)

  def check_review!(review)
    raise ReviewError, "roast refused: no audience (set --audience, storyboard review.audience, or change_config.design.roast.audience)" unless review[:audience]
    raise ReviewError, "roast refused: no purpose (set --purpose, or storyboard review.purpose as a list of outcomes)" if review[:purpose].empty?
    return if review[:kind].nil? || KINDS.include?(review[:kind])

    raise ReviewError, "roast refused: kind must be one of #{KINDS.join(', ')}, got #{review[:kind].inspect}"
  end

  def review_text(review)
    return nil unless review

    outcomes = review[:purpose].each_with_index.map { |p, i| "#{i + 1}. #{p}" }
    [ "Review contract:", "Kind: #{review[:kind] || '(not declared; apply no kind-specific requirement)'}",
     "Audience: #{review[:audience]}", "Purpose outcomes a viewer must be able to state afterward:", *outcomes,
     *(review[:scope] == 'film' ? [ FILM_SCOPE ] : []) ].join("\n")
  end

  def next_round(dir)
    (load_history(dir).map { |h| h[:round] }.max || 0) + 1
  end

  # `transcript` is optional narration and caption text the critic reads next to
  # the frames; it joins the key only when present, so frame-only keys are stable.
  # `prompt` is the SYSTEM_PROMPT digest: a prompt change (such as the one that
  # added the evidence field) re-runs every cached round instead of replaying
  # an answer written under the old contract.
  def request_key(brief:, shots:, history:, round:, texts: [], transcript: nil, review: nil, lenses: [], model: MODEL, effort: DEFAULT_EFFORT, backend: 'api', pinned: false,
                  evidence_checkable: false)
    WalkthroughCache.key({ model: model, brief: brief, round: round, history: history, prompt: prompt_digest(evidence_checkable),
                           shots: shots.map { |s| Digest::SHA256.file(s).hexdigest } }
                           .merge(texts.empty? ? {} : { texts: texts.map { |t| Digest::SHA256.file(t).hexdigest } })
                           .merge(transcript ? { transcript: transcript } : {}).merge(review ? { review: review } : {})
                           .merge(lenses.empty? ? {} : { lenses: lenses.map { |l| [ l.name, Digest::SHA256.hexdigest(l.body) ] } })
                           .merge(effort_key(effort)).merge(backend_key(backend)).merge(pinned ? { pinned: true } : {}))
  end

  # Only a non-API backend joins the key, so cached API answers keep their key
  # and a subscription answer is never served as an API one.
  def backend_key(backend) = backend.to_s == 'api' ? {} : { backend: backend.to_s }

  BACKENDS = %w[auto codex api].freeze

  # Flag beats CF_ROAST_BACKEND; unset means auto: codex first, the API as the
  # fallback when codex is unavailable.
  def backend_for(flag: nil, env: ENV)
    pick = [ flag, env['CF_ROAST_BACKEND'] ].find { |v| !v.to_s.strip.empty? }.to_s.strip
    return 'auto' if pick.empty?
    raise UsageError, "unknown backend #{pick.inspect}; use one of #{BACKENDS.join(', ')}" unless BACKENDS.include?(pick)

    pick
  end

  # The effort field a cache key carries: none at medium (Decision: keys cached
  # before effort existed were implicitly medium and must not change).
  def effort_key(effort) = effort.to_s == DEFAULT_EFFORT ? {} : { effort: effort.to_s }

  # An alias names its full model ID; anything else (a full ID, nil) passes through.
  def resolve_model(name) = name.nil? ? nil : ALIASES.fetch(name.to_s.strip, name.to_s.strip)

  # Kinds a text-only critic reads: writing, diff, code, arch, infra. They default
  # to Terra; screenshots (no kind), walkthrough kinds, and video stay on Sol.
  TERRA_KINDS = %w[email doc pr post diff code arch infra].freeze

  # The default model for a review kind: Terra for text kinds, Sol otherwise.
  def default_model(kind = nil) = TERRA_KINDS.include?(kind.to_s) ? ALIASES['terra'] : DEFAULT_MODEL

  # The one model resolution chain: flag, CF_ROAST_MODEL, repo config, then Sol
  # when any screenshot is given, else the per-kind default.
  # Blank values count as unset.
  def model_for(kind: nil, flag: nil, config: nil, env: ENV, shots: false)
    pick = [ flag, env['CF_ROAST_MODEL'], config ].find { |v| !v.to_s.strip.empty? }
    resolve_model(pick || (shots ? DEFAULT_MODEL : default_model(kind)))
  end

  # Raises UsageError for an unknown level, or none on a Sol model.
  def check_effort!(effort, model)
    raise UsageError, "unknown effort #{effort.inspect}; use one of #{EFFORTS.join(', ')}" unless EFFORTS.include?(effort.to_s)
    raise UsageError, "effort none is not supported on #{model}; use low or higher" if effort.to_s == 'none' && model.to_s.start_with?(ALIASES['sol'])

    effort.to_s
  end

  # [rates, known]: the model's per-million rates, or Sol's when it has none.
  def price_for(model)
    return [ PRICES[model], true ] if PRICES.key?(model)

    [ PRICES.values.max_by { |r| r[:output] }, false ]
  end

  def fallback_model
    PRICES.max_by { |_, r| r[:output] }.first
  end

  # USD for input tokens plus a full output cap at the model's rates.
  def priced_usd(model, input, output)
    rates, known = price_for(model)
    long = input > LONG_CONTEXT_TOKENS
    usd = ((input * rates[:input] * (long ? 2 : 1)) + (output * rates[:output] * (long ? 1.5 : 1))) / 1_000_000.0
    { usd: usd.round(2), tokens: input, model: model, unknown_price: !known }
  end

  def price_warning(est)
    est[:unknown_price] ? "warning: no price for #{est[:model]}, estimating at #{fallback_model} rates" : nil
  end

  def estimate(brief:, shots:, history:, texts: [], transcript: nil, review: nil, lenses: [], model: MODEL, max_output: MAX_OUTPUT_TOKENS)
    chars = lenses.sum { |l| l.name.size + l.body.size } + SYSTEM_PROMPT.size + texts.sum { |t| File.size(t) } + brief.size + JSON.generate(history).size + transcript.to_s.size + review_text(review).to_s.size
    priced_usd(model || MODEL, (chars / 4) + (shots.size * IMAGE_TOKENS), max_output)
  end

  def user_text(brief, history, round, shots, texts: [], transcript: nil, review: nil, lenses: [])
    past = history.map do |h|
      "Round #{h[:round]} critic:\n#{JSON.pretty_generate(h[:critic])}\n" \
        "Round #{h[:round]} author response:\n#{h[:response] ? JSON.pretty_generate(h[:response]) : '(none recorded)'}"
    end
    [ "Round #{round}.", review_text(review), lens_text(lenses), "Brief:\n#{brief}",
     (shots.empty? ? nil : "Screens, in order: #{shots.map { |s| File.basename(s) }.join(', ')}"),
     *texts.each_with_index.map { |t, i| "Text under review (#{i + 1} of #{texts.size}, #{File.basename(t)}):\n#{File.read(t).strip}" },
     (transcript ? "Narration transcript and captions:\n#{transcript}" : nil),
     (past.empty? ? 'No earlier rounds.' : "Earlier rounds:\n#{past.join("\n\n")}") ].compact.join("\n\n")
  end

  def lens_text(lenses)
    return nil if lenses.empty?

    "Lenses:\n#{lenses.map { |l| "Lens #{l.name}:\n#{l.body}" }.join("\n\n")}"
  end

  # The pure request description: the URL and the JSON body, no auth or cache key.
  def build_request(brief:, shots:, history:, round:, texts: [], transcript: nil, review: nil, lenses: [], model: MODEL, effort: DEFAULT_EFFORT, evidence_checkable: false)
    images = shots.map do |s|
      { type: 'input_image', image_url: "data:#{mime_for(s)};base64,#{Base64.strict_encode64(File.binread(s))}" }
    end
    text = { type: 'input_text', text: user_text(brief, history, round, shots, texts: texts, transcript: transcript, review: review, lenses: lenses) }
    { url: RESPONSES_URL,
      body: { model: model, max_output_tokens: MAX_OUTPUT_TOKENS, reasoning: { effort: effort },
              input: [ { role: 'system', content: system_prompt(evidence_checkable) }, { role: 'user', content: [ text, *images ] } ],
              text: { format: { type: 'json_schema', name: 'roast', strict: true, schema: SCHEMA } } } }
  end

  # A non-2xx answer raises a named CfProviderError::Failure (scrubbed, with a
  # next step); rate_limited is retried a bounded number of times.
  def post(request, http, sleeper: nil, key_cwd: Dir.pwd)
    uri = URI(request[:url])
    key = WalkthroughEnv.openai_key!(cwd: key_cwd)
    req = Net::HTTP::Post.new(uri)
    req['Authorization'] = "Bearer #{key}"
    req['Content-Type'] = 'application/json'
    req.body = JSON.generate(request[:body])
    CfProviderError.with_retry(sleeper: sleeper) do
      response = transport { (http || default_http(uri)).request(req) }
      failure = CfProviderError.from_response(provider: 'openai', response: response, key: key)
      raise failure if failure

      JSON.parse(response.body)
    end
  end

  # Network faults (timeouts, resets, TLS, DNS) surface as RequestError so
  # optional-roast callers can skip the critique instead of aborting.
  TRANSPORT_ERRORS = [ Timeout::Error, IOError, SystemCallError, SocketError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse ].freeze

  def transport
    yield
  rescue *TRANSPORT_ERRORS => e
    raise RequestError, "roast request failed: #{e.class}"
  end

  def default_http(uri)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = true
    http.read_timeout = 300
    http
  end

  # Pulls the model's JSON out of a Responses body and validates its shape. A
  # truncated, refused, incomplete, or unparseable answer is named, and its
  # scrubbed raw body is saved to raw (when given) so the cause can be read.
  def parse_critic(body, raw: nil)
    failure = answer_failure(body)
    raise RequestError, keep_raw(raw, body, failure) if failure

    text = output_text(body)
    raise RequestError, keep_raw(raw, body, 'roast response carried no output_text') unless text

    critic = begin
      JSON.parse(text)
    rescue JSON::ParserError
      raise RequestError, keep_raw(raw, body, 'roast response was not valid JSON')
    end
    validate_critic!(critic)
    critic
  end

  def answer_failure(body)
    refusal = refusal_text(body)
    return "roast critic refused: #{CfProviderError.scrub(refusal.strip[0, 300])}" if refusal
    return "roast response truncated at max_output_tokens (#{body['max_output_tokens'] || 'cap'})" if truncated?(body)
    return "roast response incomplete: #{body.dig('incomplete_details', 'reason') || 'no reason given'}" if body['status'] == 'incomplete'

    nil
  end

  def truncated?(body) = body.dig('incomplete_details', 'reason') == 'max_output_tokens'

  def refusal_text(body)
    Array(body['output']).flat_map { |item| Array(item['content']) }
                         .find { |c| c['type'] == 'refusal' }&.fetch('refusal', nil)
  end

  def raw_path(dir, round) = dir ? File.join(dir, "raw-#{round}.json") : nil

  # Writes the scrubbed raw body and returns the message naming where it went.
  def keep_raw(raw, body, message)
    return message unless raw

    FileUtils.mkdir_p(File.dirname(raw))
    File.write(raw, CfProviderError.scrub(JSON.pretty_generate(body)))
    "#{message}; raw response at #{raw}"
  end

  # One paid call, retried once at RETRY_OUTPUT_TOKENS when the answer stops at
  # the output cap. retry_usd prices the retry; it is printed before the call
  # and held to max_usd. A second truncation fails by name.
  def call_critic(request, http, raw:, out:, retry_usd:, max_usd: nil, key_cwd: Dir.pwd)
    body = post(request, http, key_cwd: key_cwd)
    if truncated?(body)
      keep_raw(raw, body, '')
      usd = retry_usd.call
      out.puts("roast: truncated at max_output_tokens (#{request[:body][:max_output_tokens]}), retrying once at #{RETRY_OUTPUT_TOKENS}: about $#{format('%.2f', usd)} more")
      raise CeilingError, "the retry's $#{format('%.2f', usd)} would pass the $#{format('%.2f', max_usd)} ceiling" if max_usd && usd > max_usd + 1e-9

      body = post({ url: request[:url], body: request[:body].merge(max_output_tokens: RETRY_OUTPUT_TOKENS) }, http, key_cwd: key_cwd)
    end
    parse_critic(body, raw: raw)
  end

  def output_text(body)
    Array(body['output']).flat_map { |item| Array(item['content']) }
                         .find { |c| c['type'] == 'output_text' }&.fetch('text', nil)
  end

  def validate_critic!(critic)
    raise RequestError, 'roast score must be 0 to 10' unless critic['score'].is_a?(Numeric) && critic['score'].between?(0, 10)
    raise RequestError, 'roast issues must be a list' unless critic['issues'].is_a?(Array)
    raise RequestError, 'roast product_notes must be a list' unless critic['product_notes'].nil? || critic['product_notes'].is_a?(Array)

    bad = critic['issues'].find { |i| !PRIORITIES.include?(i['priority']) }
    raise RequestError, "roast issue has an unknown priority: #{bad['priority'].inspect}" if bad
    raise RequestError, 'roast issue has no where' if critic['issues'].any? { |i| location(i).strip.empty? }
    raise RequestError, 'roast issue saving is invalid' unless critic['issues'].all? { |i| valid_saving?(i['saving']) }
    raise RequestError, 'roast issue evidence is missing or invalid' unless critic['issues'].all? { |i| valid_evidence?(i['evidence']) }
    raise RequestError, 'roast thirty_second_test verdict is invalid' unless VERDICTS.include?(critic.dig('thirty_second_test', 'verdict'))
    raise RequestError, 'roast purpose_test must be a list' unless critic['purpose_test'].is_a?(Array)

    bad_outcome = critic['purpose_test'].find { |o| !o.is_a?(Hash) || !VERDICTS.include?(o['verdict']) }
    raise RequestError, 'roast purpose_test verdict is invalid' if bad_outcome
  end

  # nil (or absent, as in rounds logged before the field existed) or an object
  # of exactly lines, files, deps, each a non-negative integer or null.
  def valid_saving?(saving)
    return true if saving.nil?
    return false unless saving.is_a?(Hash) && saving.keys.sort == SAVING_KEYS.sort

    saving.values.all? { |v| v.nil? || (v.is_a?(Integer) && v >= 0) }
  end

  # An object of exactly kind, quote, ref: a known kind, a string quote, and a
  # string or null ref. A fresh critic answer without it is malformed.
  def valid_evidence?(evidence)
    evidence.is_a?(Hash) && evidence.keys.sort == %w[kind quote ref] && EVIDENCE_KINDS.include?(evidence['kind']) &&
      evidence['quote'].is_a?(String) && (evidence['ref'].nil? || evidence['ref'].is_a?(String))
  end

  # The markdown line for an issue's estimated saving, or nil when it has none.
  def saving_line(issue)
    parts = SAVING_KEYS.filter_map { |k| (n = issue.dig('saving', k)) && "~#{n} #{k}" }
    "  Saving: #{parts.join(', ')} (estimate)" unless parts.empty?
  end

  # Returns the cached critic JSON, making the paid call only on a miss.
  # Oversized shots are fitted into a temp copy just for the request; the key
  # hashes the originals, so a fit never changes what is cached.
  #
  # backend: api calls the API; codex runs the Codex CLI and every failure is
  # fatal; auto tries codex and falls back to the API only on a RoastCodex::
  # Unavailable (the API path then enforces max_usd and the key checks). pin
  # ({ model:, effort: } booleans) says which values the user chose, so the
  # codex tier table never overrides them. info, when given, receives the
  # backend that answered and any subscription_tokens.
  def critique(brief:, shots:, history:, round:, cache_root:, texts: [], transcript: nil, review: nil, lenses: [], http: nil, model: MODEL, effort: DEFAULT_EFFORT,
               allow_sensitive: false, raw_dir: nil, out: $stdout, docker: RoastImageFit::DEFAULT_DOCKER, max_usd: nil,
               backend: 'api', pin: {}, codex_runner: nil, env: ENV, info: nil, probed: false, key_cwd: Dir.pwd, project: nil, evidence_checkable: false)
    check_sensitive!(brief: brief, texts: texts, transcript: transcript, review: review, lenses: lenses, history: history, allow: allow_sensitive,
                     project: project)
    inputs = { brief: brief, shots: shots, history: history, round: round, texts: texts, transcript: transcript, review: review, lenses: lenses,
               model: model, effort: effort, evidence_checkable: evidence_checkable }
    run = { cache_root: cache_root, http: http, raw_dir: raw_dir, out: out, docker: docker, max_usd: max_usd, key_cwd: key_cwd }
    return api_critique(inputs, run, info) if backend == 'api'

    codex = { pin: pin, runner: codex_runner, env: env, probed: probed }
    begin
      codex_critique(inputs, run, info, **codex)
    rescue RoastCodex::Unavailable => e
      raise if backend == 'codex'

      out.puts("roast: codex unavailable (#{e.reason}), falling back to API")
      enforce_ceiling!(inputs, run)
      api_critique(inputs, run, info)
    end
  end

  def api_critique(inputs, run, info)
    key = request_key(**inputs)
    path = WalkthroughCache.fetch(*cache_args(run[:cache_root], key)) do |tmp|
      Dir.mktmpdir('roast-fit') do |fit_dir|
        sent = RoastImageFit.fit_all(inputs[:shots], tmp_dir: fit_dir, out: run[:out], docker: run[:docker])
        request = build_request(**inputs, shots: sent)
        retry_usd = -> { estimate(**inputs.slice(:brief, :shots, :history, :texts, :transcript, :review, :lenses, :model), max_output: RETRY_OUTPUT_TOKENS)[:usd] }
        critic = call_critic(request, run[:http], raw: raw_path(run[:raw_dir], inputs[:round]), out: run[:out], retry_usd: retry_usd, max_usd: run[:max_usd], key_cwd: run[:key_cwd])
        File.write(tmp, JSON.generate(critic))
      end
    end
    info&.merge!(backend: 'api')
    JSON.parse(File.read(path))
  end

  # The API fallback is the only paid path under auto, so it answers to the
  # same ceiling the API backend does, checked before any call.
  def enforce_ceiling!(inputs, run)
    return unless run[:max_usd]

    usd = cached?(run[:cache_root], **inputs) ? 0.0 : estimate(**inputs.slice(:brief, :shots, :history, :texts, :transcript, :review, :lenses, :model))[:usd]
    run[:out].puts("roast estimate: API fallback, about $#{format('%.2f', usd)} to spend")
    raise CeilingError, "$#{format('%.2f', usd)} would pass the $#{format('%.2f', run[:max_usd])} ceiling" if usd > run[:max_usd] + 1e-9
  end

  # The inputs a codex round is keyed and run under: the tier's effort unless
  # the user gave one (clamped onto codex's scale). The model stays the roast
  # name; the live model is picked at call time, so the key also records
  # whether the name was passed through as pinned or mapped from a tier.
  def codex_inputs(inputs, pin: {})
    model = inputs[:model] || MODEL
    tier = pin[:model] ? nil : RoastCodex.tier_for(model)
    effort = pin[:effort] || tier.nil? ? RoastCodex.clamp_effort(inputs[:effort] || DEFAULT_EFFORT) : RoastCodex::TIERS.dig(tier, :effort)
    inputs.merge(model: model, effort: effort, pinned: tier.nil?)
  end

  # 'codex' when a codex round will run (a cached answer, or a usable login),
  # else 'api'. Forced codex raises RoastCodex::Unavailable instead of falling
  # back; a probe error raises Failed either way.
  def route(requested, inputs:, cache_root:, pin: {}, runner: nil, env: ENV, out: $stdout)
    return 'api' if requested == 'api'
    return 'codex' if cached?(cache_root, **codex_inputs(inputs, pin: pin), backend: 'codex')

    RoastCodex.ensure_available!(**codex_opts(runner, env))
    'codex'
  rescue RoastCodex::Unavailable => e
    raise if requested == 'codex'

    out.puts("roast: codex unavailable (#{e.reason}), falling back to API")
    'api'
  end

  def codex_opts(runner, env)
    runner ? { runner: runner, env: env } : { env: env }
  end

  # One round through the Codex CLI under the subscription, cached under the
  # codex key. Raises RoastCodex errors; the caller decides on fallback.
  def codex_critique(inputs, run, info, pin:, runner:, env:, probed:)
    ci = codex_inputs(inputs, pin: pin)
    out = run[:out]
    path = WalkthroughCache.fetch(*cache_args(run[:cache_root], request_key(**ci, backend: 'codex'))) do |tmp|
      opts = codex_opts(runner, env)
      RoastCodex.ensure_available!(**opts) unless probed
      candidates = codex_candidates(RoastCodex.live_models(**opts), ci[:model], pin, out)
      Dir.mktmpdir('roast-fit') do |fit_dir|
        sent = RoastImageFit.fit_all(ci[:shots], tmp_dir: fit_dir, out: out, docker: run[:docker])
        user = user_text(ci[:brief], ci[:history], ci[:round], ci[:shots], texts: ci[:texts], transcript: ci[:transcript], review: ci[:review], lenses: ci[:lenses])
        answer, used = codex_attempts(candidates, user, sent, ci, opts, out)
        tokens = answer.subscription_tokens
        out.puts("roast: codex answered with #{used}#{tokens ? ", #{tokens} subscription tokens" : ''}")
        info&.merge!(subscription_tokens: tokens)
        File.write(tmp, JSON.generate(answer.critic))
      end
    end
    info&.merge!(backend: 'codex')
    JSON.parse(File.read(path))
  end

  # The models to try, best first. A tier name maps to the strongest vision
  # model the live list offers, with up to EXTRA_MODEL_ATTEMPTS fallbacks for a
  # server-rejected one; a model the user pinned (or any non-tier name) goes
  # through as is.
  def codex_candidates(live, requested, pin, out)
    tier = pin[:model] ? nil : RoastCodex.tier_for(requested)
    return [ requested ] if tier.nil?
    raise RoastCodex::Unavailable.new(:no_vision_model) if live.empty?

    RoastCodex.unranked(live).each { |m| out.puts("roast: codex lists #{m}, not in CODEX_MODEL_RANK; update the table or pass --model") }
    RoastCodex.rank(live, tier: tier).first(1 + RoastCodex::EXTRA_MODEL_ATTEMPTS)
  end

  # A rejected model costs no quota, so the next candidate is tried; every
  # other outcome ends the round. [Answer, model], or Unavailable(:model_rejected).
  def codex_attempts(candidates, user, images, inputs, opts, out)
    rejected = nil
    candidates.each do |model|
      answer = RoastCodex.call(system: system_prompt(inputs[:evidence_checkable]), user: user, images: images, model: model, effort: inputs[:effort],
                               schema: SCHEMA, validate: method(:validate_critic!), **opts)
      return [ answer, model ]
    rescue RoastCodex::Rejected => e
      rejected = e
      out.puts("roast: codex rejected #{model}, trying the next model")
    end
    raise RoastCodex::Unavailable.new(:model_rejected, rejected&.message)
  end

  # Refuses before any paid call when the brief, text inputs, transcript, or the
  # rendered review text, or prior-round history matches the user's sensitive-terms list. Names only the
  # count, never a term. The list is the global one plus the project's (--project,
  # else the git toplevel of the cwd). Shared by Cli.critique and every direct caller.
  def check_sensitive!(brief:, texts: [], transcript: nil, review: nil, lenses: [], history: [], allow: false, project: nil)
    return if allow

    bodies = [ brief, *Array(texts).map { |f| File.read(f) }, transcript, review_text(review),
               *lenses.map { |l| "lens #{l.name}\n#{l.body}" },
               *SensitiveTerms.strings(history) ].compact
    hits = SensitiveTerms.matched(bodies, SensitiveTerms.load(project: project))
    return if hits.empty?

    raise SensitiveError, "roast refused: #{hits.size} sensitive term(s) matched in the brief, text inputs, transcript, review contract, lenses, or prior rounds; pass --allow-sensitive to send anyway"
  end

  # USD one round will cost: nothing when cached, else the token estimate.
  def round_usd(cache_root, backend: 'api', **inputs)
    return 0.0 if backend == 'codex'

    cached?(cache_root, **inputs) ? 0.0 : estimate(**inputs.slice(:brief, :shots, :history, :texts, :transcript, :review, :lenses, :model))[:usd]
  end

  def cached?(cache_root, **inputs)
    File.file?(WalkthroughCache.path(*cache_args(cache_root, request_key(**inputs))))
  end

  # The default cache root: the cf store keyed by project (the repo's real
  # path, dashed as the ctx and inbox stores key it), never inside the repo,
  # where untracked files trip format checks and block pushes.
  def default_cache(repo, home: Dir.home)
    File.join(home, '.claude', 'cf', 'roasts', File.realpath(repo).tr('/', '-'))
  end

  # Store subdirs the old in-repo default held, with the entries to move.
  LEGACY_SUBDIRS = { 'roasts' => '*.json', 'roast-video-frames' => '*' }.freeze

  # Moves what the old in-repo default (<repo>/.cache) held into cache_root:
  # critic JSON under roasts/ and the video frame dirs (content-addressed, each
  # with its .done marker) under roast-video-frames/, so a cached rerun stays
  # free and needs no Docker. An entry the store already holds wins. Drops the
  # emptied dirs. Returns the count of entries seen.
  def adopt_legacy_cache(repo, cache_root)
    legacy = File.join(repo, '.cache')
    moved = LEGACY_SUBDIRS.sum { |sub, glob| adopt_legacy_entries(File.join(legacy, sub), File.join(cache_root, sub), glob) }
    remove_if_empty(legacy)
    moved
  end

  def adopt_legacy_entries(src, dest, glob)
    entries = Dir.glob(File.join(src, glob))
    return 0 if entries.empty?

    FileUtils.mkdir_p(dest)
    entries.each do |e|
      target = File.join(dest, File.basename(e))
      File.exist?(target) ? FileUtils.rm_rf(e) : FileUtils.mv(e, target)
    end
    remove_if_empty(src)
    entries.size
  end
  private_class_method :adopt_legacy_entries

  # Drops an emptied legacy dir, never a symlink (a linked .cache stays put and
  # its external target is never touched).
  def remove_if_empty(dir)
    Dir.rmdir(dir) if !File.symlink?(dir) && Dir.exist?(dir) && Dir.empty?(dir)
  end
  private_class_method :remove_if_empty

  # The WalkthroughCache coordinates (root, kind, key, ext) of one cached critic.
  def cache_args(cache_root, key) = [ cache_root, :roasts, key, 'json' ]
  private_class_method :cache_args

  def render_markdown(critic, round)
    lines = [ "# Roast round #{round}", '', "Score (advisory): #{critic['score']}/10",
              "P2s: #{critic['issues'].count { |i| i['priority'] == 'P2' }} (ledger)", '', critic['summary'], '' ]
    PRIORITIES.each do |p|
      critic['issues'].select { |i| i['priority'] == p }.each do |i|
        lines << "- #{id_label(i)}#{p} (#{location(i)}): #{i['problem']}" << "  Fix: #{i['fix']}"
        saving = saving_line(i)
        lines << saving if saving
      end
    end
    notes = Array(critic['product_notes'])
    lines << '' << 'Product notes (not scored):' unless notes.empty?
    notes.each { |n| lines << "- (#{n['where']}): #{n['note']}" }
    t = critic['thirty_second_test']
    lines << '' << "Purpose test: #{t['verdict']}. #{t['reason']}"
    Array(critic['purpose_test']).each { |o| lines << "- #{o['verdict']}: #{o['outcome']} (#{o['reason']})" }
    lines << ''
    lines.join("\n")
  end

  # The issue's id and a space for a markdown line, or nothing when it has none.
  def id_label(issue) = issue['id'] ? "#{issue['id']} " : ''

  def write_round(dir, round, critic)
    critic = normalize_critic(critic, round)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "round-#{round}.json"), "#{JSON.pretty_generate(critic)}\n")
    File.write(File.join(dir, "round-#{round}.md"), render_markdown(critic, round))
  end

  # The issue's severity: `priority` first, then `severity`, so a round file
  # that lacks one of the two still classifies. nil when both are missing.
  def severity_of(issue) = issue['priority'] || issue['severity']

  REBUT_VERDICTS = %w[rebut rebutted].freeze

  # The response entries, from { "responses": [...] } or a bare list.
  def response_entries(response)
    list = response.is_a?(Hash) ? response['responses'] : response
    Array(list).select { |r| r.is_a?(Hash) }
  end

  def verdict_of(response) = (response['verdict'] || response['decision']).to_s.strip.downcase

  def rebut?(response) = REBUT_VERDICTS.include?(verdict_of(response))

  # A response carrying an id answers only the issue with that id. One without
  # (older files) names the issue by location plus its problem or summary text,
  # or, with neither, the issue at its own position.
  def rebutted?(issue, responses, index)
    responses.each_with_index.any? do |r, i|
      next r['id'] == issue['id'] && rebut?(r) if r['id']
      next false unless rebut?(r) && location(r) == location(issue)

      named = (r['problem'] || r['summary']).to_s.strip
      problem = issue['problem'].to_s
      named.empty? ? i == index : (problem.include?(named) || named.include?(problem.strip))
    end
  end

  # [issue, index] pairs of one history entry ({ round:, critic:, response: })
  # whose severity is in `priorities` and that its response file did not rebut.
  # A missing response file rebuts nothing.
  def standing(entry, priorities)
    responses = response_entries(entry[:response])
    normalize_issues(entry[:critic]['issues'], entry[:round]).each_with_index.select do |issue, i|
      priorities.include?(severity_of(issue)) && !rebutted?(issue, responses, i)
    end
  end
  private_class_method :standing

  # The round's open (not rebutted) P0 and P1 issues.
  def open_blockers(entry, priorities: BLOCKING) = standing(entry, priorities).map(&:first)

  def blocking_count(entry, reader) = evidence_split(entry, reader).first.size

  # The round's standing (not rebutted) P2s, each with its `index` in the round.
  # An issue with neither priority nor severity counts as a P2, with a warning.
  def standing_p2s(entry)
    responses = response_entries(entry[:response])
    normalize_issues(entry[:critic]['issues'], entry[:round]).each_with_index.filter_map do |issue, i|
      sev = severity_of(issue)
      warn "warning: round #{entry[:round]} issue #{issue['id']} has no priority or severity; treated as P2" if sev.nil?
      next unless (sev.nil? || sev == 'P2') && !rebutted?(issue, responses, i)

      issue.merge('index' => i)
    end
  end

  # chronological history entries: true once the open P0+P1 count has not
  # dropped across NO_PROGRESS_WINDOW consecutive rounds. Earliest: round 3.
  # With a reader the count is of evidence-verified blockers, the same ones
  # decide blocks on, so advisory findings never read as a stall.
  def no_progress?(history, reader: nil)
    counts = stall_counts(history, reader)
    return false if counts.size < NO_PROGRESS_WINDOW + 1

    a, b, c = counts.last(3)
    b >= a && c >= b
  end

  # The blocker count per round for stall detection: the newest round verified
  # live; each earlier round its verified_blockers recorded when it was
  # decided. An earlier round with no record (older runs) falls back to its raw
  # open P0/P1 count, the pre-bar count: it can only be higher, so it can make
  # a stall look likelier but never hides one.
  def stall_counts(history, reader)
    history.each_with_index.map do |h, i|
      i == history.size - 1 ? blocking_count(h, reader) : (h[:verified_blockers] || open_blockers(h).size)
    end
  end

  # The follow-up entries for the round's open P1s, each carrying the state the
  # local pass already stored in the round's response file (pending if none).
  def p1_followups(entry, blockers)
    raw = Array(entry[:critic]['issues'])
    open_ids = blockers.select { |i| severity_of(i) == 'P1' }.map { |i| i['id'] }
    stored = entry[:response].is_a?(Hash) ? Array(entry[:response]['followups']) : []
    normalize_issues(raw, entry[:round]).each_with_index.filter_map do |issue, i|
      next unless open_ids.include?(issue['id'])

      followup = RoastFollowups.entry_for(entry[:round], i, raw[i])
      state = stored.find { |s| s['id'] == followup['id'] }
      state ? followup.merge(state.slice(*RoastFollowups::STATE_KEYS)) : followup
    end
  end

  # Round n's round-N.inputs.json, or {} when it kept none: evidence_checkable
  # (repo text only, written at critique time; see Cli.repo_text_only?) and
  # verified_blockers / verified_at (written when decide judged that round).
  def inputs_record(dir, round)
    path = inputs_path(dir, round)
    File.file?(path) ? JSON.parse(File.read(path)) : {}
  end

  # Records the round's verified blocker count and what it was verified
  # against, beside its inputs, so later stall checks never re-verify it
  # against a newer tree whose lines have moved.
  def record_verified(dir, round, count, at)
    path = inputs_path(dir, round)
    File.write(path, "#{JSON.pretty_generate(inputs_record(dir, round).merge('verified_blockers' => count, 'verified_at' => at))}\n")
  end

  # The single stop rule over the latest logged round, findings only; the score
  # never enters a condition. No open P0/P1 stops and passes. Otherwise it
  # continues until the cap or the no-progress stop. At that stop an open P0
  # blocks; open P1s alone set pending_p1 (blocking until the local follow-up
  # pass in skills/roast/SKILL.md resolves or escalates each), with `followups`.
  #
  # With a reader (path => file text at the reviewed ref, or nil), the evidence
  # bar applies: an open P0 or P1 blocks only when evidence_verified?; the rest
  # are advisory, returned as `advisory` follow-up entries. Without one (the
  # stills and fidelity loops review images, with no ref to read) every open
  # P0 and P1 counts.
  def decide(history, cap: DEFAULT_CAP, reader: nil)
    return stop_verdict(false, 'no rounds yet') if history.empty?

    last = history.last
    blockers, advisory = evidence_split(last, reader)
    p0 = blockers.count { |i| severity_of(i) == 'P0' }
    p1 = blockers.size - p0
    base = { p0_open: p0, p1_open: p1, p2_count: standing_p2s(last).size, score_advisory: last[:critic]['score'],
             round: last[:round], cap: cap, advisory: advisory }
    return base.merge(stop_verdict(true, 'no open P0/P1')) if blockers.empty?

    ending = stop_reason(history, cap, reader: reader)
    return base.merge(stop_verdict(false, "open P0 #{p0}, P1 #{p1}")) unless ending
    return base.merge(stop_verdict(true, "#{ending}; open P0 blocks", blocking: true)) if p0.positive?

    followups = p1_followups(last, blockers)
    if followups.none? { |f| RoastFollowups::UNSETTLED.include?(f['outcome']) }
      return base.merge(stop_verdict(true, "#{ending}; open P1 follow-ups settled", followups: followups))
    end

    base.merge(stop_verdict(true, "#{ending}; open P1 needs the local follow-up pass", blocking: true, followups: followups),
               pending_p1: true)
  end

  # [blocking issues, advisory follow-up entries] for the round's open P0/P1s.
  # A test citation verifies only from the response row carrying the issue's
  # own id; a row at the same position or with no id never vouches for it.
  def evidence_split(entry, reader)
    open = standing(entry, BLOCKING)
    return [ open.map(&:first), [] ] unless reader && entry[:checkable]

    responses = response_entries(entry[:response])
    verified, unverified = open.partition { |issue, _| evidence_verified?(issue, responses.find { |r| r['id'] == issue['id'] }, reader) }
    raw = Array(entry[:critic]['issues'])
    [ verified.map(&:first), unverified.map { |issue, i| RoastFollowups.advisory_entry(entry[:round], i, raw[i], severity_of(issue)) } ]
  end

  # Whether an issue's evidence holds at the reviewed ref. test: the author ran
  # the cited test with scripts/fail_before_fix.rb and its response row says
  # `reproduced: true`. policy: the quote is in the cited file verbatim.
  # invariant: the quote starts at the cited line (invariant_at?). none, an
  # empty quote, or a quote not found: false.
  def evidence_verified?(issue, row, reader)
    ev = issue['evidence']
    return false unless ev.is_a?(Hash) && !ev['quote'].to_s.strip.empty?

    case ev['kind']
    when 'test' then row.is_a?(Hash) && row['reproduced'] == true
    when 'policy' then reader.call(ev['ref'].to_s.split(':').first.to_s).to_s.include?(ev['quote'])
    when 'invariant' then invariant_at?(ev, reader)
    else false
    end
  end

  # The quote's lines (stripped, blank lines trimmed at both ends) equal the
  # file's lines from the cited line onward, line by line.
  def invariant_at?(evidence, reader)
    path, line = evidence['ref'].to_s.split(':', 2)
    return false unless line.to_s.match?(/\A[1-9]\d*\z/)

    quote = evidence['quote'].lines.map(&:strip).drop_while(&:empty?).reverse.drop_while(&:empty?).reverse
    file = reader.call(path.to_s).to_s.lines.map(&:strip)
    !quote.empty? && file[line.to_i - 1, quote.size] == quote
  end

  # A path the reader may look up: relative, non-empty, no `..` segment, and
  # not starting with `:` or `-` (which git would read as a ref or option).
  def evidence_path?(path)
    path = path.to_s
    !path.strip.empty? && !path.match?(%r{\A[/:-]}) && !path.split(%r{[/\\]}).include?('..')
  end

  # Reads a repo file for the evidence bar: at `ref` through git show, or from
  # the working tree. nil for a path evidence_path? rejects, a path outside the
  # repo, or a file that does not exist there. A ref is resolved to a commit
  # sha once, up front; one that does not resolve raises UsageError.
  def evidence_reader(repo, ref: nil)
    root = File.expand_path(repo)
    sha = ref && resolve_commit(root, ref)
    lambda do |path|
      next nil unless evidence_path?(path)

      if sha
        text, status = Open3.capture2('git', '-C', root, 'show', "#{sha}:#{path}", err: File::NULL)
        next status.success? ? text : nil
      end
      full = File.expand_path(path, root)
      PathCanon.strictly_within?(full, root) && File.file?(full) ? File.read(full) : nil
    end
  end

  def resolve_commit(root, ref)
    out, status = Open3.capture2('git', '-C', root, 'rev-parse', '--verify', '--quiet', '--end-of-options', "#{ref}^{commit}", err: File::NULL)
    raise UsageError, "decide --ref #{ref.inspect} does not resolve to a commit in #{root}" unless status.success? && out.strip.match?(/\A\h{40,64}\z/)

    out.strip
  end

  # Why the loop must stop though findings are open, or nil to continue.
  def stop_reason(history, cap, reader: nil)
    return "round cap #{cap} reached" if history.last[:round] >= cap
    return unless no_progress?(history, reader: reader)

    counts = stall_counts(history, reader).last(3)
    "no progress: open P0/P1 #{counts.join(', ')} over rounds #{history.last[:round] - 2}-#{history.last[:round]}"
  end

  # A stall is the no-progress stop: two consecutive rounds with no drop in the
  # open P0+P1 count. Paid rounds end there for good; the session hands the
  # artifact and open findings to a background adversarial review agent.
  def stalled?(history, reader: nil)
    !history.empty? && blocking_count(history.last, reader).positive? && no_progress?(history, reader: reader)
  end

  def handoff_path(dir) = File.join(dir.to_s, HANDOFF_FILE)
  def resume_path(dir) = File.join(dir.to_s, RESUME_FILE)

  # The rounds a stall is judged on: after a human resume, only the round it
  # was given at and later, so a new stall needs new flat rounds.
  def since_resume(history, dir)
    path = resume_path(dir)
    return history unless File.exist?(path)

    from = JSON.parse(File.read(path))['resumed_at_round'].to_i
    history.select { |h| h[:round] >= from }
  end

  # A directory's stall history: its stills and video rounds as separate
  # entries, ordered by round, stills before video on the same number (as
  # RoastVideo.load_history merges them). The stall state is per directory, so
  # every mode reads this one list.
  def stall_history(dir)
    require_relative 'roast_video'
    RoastVideo.load_history(dir)
  end

  # The human reset: records the latest round, then clears the handoff.
  def resume!(dir, reason:)
    history = stall_history(dir)
    raise UsageError, "no rounds in #{dir}" if history.empty?
    raise UsageError, 'resume needs --reason' if reason.to_s.strip.empty?

    record = { 'resumed_at_round' => history.last[:round], 'reason' => reason.to_s.strip, 'at' => Time.now.utc.iso8601 }
    File.write(resume_path(dir), "#{JSON.pretty_generate(record)}\n")
    FileUtils.rm_f(handoff_path(dir))
    record
  end

  # Each round's artifact paths, kept beside its round file so a handoff written
  # by decide (which never sees the artifact) can name it.
  def inputs_path(dir, round, kind: nil) = File.join(dir.to_s, "round-#{round}#{".#{kind}" if kind}.inputs.json")

  # evidence_checkable records whether the round reviewed repo text and
  # nothing else; only such a round is held to the evidence bar.
  def write_inputs(dir, round, artifact, kind: nil, evidence_checkable: false)
    FileUtils.mkdir_p(dir)
    record = { 'artifact' => artifact.map(&:to_s), 'evidence_checkable' => evidence_checkable }
    File.write(inputs_path(dir, round, kind: kind), "#{JSON.pretty_generate(record)}\n")
  end

  # The newest round's recorded artifact paths, or [] when none were kept.
  def latest_artifact(dir)
    path = Dir.glob(File.join(dir.to_s, 'round-*.inputs.json')).max_by { |f| [ f[/round-(\d+)/, 1].to_i, f.include?('.video.') ? 1 : 0 ] }
    path ? Array(JSON.parse(File.read(path))['artifact']) : []
  end

  def stall_handoff(history, dir:, artifact: [])
    artifact = latest_artifact(dir) if artifact.empty?
    last = history.last
    findings = open_blockers(last).map { |i| i.slice('id', 'priority', 'severity', 'where', 'screen', 'problem', 'fix').compact }
    { 'stalled_at_round' => last[:round], 'open_counts' => history.last(NO_PROGRESS_WINDOW + 1).map { |h| open_blockers(h).size },
      'rounds_dir' => dir.to_s, 'artifact' => artifact, 'open_findings' => findings,
      'next' => 'Launch a background adversarial review agent (run_in_background, no paid calls) with the current ' \
                'artifact and these open findings. Paid critic rounds do not resume.' }
  end

  # Writes the handoff once; a later write keeps the first stall's record.
  def write_handoff(history, dir:, artifact: [])
    path = handoff_path(dir)
    return JSON.parse(File.read(path)) if File.exist?(path)

    handoff = stall_handoff(history, dir: dir, artifact: artifact)
    FileUtils.mkdir_p(dir)
    File.write(path, "#{JSON.pretty_generate(handoff)}\n")
    handoff
  end

  def handoff_lines(handoff)
    [ "roast handoff: stalled at round #{handoff['stalled_at_round']} (open P0/P1 #{handoff['open_counts'].join(', ')}); no further paid round",
      "handoff: #{handoff['next']}",
      *handoff['open_findings'].map { |f| "open: #{f['id']} #{f['priority'] || f['severity']} #{f['problem']}" } ]
  end

  def stop_verdict(stop, reason, blocking: false, followups: [])
    { stop: stop, reason: reason, blocking: blocking, followups: followups }
  end

  # The last round's standing P2s as ledger lines (see RoastLedger).
  def p2_ledger_entries(entry, dir:, source: 'roast')
    responses = response_entries(entry[:response])
    standing_p2s(entry).map do |issue|
      verdict = responses.find { |r| r['id'] == issue['id'] }
      RoastLedger.line(entry[:round], issue, dir: dir, source: source, score: entry[:critic]['score'],
                                             verdict: verdict && verdict_of(verdict).then { |v| v.empty? ? nil : v })
    end
  end

  # Writes the P2 ledger beside the rounds in `dir`, upserted by id. Returns its path.
  def write_p2_ledger(history, dir:, source: 'roast')
    return if history.empty?

    RoastLedger.upsert(RoastLedger.path(dir), p2_ledger_entries(history.last, dir: dir, source: source))
  end

  # Run returns the exit code: 0 ok, 1 a named failure, 2 usage (as image.rb), 3 kind ambiguous.
  module Cli
    module_function

    TARGET_WARNING = 'warning: --target is ignored; roast gates on open P0/P1 findings, the score is advisory'

    def run(argv, out: $stdout, http: nil, docker: RoastImageFit::DEFAULT_DOCKER, codex_runner: nil)
      args = argv.dup
      if [ [ '--help' ], [ '-h' ] ].include?(args)
        require_relative 'roast_audio'
        out.puts(USAGE, RoastAudio::USAGE)
        return 0
      end
      if args.first == 'respond'
        args.shift
        return respond(parse_respond(args), out)
      end
      return 1 unless paid_round_allowed?(args, out)
      if args.include?('--video')
        return video(args, out, http)
      end
      if args.include?('--audio') || args.include?('--audio-regen') || (args.first == 'decide' && args.include?('--audio-batch'))
        require_relative 'roast_audio'
        return RoastAudio::Cli.run(args, out: out)
      end
      if args.first == 'decide'
        args.shift
        return decide(parse_decide(args), out)
      end
      if args.first == 'resume'
        args.shift
        return resume(parse_resume(args), out)
      end
      if args.first == 'infer'
        args.shift
        return infer(parse_infer(args), out)
      end
      if args.first == 'settings'
        args.shift
        return settings(parse_settings(args), out)
      end

      opts = parse(args)
      critique(opts, out, http, docker, codex_runner)
      0
    rescue UsageError, OptionParser::ParseError, RoastLens::UnknownLens => e
      out.puts("error: #{e.message}", USAGE)
      2
    rescue RoastKind::Ambiguous => e
      out.puts(e.message)
      3
    rescue WalkthroughEnv::NeedsEnrollment => e
      WalkthroughEnv.enroll(e, out: out)
    rescue CfProviderError::Failure => e
      WalkthroughEnv.key_error(e, out: out, cwd: opts&.dig(:key_cwd) || Dir.pwd)
    rescue RoastCodex::Error => e
      out.puts(e.message)
      1
    rescue CeilingError, SensitiveError, RequestError, RoastImageFit::FitError, WalkthroughEnv::MissingKeyError, SystemCallError, DesignConfig::Error => e
      out.puts("error: #{e.message}")
      1
    end

    # Film is API-only: a forced codex backend refuses by name. The flag is
    # consumed here because the video CLI does not know it.
    def video(args, out, http)
      flag = take_option(args, '--backend')
      backend = Roast.backend_for(flag: flag)
      if backend == 'codex'
        out.puts('roast: --video is API-only; --backend codex cannot film')
        return 1
      end
      out.puts('roast: --video is API-only, using API') if backend == 'auto'
      require_relative 'roast_video'
      RoastVideo::Cli.run(args, out: out, http: http)
    end

    # Removes `--name VALUE` or `--name=VALUE` from args and returns the value.
    def take_option(args, name)
      i = args.index { |a| a == name || a.start_with?("#{name}=") }
      return nil unless i

      arg = args.delete_at(i)
      arg.include?('=') ? arg.split('=', 2).last : args.delete_at(i)
    end

    # The change_config.design.roast keys a repo's CHANGE.md sets explicitly,
    # validated, as option keys. Only set keys apply, so a repo with no block
    # keeps this script's own defaults; a flag given on the command line wins.
    def configured(repo)
      path = File.join(repo.to_s, 'CHANGE.md')
      front = File.exist?(path) ? ChangeFrontmatter.parse_file(path) : {}
      block = front.is_a?(Hash) ? front.dig('change_config', 'design') : nil
      roast = DesignConfig.from_hash(block).roast
      set = (block.is_a?(Hash) && block['roast'].is_a?(Hash) ? block['roast'] : {}).keys
      { auto: roast.auto, cap: roast.rounds, max_usd: roast.max_usd, model: roast.model,
        kind: roast.kind, audience: roast.audience }
        .select { |k, _| set.include?(CONFIG_KEYS.fetch(k)) }.compact
    end

    CONFIG_KEYS = { auto: 'auto', cap: 'rounds', max_usd: 'max_usd', model: 'model', kind: 'kind', audience: 'audience' }.freeze

    def repo_arg(args)
      i = args.index('--repo')
      return Dir.pwd unless i

      args.delete_at(i)
      args.delete_at(i) || raise(UsageError, '--repo needs a directory')
    end

    def parse(args)
      repo = repo_arg(args)
      opts = { shots: [], texts: [], max_usd: DEFAULT_CEILING_USD, out_dir: DEFAULT_OUT_DIR, effort: DEFAULT_EFFORT, flags: { purpose: [] }, lens_names: [] }
             .merge(configured(repo).slice(:max_usd).merge(config_model: configured(repo)[:model], config_review: configured(repo).slice(:kind, :audience)))
      OptionParser.new do |o|
        o.on('--model NAME') { |v| opts[:model] = v }
        o.on('--effort LEVEL') { |v| opts[:effort] = v; opts[:effort_given] = true }
        o.on('--backend NAME') { |v| opts[:backend_flag] = v }
        o.on('--brief FILE') { |v| opts[:brief_file] = v }
        o.on('--shot IMG') { |v| opts[:shots] << v }
        o.on('--text FILE') { |v| opts[:texts] << v }
        o.on('--allow-sensitive') { opts[:allow_sensitive] = true }
        o.on('--history DIR') { |v| opts[:history] = v }
        o.on('--out-dir DIR') { |v| opts[:out_dir] = v }
        o.on('--round N', Integer) { |v| opts[:round] = v }
        o.on('--max-usd N', Float) { |v| opts[:max_usd] = v }
        o.on('--cache DIR') { |v| opts[:cache] = v }
        o.on('--transcript FILE') { |v| opts[:transcript_file] = v }
        o.on('--estimate-only') { opts[:estimate_only] = true }
        o.on('--storyboard FILE') { |v| opts[:storyboard_file] = v }
        o.on('--kind KIND') { |v| opts[:flags][:kind] = v }
        o.on('--audience TEXT') { |v| opts[:flags][:audience] = v }
        o.on('--purpose OUTCOME') { |v| opts[:flags][:purpose] << v }
        o.on('--scope SCOPE') { |v| opts[:flags][:scope] = v }
        o.on('--lens NAME') { |v| opts[:lens_names] << v }
        o.on('--pair PROTO=REF') { |v| (opts[:pairs] ||= []) << Roast.parse_pair(v) }
        KeyProject.add_option(o, opts)
      end.parse!(args)
      opts[:shots] += args
      opts[:backend] = Roast.backend_for(flag: opts[:backend_flag])
      opts[:pin] = { model: [ opts[:model], ENV.fetch('CF_ROAST_MODEL', nil), opts[:config_model] ].any? { |v| !v.to_s.strip.empty? }, effort: opts[:effort_given] == true }
      apply_pairs!(opts)
      raise UsageError, '--brief is required' unless opts[:brief_file]
      raise UsageError, 'give at least one --shot or --text' if opts[:shots].empty? && opts[:texts].empty?
      raise UsageError, "unknown effort #{opts[:effort].inspect}; use one of #{EFFORTS.join(', ')}" unless EFFORTS.include?(opts[:effort])

      opts.merge(repo: repo, lenses: RoastLens.resolve(opts[:lens_names]), cache: opts[:cache] || store_cache(repo))
    end

    def store_cache(repo)
      root = Roast.default_cache(repo)
      Roast.adopt_legacy_cache(repo, root)
      root
    end

    # --pair is the fidelity kind's input: each pair adds its prototype then
    # its reference still to the shots, the order the critic reads them in,
    # and the brief gains the pairing. It implies --kind fidelity, and the
    # kind needs at least one pair.
    def apply_pairs!(opts)
      pairs = opts[:pairs] || []
      opts[:flags][:kind] ||= 'fidelity' unless pairs.empty?
      raise UsageError, '--pair is only for --kind fidelity' if pairs.any? && opts[:flags][:kind] != 'fidelity'
      return unless opts[:flags][:kind] == 'fidelity'
      raise UsageError, '--kind fidelity needs at least one --pair PROTO.png=REF.png' if pairs.empty?

      opts[:shots] = pairs.flatten + opts[:shots]
      opts[:flags][:audience] ||= Roast::FIDELITY_AUDIENCE
      opts[:flags][:purpose] = [ Roast::FIDELITY_PURPOSE ] if opts[:flags][:purpose].empty?
    end

    def parse_infer(args)
      opts = { texts: [] }
      OptionParser.new do |o|
        o.on('--storyboard FILE') { |v| opts[:storyboard_file] = v }
        o.on('--text FILE') { |v| opts[:texts] << v }
      end.parse!(args)
      raise UsageError, 'give --storyboard or --text' unless opts[:storyboard_file] || opts[:texts].any?

      opts
    end

    # Prints the inferred kind and confidence (exit 0), or raises Ambiguous (exit 3).
    def infer(opts, out)
      [ opts[:storyboard_file], *opts[:texts] ].compact.each { |f| raise Errno::ENOENT, f unless File.file?(f) }
      suggest_lenses(opts[:texts], [], out)
      found = RoastKind.infer(storyboard: board_for(opts), texts: opts[:texts].map { |t| [ t, File.read(t) ] })
      out.puts("roast kind: #{found.kind} (confidence #{found.confidence}): #{found.reason}")
      0
    end

    # Prints rubric lenses the inputs' paths match, minus those applied; never applies one.
    # Runs before kind inference so an ambiguous kind (exit 3) still reports them.
    def suggest_lenses(texts, applied, out)
      return if texts.empty?

      names = RoastLens.suggest(texts.map { |t| [ t, File.read(t) ] }) - applied.map(&:name)
      out.puts("roast lenses suggested: #{names.join(', ')} (pass --lens)") unless names.empty?
    end

    def parse_resume(args)
      opts = { out_dir: DEFAULT_OUT_DIR }
      OptionParser.new do |o|
        o.on('--out-dir DIR') { |v| opts[:out_dir] = v }
        o.on('--reason TEXT') { |v| opts[:reason] = v }
      end.parse!(args)
      opts
    end

    def resume(opts, out)
      record = Roast.resume!(opts[:out_dir], reason: opts[:reason])
      out.puts("roast resumed at round #{record['resumed_at_round']}: paid rounds allowed until a new stall")
      0
    end

    def parse_decide(args)
      repo = repo_arg(args)
      opts = { out_dir: DEFAULT_OUT_DIR, cap: DEFAULT_CAP, repo: repo }.merge(configured(repo).slice(:cap))
      OptionParser.new do |o|
        o.on('--out-dir DIR') { |v| opts[:out_dir] = v }
        o.on('--ref REF') { |v| opts[:ref] = v }
        o.on('--target N', Float) { warn TARGET_WARNING }
        o.on('--cap N', Integer) { |v| opts[:cap] = v }
      end.parse!(args)
      opts
    end

    def parse_respond(args)
      opts = { out_dir: DEFAULT_OUT_DIR, video: false, force: false }
      OptionParser.new do |o|
        o.on('--out-dir DIR') { |v| opts[:out_dir] = v }
        o.on('--round N', Integer) { |v| opts[:round] = v }
        o.on('--video') { opts[:video] = true }
        o.on('--force') { opts[:force] = true }
        o.on('--accept-all') { opts[:accept_all] = true }
        o.on('--verdicts FILE') { |v| opts[:verdicts] = v }
      end.parse!(args)
      raise UsageError, "unexpected argument: #{args.first}" unless args.empty?
      raise UsageError, 'respond takes at most one of --accept-all or --verdicts FILE' if opts[:accept_all] && opts[:verdicts]
      raise UsageError, 'respond --accept-all and --verdicts need --round N' if (opts[:accept_all] || opts[:verdicts]) && !opts[:round]

      opts
    end

    # With --accept-all or --verdicts FILE: writes round-N.response.json from
    # round-N.json, every issue accepted with the critic's fix, or one verdict
    # per issue in order from a JSON array. Otherwise scaffolds
    # round-N.response.json (or round-N.video.response.json) from the round
    # file, the latest round by default, and never overwrites without --force.
    def respond(opts, out)
      return respond_verdicts(opts, out) if opts[:accept_all] || opts[:verdicts]

      ext = opts[:video] ? '.video' : ''
      round = opts[:round] || latest_round(opts[:out_dir], ext)
      raise UsageError, "no round-N#{ext}.json in #{opts[:out_dir]}" unless round

      src = File.join(opts[:out_dir], "round-#{round}#{ext}.json")
      raise Errno::ENOENT, src unless File.file?(src)

      dest = File.join(opts[:out_dir], "round-#{round}#{ext}.response.json")
      raise UsageError, "#{dest} exists; pass --force to overwrite" if File.exist?(dest) && !opts[:force]

      scaffold = Roast.response_scaffold(JSON.parse(File.read(src)), round, prefix: "R#{round}#{ext.empty? ? '' : 'V'}")
      File.write(dest, "#{JSON.pretty_generate(scaffold)}\n")
      out.puts("roast respond: #{dest} (#{scaffold['responses'].size} issue(s)); fill in each verdict (accept with a change, or rebut with a reason)")
      0
    end

    def respond_verdicts(opts, out)
      critic = JSON.parse(File.read(File.join(opts[:out_dir], "round-#{opts[:round]}.json")))
      verdicts = opts[:verdicts] && Array(JSON.parse(File.read(opts[:verdicts])))
      response = verdicts ? RoastResponse.build(critic, verdicts) : RoastResponse.accept_all(critic)
      # Rows are one per issue in order; each carries its issue's id, which is
      # what the evidence bar matches a `reproduced` test citation on.
      ids = Roast.normalize_issues(critic['issues'], opts[:round]).map { |issue| issue['id'] }
      response['responses'] = response['responses'].zip(ids).map { |row, id| { 'id' => id }.merge(row) }
      path = File.join(opts[:out_dir], "round-#{opts[:round]}.response.json")
      existing = File.file?(path) ? JSON.parse(File.read(path)) : {}
      merged = (existing.is_a?(Hash) ? existing : {}).merge('responses' => response['responses'])
      File.write(path, "#{JSON.pretty_generate(merged)}\n")
      out.puts("roast response: wrote #{path} (#{response['responses'].size} response(s))")
      0
    rescue RoastResponse::Invalid, JSON::ParserError => e
      out.puts("error: roast response refused: #{e.message.lines.first&.strip}")
      1
    end

    def latest_round(dir, ext)
      pattern = /\Around-(\d+)#{Regexp.escape(ext)}\.json\z/
      Dir.glob(File.join(dir.to_s, "round-*#{ext}.json")).filter_map { |p| File.basename(p)[pattern, 1]&.to_i }.max
    end

    def parse_settings(args)
      repo = repo_arg(args)
      raise UsageError, "unknown argument: #{args.first}" unless args.empty?

      cfg = configured(repo)
      model = Roast.model_for(kind: cfg[:kind], config: cfg[:model])
      { auto: true, cap: DEFAULT_CAP, max_usd: DEFAULT_CEILING_USD }.merge(cfg).merge(model: model)
    end

    # Prints the resolved settings; auto: false tells a loading skill (cf:design,
    # cf:prototype, cf:walkthrough) to skip the roast, as --no-roast does.
    def settings(opts, out)
      out.puts("roast settings: auto #{opts[:auto]}, rounds #{opts[:cap]}, " \
               "max_usd #{format('%.2f', opts[:max_usd])}, model #{opts[:model]}")
      0
    end

    def decide(opts, out)
      history = Roast.since_resume(Roast.load_history(opts[:out_dir]), opts[:out_dir])
      reader = Roast.evidence_reader(opts[:repo], ref: opts[:ref])
      d = Roast.decide(history, cap: opts[:cap], reader: reader)
      record_verified(opts, history.last, reader) unless history.empty?
      out.puts("roast decision: #{d[:stop] ? 'stop' : 'continue'}: #{d[:reason]}")
      record_advisory(opts[:out_dir], d[:advisory], out)
      out.puts("p2: #{d[:p2_count] || 0} logged to #{RoastLedger.path(opts[:out_dir])}")
      Roast.write_p2_ledger(history, dir: opts[:out_dir]) if d[:stop]
      out.puts("followups: #{d[:followups].empty? ? 'none' : d[:followups].map { |e| e['id'] }.join(', ')}")
      record_followups(opts[:out_dir], d, out)
      stall = Roast.since_resume(Roast.stall_history(opts[:out_dir]), opts[:out_dir])
      out.puts(*Roast.handoff_lines(Roast.write_handoff(stall, dir: opts[:out_dir]))) if Roast.stalled?(stall, reader: reader)
      0
    end

    # The newest round's verified count, stored beside it with the commit (or
    # the working tree) it was verified against.
    def record_verified(opts, last, reader)
      at = opts[:ref] ? Roast.resolve_commit(File.expand_path(opts[:repo]), opts[:ref]) : 'working tree'
      Roast.record_verified(opts[:out_dir], last[:round], Roast.blocking_count(last, reader), at)
    end

    # The open P1s of a stop, printed with their ids and upserted into the
    # latest round's response json (a rerun keeps outcomes already recorded).
    def record_followups(dir, decision, out)
      return if decision[:followups].empty?

      round = decision[:followups].first['id'][/\Ar(\d+)-/, 1]
      RoastFollowups.upsert(File.join(dir, "round-#{round}.response.json"), decision[:followups])
      out.puts(*decision[:followups].map { |e| RoastFollowups.line(e) })
    end

    # Open P0/P1s without verified evidence: advisory, upserted as follow-ups
    # in the latest round's response json and printed, never blocking.
    def record_advisory(dir, advisory, out)
      return if advisory.nil? || advisory.empty?

      round = advisory.first['id'][/\Ar(\d+)-/, 1]
      RoastFollowups.upsert(File.join(dir, "round-#{round}.response.json"), advisory)
      out.puts("advisory (no verified evidence): #{advisory.map { |e| "#{e['id']} #{e['priority']}" }.join(', ')}")
    end

    def critique(opts, out, http, docker, codex_runner = nil)
      [ opts[:brief_file], opts[:transcript_file], opts[:storyboard_file], *opts[:shots], *opts[:texts] ].compact.each { |f| raise Errno::ENOENT, f unless File.file?(f) }
      opts[:shots].each { |s| Roast.mime_for(s) }
      suggest_lenses(opts[:texts], opts[:lenses] || [], out)
      inputs = inputs_for(opts, out)
      Roast.check_sensitive!(**inputs.slice(:brief, :texts, :transcript, :review, :lenses, :history), allow: opts[:allow_sensitive], project: opts[:project])
      effective = Roast.route(opts[:backend], inputs: inputs, cache_root: opts[:cache], pin: opts[:pin], runner: codex_runner, out: out)
      if effective == 'codex'
        announce_codex(inputs, opts, out)
      else
        usd = announce(inputs, opts, out)
        raise CeilingError, "$#{format('%.2f', usd)} would pass the $#{format('%.2f', opts[:max_usd])} ceiling" if usd > opts[:max_usd] + 1e-9
      end
      return if opts[:estimate_only]

      opts[:key_cwd] = key_cwd_for(opts, inputs, effective)
      critic = Roast.critique(**inputs, cache_root: opts[:cache], http: http, key_cwd: opts[:key_cwd], project: opts[:project], allow_sensitive: opts[:allow_sensitive], raw_dir: opts[:out_dir], out: out,
                                        docker: docker, max_usd: opts[:max_usd], backend: effective == 'codex' ? opts[:backend] : 'api',
                                        pin: opts[:pin] || {}, codex_runner: codex_runner, probed: true)
      Roast.write_round(opts[:out_dir], inputs[:round], critic)
      Roast.write_inputs(opts[:out_dir], inputs[:round], [ *opts[:shots], *opts[:texts] ], evidence_checkable: inputs[:evidence_checkable])
      out.puts("roast: #{File.join(opts[:out_dir], "round-#{inputs[:round]}.json")} score #{critic['score']}/10")
    end

    # A code review: no image, and every text file inside the --repo checkout.
    # Screenshots, video, and documents from outside the repo keep the plain rule.
    def repo_text_only?(opts)
      opts[:shots].empty? && !opts[:texts].empty? && opts[:texts].all? { |t| PathCanon.within?(File.expand_path(t), opts[:repo]) }
    end

    SUBCOMMANDS = %w[decide resume infer settings respond].freeze

    # The one stall guard, at dispatch, for every paid round (stills, --video,
    # --audio, --audio-regen). No paid round after a stall and no automatic
    # resume: a handoff on record refuses until `roast.rb resume`.
    def paid_round_allowed?(args, out)
      return true if SUBCOMMANDS.include?(args.first)

      dir = stall_dir(args)
      history = Roast.since_resume(Roast.stall_history(dir), dir)
      # The same evidence bar decide applies, read from the working tree.
      reader = Roast.evidence_reader(peek_option(args, '--repo') || Dir.pwd)
      return true unless File.exist?(Roast.handoff_path(dir)) || Roast.stalled?(history, reader: reader)

      out.puts(*Roast.handoff_lines(Roast.write_handoff(history, dir: dir)))
      out.puts("error: roast stalled; handoff at #{Roast.handoff_path(dir)}")
      false
    end

    # The directory a paid call's rounds live in, per mode: --audio-regen DIR,
    # else --out-dir, else roast-audio for --audio and roast for stills and video.
    def stall_dir(args)
      regen = peek_option(args, '--audio-regen')
      return regen if regen

      peek_option(args, '--out-dir') || (args.include?('--audio') ? 'roast-audio' : DEFAULT_OUT_DIR)
    end

    # The value of `--name VALUE` or `--name=VALUE`, leaving args untouched.
    def peek_option(args, name)
      i = args.index { |a| a == name || a.start_with?("#{name}=") }
      return unless i

      args[i].include?('=') ? args[i].split('=', 2).last : args[i + 1]
    end

    # The directory the API key is looked up against. A cached round and a run
    # routed to codex make no paid call, so they need no project unless one was
    # named. If auto later falls back to the API in a scratchpad, the key lookup
    # fails loudly with the --project fix.
    def key_cwd_for(opts, inputs, effective)
      free = effective == 'codex' || Roast.cached?(opts[:cache], **inputs)
      free && !opts[:project] ? Dir.pwd : KeyProject.resolve(argv_project: opts[:project])
    end

    def inputs_for(opts, out)
      review = review_for(opts, out)
      model = Roast.model_for(kind: review[:kind], flag: opts[:model], config: opts[:config_model], shots: opts[:shots].any?)
      brief = File.read(opts[:brief_file]).strip
      brief = "#{brief}\n\n#{Roast.pair_note(opts[:pairs])}" if opts[:pairs]&.any?
      { brief: brief, shots: opts[:shots], texts: opts[:texts],
        history: Roast.load_history(opts[:history] || opts[:out_dir]),
        round: opts[:round] || Roast.next_round(opts[:out_dir]),
        transcript: opts[:transcript_file] && File.read(opts[:transcript_file]).strip, review: review,
        lenses: opts[:lenses] || [], model: model, effort: Roast.check_effort!(opts[:effort] || DEFAULT_EFFORT, model),
        evidence_checkable: repo_text_only?(opts) }
    end

    # The review contract; when no source names a kind, infers one from the
    # inputs and reports it, or raises RoastKind::Ambiguous (exit 3).
    def review_for(opts, out)
      board = board_for(opts) || {}
      review = Roast.resolve_review(flags: opts[:flags], storyboard: board['review'], config: opts[:config_review])
      return review if review[:kind]

      found = RoastKind.infer(storyboard: board.empty? ? nil : board, texts: opts[:texts].map { |t| [ t, File.read(t) ] })
      return review unless found

      out.puts("roast kind: #{found.kind} (inferred, confidence #{found.confidence}): #{found.reason}")
      review.merge(kind: found.kind)
    end

    def board_for(opts)
      opts[:storyboard_file] ? JSON.parse(File.read(opts[:storyboard_file])) : nil
    rescue JSON::ParserError
      raise UsageError, "#{opts[:storyboard_file]} is not valid JSON"
    end

    # Prints the estimate before any paid call and returns the USD it will cost.
    def announce(inputs, opts, out)
      usd = Roast.round_usd(opts[:cache], **inputs)
      est = Roast.estimate(**inputs.slice(:brief, :shots, :history, :texts, :transcript, :review, :lenses, :model))
      warning = Roast.price_warning(est)
      out.puts(warning) if warning && !usd.zero?
      call = usd.zero? ? '1 call (cached)' : estimate_line(inputs, est)
      out.puts("roast estimate: #{call}, $#{format('%.2f', usd)} to spend")
      usd
    end

    # A subscription round spends no USD, so the ceiling never binds.
    def announce_codex(inputs, opts, out)
      cached = Roast.cached?(opts[:cache], **Roast.codex_inputs(inputs, pin: opts[:pin] || {}), backend: 'codex')
      call = cached ? '1 call (cached)' : "1 call, #{inputs[:shots].size} image(s), #{inputs[:texts].size} text(s)#{lens_count(inputs)}"
      out.puts("roast estimate: #{call}, subscription (codex, #{codex_label(inputs[:model], opts)}), no USD")
    end

    def codex_label(model, opts)
      tier = opts.dig(:pin, :model) ? nil : RoastCodex.tier_for(model)
      tier ? "best #{tier}-tier vision model" : model
    end

    def lens_count(inputs)
      n = Array(inputs[:lenses]).size
      n.positive? ? ", #{n} lens(es)" : ''
    end

    def estimate_line(inputs, est)
      "1 call, #{inputs[:shots].size} image(s), #{inputs[:texts].size} text(s)#{lens_count(inputs)}, to #{est[:model]} at #{inputs[:effort]} effort, about #{est[:tokens]} tokens in, up to #{MAX_OUTPUT_TOKENS} out, about $#{format('%.2f', est[:usd])}"
    end
  end
end

exit(Roast::Cli.run(ARGV)) if __FILE__ == $PROGRAM_NAME
