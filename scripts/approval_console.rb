#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'open3'
require 'optparse'
require 'securerandom'
require 'uri'
require_relative 'approval_console/aws_operator'
require_relative 'approval_console/client'
require_relative 'approval_console/host_health'
require_relative 'approval_console/local_store'
require_relative 'approval_console/proof_check'
require_relative 'approval_console/recorder'
require_relative 'approval_console/remote'
require_relative 'approval_console/route'
require_relative 'approval_console/sync'
require_relative 'approval_console/totp'
require_relative 'change_approval_store'
require_relative 'change_autopilot'
require_relative 'change_override_store'
require_relative 'change_policy'
require_relative 'change_pr_facts'
require_relative 'cf_run_approved'
require_relative 'change_prod_autopilot_ref'
require_relative 'cf_project_identity'
require_relative 'cf_version_check'
require_relative 'ready_bar'
require_relative 'tap_ledger'

# The approval console CLI.
#
#   totp-enroll  generate this machine's seed and show it once on /dev/tty
#   totp-rotate  give one enrolled console a new code of its own, or finish an interrupted change
#   enroll       register this machine with a deployed console and pin it
#   request      ask the console for a carve-out, release, override, run-script, grant or autopilot approval
#   wait         resume waiting on a request made with --no-wait
#   record       wait for a request this machine made, then record its receipt
#   sync         upload offline terminal approvals for console receipts
#   verify       check the proofs recorded for a sha (read-only)
#   status       enrollment, every console, the console profile, the install version, fence, lockout, sync queue and host health
#   preflight    the checks `request --type autopilot` runs, one line each, read-only
#
# One machine can be enrolled on several consoles. Each verb uses one of the
# consoles the repo's authoritative approvers (or legacy approval_pins) list
# (--repo, default the cwd): the default (most recently enrolled) one when it
# is listed, else the only listed one enrolled here. With several, `request`,
# `sync`, `status` and `preflight` need --approver ID. A repo that lists none
# uses the default. wait and record use the console the request was sent to.
#   migrate      move a single-console enrollment into the per-console layout
#   unlock       refused: needs a passkey approval not offered yet
#   export-prod-pins  print this console's approver entry for the prod runner's credentials file
#
# `totp-enroll`, `totp-rotate`, `enroll`, `migrate`, `unlock` and `export-prod-pins` refuse without a real TTY and inside an
# agent harness. The others never print a secret, so agents may run them: an
# agent asks for an approval with `request`, and the human answers on the
# phone. As elsewhere in this repo the guards are friction, not a sandbox.
module ApprovalConsoleCli
  AGENT_ENV = %w[CLAUDECODE CLAUDE_CODE_ENTRYPOINT CODEX_SANDBOX OPENCODE PI_AGENT].freeze
  AGENT_PROCESS = /claude|codex|opencode|pi-agent/i
  ALT_ON = "\e[?1049h"
  ALT_OFF = "\e[?1049l"

  module_function

  # `io` carries the injectable collaborators the console verbs use: :client
  # (a Client or nil), :operator (an AwsOperator factory), :sleeper, :clock.
  def run(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr, env: ENV, store: nil, tty_open: method(:open_tty),
          parents: method(:parent_names), now: Time.now, io: {})
    store ||= ApprovalConsole::LocalStore.new
    ctx = Context.new(stdin: stdin, stdout: stdout, stderr: stderr, env: env, store: store, tty_open: tty_open,
                      parents: parents, io: io)
    case argv.first
    when 'totp-enroll' then totp_enroll(store, stdin, stderr, env, tty_open, parents)
    when 'totp-rotate' then Rotate.run(argv.drop(1), ctx)
    when 'enroll' then Enroll.run(argv.drop(1), ctx)
    when 'request' then request(argv.drop(1), ctx)
    when 'wait' then wait(argv.drop(1), ctx)
    when 'record' then record(argv.drop(1), ctx)
    when 'sync' then sync(argv.drop(1), ctx)
    when 'verify' then verify(argv.drop(1), ctx)
    when 'status' then status(argv.drop(1), ctx, now)
    when 'preflight' then preflight(argv.drop(1), ctx)
    when 'migrate' then migrate(ctx)
    when 'unlock' then unlock(store, stdin, stderr, env, parents)
    when 'export-prod-pins' then ProdPins.run(argv.drop(1), ctx)
    else usage(stderr)
    end
  rescue ApprovalConsole::OwnCode::Unreadable => e
    refuse(stderr, argv.first, e.message)
  end

  # `repo_pin` and `repo_authority` are what route! read for the repo, kept so
  # every later check uses that same read.
  Context = Struct.new(:stdin, :stdout, :stderr, :env, :store, :tty_open, :parents, :io, :repo_pin, :repo_authority, :repo_listed, keyword_init: true) do
    def client = io.key?(:client) ? io[:client] : ApprovalConsole::Client.for(store)
    def sleeper = io[:sleeper] || ->(seconds) { sleep(seconds) }
    def clock = io[:clock] || -> { Time.now }
    def authority = io.key?(:authority) ? io[:authority] : :default
  end

  # Binds ctx.store to the console a request was sent to, else to the one
  # Route picks from the approvers of the repo at `root`. Returns a refusal
  # when there is no such console, or it is not enrolled here.
  def route!(ctx, root, request_id: nil, authority: ctx.authority, approver: nil)
    rp = request_id && ctx.store.request_console(request_id)
    unless rp
      ctx.repo_authority = resolve_authority(root, authority)
      ctx.repo_listed = repo_listed(ctx.repo_authority)
      rp = ApprovalConsole::Route.rp_id(root, authority: ctx.repo_authority, approver: approver, local: ctx.store)
      ctx.repo_pin = rp
    end
    ctx.store = ctx.store.for_console(rp) if rp
    ctx.store.unenrolled_reason
  rescue ApprovalConsole::Route::Refused => e
    e.message
  end

  # The rpIds the repo's policy lists as approvers, [] when none or unreadable.
  def repo_listed(authority)
    authority.respond_to?(:policy) && authority.policy ? authority.policy.approvers.map(&:rp_id) : []
  rescue ChangePolicy::Unreadable, ChangePolicy::InvalidApprovers
    []
  end

  # The repo's authoritative policy, or nil when it cannot be read (the repo
  # then routes to the default console, as Route does).
  def resolve_authority(root, authority)
    authority == :default ? ApprovalConsole::Recorder.authority_for(root) : authority
  rescue ChangePolicy::Unreadable
    nil
  end

  # [routed rpId, listed rpIds, match]: the rpId the routed console's enrolled
  # record names, and the rpIds the repo lists. An empty list always matches.
  def console_profile(ctx)
    routed = ctx.store.console_config['rp_id']
    listed = ctx.repo_listed || []
    [ routed, listed, listed.empty? || listed.include?(routed) ]
  end

  # A tap on a console the repo does not list approves nothing: every gate
  # checks the receipt against the repo's approvers.
  def profile_refusal(ctx)
    routed, listed, match = console_profile(ctx)
    "this machine routes to #{routed || 'no console'}, the repo lists #{listed.join(', ')}; enroll or route the repo's console first" unless match
  end

  def repo_opt(args)
    root = Dir.pwd
    OptionParser.new { |o| o.on('--repo PATH') { |value| root = File.expand_path(value) } }.parse!(args)
    root
  end

  # Routes `status` and `sync`: { repo:, approver: } from their options.
  def route_opts(args)
    opts = { repo: Dir.pwd }
    OptionParser.new do |o|
      o.on('--repo PATH') { |value| opts[:repo] = File.expand_path(value) }
      o.on('--approver ID') { |value| opts[:approver] = value }
    end.parse(args)
    opts
  end

  def usage(stderr)
    stderr.puts 'usage: approval_console.rb totp-enroll | totp-rotate --console RPID --profile NAME --label NAME | enroll --url URL --profile NAME | ' \
                'request --type carve-out|release|override|run-script|grant|autopilot [--summary TEXT] [--expires 8h|ISO --scope a,b (grant, autopilot) [--release-tags skills,spec (autopilot with release)] | --renew AUTOPILOT_ID (autopilot)] [--script PATH --title TEXT [--account ID]] [--pr-url URL [--bind-patch]] [--tag TAG] ' \
                '[--reason TEXT] [--no-ready-check --reason TEXT (carve-out, release)] [--scope merge|tag] [--profile NAME] [--approver ID] [--sha SHA] [--no-wait] [-- argv...] | ' \
                'wait <request_id> [--repo PATH] | record <request_id> [--repo PATH] [--rerequest-once] | sync [--repo PATH] [--approver ID] | ' \
                'verify <sha> [--repo PATH] [--profile NAME] | status [--repo PATH] [--approver ID] | preflight --type autopilot --scope LIST [--repo PATH] [--approver ID] | migrate | unlock | ' \
                'export-prod-pins --approver ID [--rp-id RP_ID]'
    1
  end

  REQUEST_TYPES = %w[prod-op carve-out money release override run-script grant autopilot].freeze
  SUMMARY_TYPES = %w[prod-op carve-out money grant autopilot].freeze

  # Asks the console to approve one high-risk action, bound to this repo, its
  # HEAD and the exact argv or PR URL. Prints the verified proof as one line of
  # JSON on stdout and exits 0 only when the console approved it.
  # Exit codes of `request`, `wait` and `record`: 0 approved (and recorded),
  # 2 refused or failed, 3 the phone denied it, 4 it expired or timed out,
  # 5 (record only) obsolete: the PR head or tag commit moved while waiting,
  # or the binding moved before a `--rerequest-once` re-request.
  EXIT_DENIED = 3
  EXIT_EXPIRED = 4
  EXIT_OBSOLETE = 5

  def request(args, ctx)
    opts = parse_request(args, ctx.stderr) or return 1
    opts[:now] = ctx.clock.call
    unrouted = route!(ctx, File.expand_path(opts[:repo] || Dir.pwd), approver: opts[:approver])
    return refuse(ctx.stderr, 'request', unrouted) if unrouted

    refusal = resolve_renewal(opts, ctx) || request_refusal(opts, ctx)
    if refusal
      refusal_row(ctx, opts, refusal)
      return refuse(ctx.stderr, 'request', refusal)
    end

    attrs = request_attrs(opts, ctx.io[:gh], ctx.io[:fetch_url])
    client = ctx.client
    body, url = ApprovalConsole::Remote.submit(attrs, store: ctx.store, client: client, now: opts[:now], ttl: opts[:ttl])
    ctx.stderr.puts "[approval_console] approve on your phone: #{url}"
    ctx.stderr.puts "[approval_console] #{window_line(body)}"
    mark_renewal(opts, body, ctx)
    ledger_body(ctx, body, 'requested')
    # stdout carries the request's JSON, so the block goes to stderr here.
    link_block(body, url, ctx.stderr) unless expired_ids(body).empty?
    if opts[:no_wait]
      id = ApprovalConsole::Canonical.parse(body)['request_id']
      ctx.stdout.puts JSON.generate('request_id' => id, 'url' => url)
      ctx.stderr.puts "[approval_console] to be woken on the decision, run `approval_console.rb record #{id}` as a background task. #{RESUME_HINT}"
      return 0
    end
    finish(ApprovalConsole::Remote.wait(body, expected: ApprovalConsole::Remote.expected(attrs, ctx.store.machine_id),
                                              store: ctx.store, client: client, sleeper: ctx.sleeper, clock: ctx.clock), ctx)
  rescue ApprovalConsole::Client::Unreachable, ApprovalConsole::Client::Refused, ApprovalConsole::Canonical::Invalid,
         ChangePrFacts::Unreadable, RequestRefused => e
    refuse(ctx.stderr, 'request', e.message)
  end

  RequestRefused = Class.new(StandardError)

  def refusal_row(ctx, opts, refusal)
    ledger_row(ctx, repo_id: CfProjectIdentity.for(File.expand_path(opts[:repo] || Dir.pwd)).id, event: opts[:covered_by] ? 'covered' : 'refused',
                    type: opts[:type], window_id: opts[:covered_by], detail: refusal)
  end

  # The type's own key beside the signed sha, so two requests at one sha are
  # told apart.
  BINDING_KEYS = { 'run-script' => 'script_sha256', 'carve-out' => 'pr_url', 'release' => 'tag' }.freeze

  def binding_key(parsed) = BINDING_KEYS[parsed['type']]&.then { |key| parsed[key] }

  # Expired requests for the same binding (type, signed sha and the type's
  # key) in the tap ledger, newest first: [[request_id, at], ...]. An
  # unreadable ledger lists none.
  def expired_ids(body)
    parsed = ApprovalConsole::Canonical.parse(body)
    rows = TapLedger.new(repo_id: parsed['repo']).rows.select do |row|
      row['event'] == 'expired' && row['request_id'] != parsed['request_id'] &&
        row.values_at('type', 'sha', 'binding') == [ parsed['type'], parsed['sha'], binding_key(parsed) ]
    end
    rows.reverse.uniq { |row| row['request_id'] }.map { |row| [ row['request_id'].to_s, row['at'] ] }
  rescue StandardError
    []
  end

  # The newest link first, then one line per expired id for the same binding,
  # so an agent posts only the link that can still be tapped.
  def link_block(body, url, out)
    parsed = ApprovalConsole::Canonical.parse(body)
    out.puts "[approval_console] newest link: #{url} (request #{parsed['request_id'][0, 12]}, tap window until #{parsed['expires_at']})"
    expired_ids(body).each { |id, at| out.puts "[approval_console] expired: #{id[0, 12]} at #{at}" }
  end

  RESUME_HINT = 'If a watcher ends with no decision, run `approval_console.rb record <id>` again; ' \
                'an approval tapped inside the window stays recordable for 24 hours.'

  # The tap window the signed body carries, read from the body just built.
  def window_line(body)
    parsed = ApprovalConsole::Canonical.parse(body)
    seconds = ApprovalConsole::Canonical.parse_time(parsed['expires_at']) - ApprovalConsole::Canonical.parse_time(parsed['created_at'])
    "tap window: #{parsed['created_at']} to #{parsed['expires_at']} (#{seconds.to_i} s)"
  end

  # A watcher the harness ends early prints nothing, so say how to resume
  # before the wait starts.
  def watch_note(body, stderr)
    parsed = ApprovalConsole::Canonical.parse(body)
    stderr.puts "[approval_console] waiting on #{parsed['request_id']}; the tap window ends #{parsed['expires_at']}. " \
                'If this watcher is ended early, run `approval_console.rb record ' \
                "#{parsed['request_id']}` again while the window is open."
  end

  def ttl_ceiling(type)
    type == 'run-script' ? ApprovalConsole::Canonical::RUN_SCRIPT_LIFETIME : ApprovalConsole::Canonical::MAX_LIFETIME
  end

  def parse_request(args, stderr)
    opts = { argv: [] }
    split = args.index('--')
    opts[:argv] = split ? args[(split + 1)..] : []
    OptionParser.new do |o|
      o.on('--type TYPE') { |value| opts[:type] = value }
      o.on('--summary TEXT') { |value| opts[:summary] = value }
      o.on('--pr-url URL') { |value| opts[:pr_url] = value }
      o.on('--sha SHA') { |value| opts[:sha] = value }
      o.on('--tag TAG') { |value| opts[:tag] = value }
      o.on('--script PATH') { |value| opts[:script] = value }
      o.on('--title TEXT') { |value| opts[:title] = value }
      o.on('--account ID') { |value| opts[:account] = value }
      o.on('--reason TEXT') { |value| opts[:reason] = value }
      o.on('--scope SCOPE') { |value| opts[:scope] = value }
      o.on('--expires WHEN') { |value| opts[:expires] = value }
      o.on('--renew ID') { |value| opts[:renew] = value }
      o.on('--release-tags FAMILIES') { |value| opts[:release_tags] = value }
      o.on('--profile NAME') { |value| opts[:profile] = value }
      o.on('--repo PATH') { |value| opts[:repo] = value }
      o.on('--approver ID') { |value| opts[:approver] = value }
      o.on('--ttl SECONDS', Integer) { |value| opts[:ttl] = value }
      o.on('--bind-patch') { opts[:bind_patch] = true }
      o.on('--no-wait') { opts[:no_wait] = true }
      o.on('--no-ready-check') { opts[:no_ready_check] = true }
    end.parse!(split ? args[0...split] : args.dup)
    opts[:ttl] ||= ApprovalConsole::Remote.default_ttl('type' => opts[:type])
    return opts if REQUEST_TYPES.include?(opts[:type]) && scope_ok?(opts) && (!SUMMARY_TYPES.include?(opts[:type]) || opts[:renew] || !opts[:summary].to_s.strip.empty?)

    usage(stderr)
    nil
  rescue OptionParser::ParseError
    usage(stderr)
    nil
  end

  # An override scope is one of merge|tag; a grant's is read by `grant_scopes`.
  def scope_ok?(opts)
    case opts[:type]
    when 'grant', 'autopilot' then true
    when 'override' then opts[:scope].nil? || ApprovalConsole::Canonical::SCOPES.include?(opts[:scope])
    else opts[:scope].nil?
    end
  end

  def request_refusal(opts, ctx)
    return 'this machine has no TOTP seed; run totp-enroll from a real terminal' unless ctx.store.enrolled?
    return 'no console is configured; run enroll from a real terminal first' unless ctx.client

    health = ApprovalConsole::HostHealth.refusal(opts[:type], ApprovalConsole::HostHealth.check(store: ctx.store))
    return health if health

    profile_refusal(ctx) || coverage_refusal(opts, ctx) || typed_refusal(opts) || release_scope_refusal(opts, ctx) || ready_refusal(opts, ctx)
  end

  # A release scope waives the tag guard, which gates only the tags the
  # base-branch CHANGE.md protects; with none it would cover nothing. An
  # unreadable policy is not refused here.
  def release_scope_refusal(opts, ctx)
    return unless opts[:type] == 'autopilot' && grant_scopes(opts).include?('release')

    policy = ctx.repo_authority&.policy
    return unless policy.is_a?(ChangePolicy) && policy.protected_tag_patterns.empty?

    "release scope covers nothing: this repo's CHANGE.md has no tag rules"
  end

  READY_TYPES = %w[carve-out release].freeze

  # Refuses a carve-out or release that is not at the ready bar, so no tap is
  # spent on something that cannot merge or publish yet. Other types are not
  # checked. `--no-ready-check --reason TEXT` skips it and logs the reason.
  def ready_refusal(opts, ctx)
    return unless READY_TYPES.include?(opts[:type])

    root = File.expand_path(opts[:repo] || Dir.pwd)
    return skip_ready_check(opts, ctx, root) if opts[:no_ready_check]

    sha = opts[:sha] ||= checked_head(opts, ctx, root)
    unmet = (ctx.io[:ready_bar] || ReadyBar.method(:check)).call(root, type: opts[:type], sha: sha, pr_url: opts[:pr_url], tag: opts[:tag])
    return if unmet.empty?

    "not at the ready bar: #{unmet.join('; ')}. Fix them and request again, or pass --no-ready-check --reason TEXT"
  end

  # The sha the ready check verifies is the one the request then signs: kept
  # in opts[:sha], so carve_out_attrs refuses if the PR head moved since.
  def checked_head(opts, ctx, root)
    return git_head(root) if opts[:type] == 'release'

    opts[:head_checked] = true
    ChangePrFacts.head(opts[:pr_url], runner: ctx.io[:gh] || ChangePrFacts.method(:gh))[:sha]
  end

  def skip_ready_check(opts, ctx, root)
    reason = opts[:reason].to_s.strip
    return '--no-ready-check needs --reason TEXT' if reason.empty?

    ctx.stderr.puts "[approval_console] ready check skipped: #{reason}"
    ledger_row(ctx, repo_id: CfProjectIdentity.for(root).id, event: 'ready_check_skipped', type: opts[:type], sha: opts[:sha], detail: reason)
    nil
  end

  # Types a window never covers: never waived, or not a window gate.
  UNCOVERED_TYPES = %w[grant override money prod-op step].freeze

  # Refuses a request an active window already covers, naming the window, so
  # no tap is spent on an action the guard will waive. Uses the guards' own
  # predicate (ChangeAutopilot#covering). An unreadable store covers nothing.
  def coverage_refusal(opts, ctx)
    return if UNCOVERED_TYPES.include?(opts[:type])

    autopilot = opts[:autopilot] || ctx.io[:autopilot] ||
                ChangeAutopilot.new(project: File.expand_path(opts[:repo] || Dir.pwd), store: ctx.store, now: opts[:now],
                                    approvers: ctx.io.fetch(:autopilot_approvers, :authoritative))
    window = covering_window(opts, autopilot, ctx) or return
    opts[:covered_by] = window.id
    "already covered by autopilot #{window.id[0, 12]} (#{window.scope_list.join(', ')}) until #{window.expires_at.utc.iso8601}; " \
      'no tap needed. Proceed with the action; the guard will waive it. ' \
      'If your session is not autopilot-eligible, run the action from an eligible session'
  rescue StandardError
    nil
  end

  def covering_window(opts, autopilot, ctx)
    case opts[:type]
    when 'release' then covering_release(opts[:tag].to_s.strip, autopilot)
    when 'run-script' then covering_run_script(opts, autopilot)
    when 'carve-out' then covering_carve_out(opts, autopilot, ctx)
    when 'autopilot' then covering_autopilot(opts, autopilot)
    end
  end

  # The runner checks a recorded receipt for this script and commit before any
  # window and refuses a stale one without falling back, so such a receipt
  # means the window would not run it: not covered.
  def covering_run_script(opts, autopilot)
    window = autopilot.covering('run_script') or return
    root = File.expand_path(opts[:repo] || Dir.pwd)
    text = File.binread(File.expand_path(opts[:script])).force_encoding(Encoding::UTF_8)
    window unless CfRunApproved.recorded(root, opts[:sha] || git_head(root), text)
  end

  # Covered only when the merge guard would waive this exact PR: a carve_out
  # window, and the guard's own decision over the PR's repo, its changed files
  # and the CHANGE.md on its base. Any read that fails leaves it uncovered.
  def covering_carve_out(opts, autopilot, ctx)
    window = autopilot.covering('carve_out') or return
    gh = ctx.io[:gh] || ChangePrFacts.method(:gh)
    head = ChangePrFacts.head(opts[:pr_url], runner: gh)
    files, text = ChangePrFacts::Session.open(url: opts[:pr_url], base_branch: head[:base], head_sha: head[:sha], gh: gh,
                                              remote_url: ctx.io[:fetch_url]) do |session|
      [ session.change(patch: false).files, session.change_md ]
    end
    policy = text && ChangePolicy.parse_ref_policy(text, "#{head[:base]}:CHANGE.md")
    return unless policy

    root = File.expand_path(opts[:repo] || Dir.pwd)
    window if ChangeAutopilot.carve_out_waivable?(policy, files, pr_repo: ChangePrFacts.repo_id(opts[:pr_url]), root: root)
  end

  # Mirrors the tag guard: image/v* is never waived, and the family is the
  # text before the first `/` when it is a valid family name.
  def covering_release(tag, autopilot)
    return if tag.empty? || tag.start_with?('image/')

    family, rest = tag.split('/', 2)
    autopilot.covering('release', release_tag: rest && family.match?(ApprovalConsole::Canonical::RELEASE_TAG_FAMILY) ? family : nil)
  end

  # One active window that lists every requested gate, admits every requested
  # release family, and ends no earlier than the requested end.
  def covering_autopilot(opts, autopilot)
    gates = grant_scopes(opts)
    expiry = grant_expiry(opts)
    return if gates.empty? || expiry.nil?

    families = opts[:release_tags].nil? ? nil : release_tags(opts)
    autopilot.active.find do |window|
      (gates - window.scope_list).empty? && window.expires_at >= expiry &&
        (!gates.include?('release') || window.release_tags.nil? || (families && (families - window.release_tags).empty?))
    end
  end

  def typed_refusal(opts)
    shared_refusal(opts) || type_refusal(opts)
  end

  # Refusals that hold for every type: no recorder, a flag that belongs to
  # another type, a --ttl out of range.
  def shared_refusal(opts)
    type = opts[:type]
    unless ApprovalConsole::Recorder.recordable?(type)
      return "#{type} has no recorder, so a tap would approve nothing. For a queued script use: approval_console.rb request " \
             '--type run-script --script PATH --title TEXT [--account ID]'
    end
    if type != 'run-script' && (opts[:script] || opts[:title] || opts[:account])
      return "--script, --title and --account belong to --type run-script; this request is --type #{type}"
    end

    return '--release-tags belongs to --type autopilot' if opts[:release_tags] && type != 'autopilot'
    return '--bind-patch belongs to --type carve-out' if opts[:bind_patch] && type != 'carve-out'
    return '--no-ready-check belongs to --type carve-out or release' if opts[:no_ready_check] && !READY_TYPES.include?(type)

    ceiling = ttl_ceiling(type)
    return if opts[:ttl].between?(60, ceiling)

    "--ttl #{opts[:ttl]} is outside 60 to #{ceiling} seconds for --type #{type}; nothing was requested"
  end

  def type_refusal(opts)
    case opts[:type]
    when 'carve-out' then 'carve-out needs --pr-url' if opts[:pr_url].to_s.empty?
    when 'release' then 'release needs --tag' if opts[:tag].to_s.strip.empty?
    when 'run-script' then run_script_refusal(opts)
    when 'grant' then grant_refusal(opts)
    when 'autopilot' then autopilot_refusal(opts)
    when 'override'
      min = ApprovalConsole::Recorder::MIN_REASON
      "override needs a --reason of at least #{min} characters" if opts[:reason].to_s.strip.length < min
    end
  end

  # A grant needs a comma-separated action list and an expiry. Nothing here
  # writes a grant: the request only asks the console, and only a phone-tapped
  # receipt recorded by ApprovalConsole::Recorder makes one.
  def grant_refusal(opts)
    return 'grant needs --scope with at least one action, such as nudge_worker,stop_runaway' if grant_scopes(opts).empty?
    return "grant --scope entries must match #{ApprovalConsole::Canonical::GRANT_SCOPE.source} (at most #{ApprovalConsole::Canonical::GRANT_MAX_SCOPES})" unless grant_scopes_valid?(opts)

    expiry = grant_expiry(opts)
    return 'grant needs --expires: a duration such as 8h, 90m or 3600, or a UTC time like 2026-11-24T14:00:00Z' unless expiry
    return 'grant --expires must be later than the request window (--ttl, default 1 hour)' unless expiry > opts[:now] + opts[:ttl]

    "grant --expires is over #{ApprovalConsole::Canonical::GRANT_MAX_LIFETIME / 3600} hours away" if expiry - opts[:now] > ApprovalConsole::Canonical::GRANT_MAX_LIFETIME
  end

  # An autopilot needs gates from AUTOPILOT_GATES and an end no more than 72h
  # out. Nothing here writes one: only a phone-tapped receipt recorded by
  # ApprovalConsole::Recorder does.
  def autopilot_refusal(opts)
    problem = autopilot_scope_refusal(opts)
    return problem if problem

    expiry = grant_expiry(opts)
    return 'autopilot needs --expires: a duration such as 2h or a UTC time like 2026-11-24T23:00:00Z' unless expiry
    return 'autopilot --expires must be later than the request window (--ttl, default 1 hour)' unless expiry > opts[:now] + opts[:ttl]

    return "autopilot --expires is over #{ApprovalConsole::Canonical::AUTOPILOT_MAX_LIFETIME / 3600} hours away" if expiry - opts[:now] > ApprovalConsole::Canonical::AUTOPILOT_MAX_LIFETIME

    locked_refusal(opts, expiry) || release_tags_refusal(opts)
  end

  def autopilot_scope_refusal(opts)
    gates = ApprovalConsole::Canonical::AUTOPILOT_GATES
    return "autopilot needs --scope with gates from #{gates.join(',')}" if grant_scopes(opts).empty?

    "autopilot --scope entries must be among #{gates.join(', ')}" unless (grant_scopes(opts) - gates).empty?
  end

  # Mirrors Canonical: the locked gate stands alone and lasts at most 24 hours.
  def locked_refusal(opts, expiry)
    return unless grant_scopes(opts).include?(ApprovalConsole::Canonical::LOCKED_GATE)

    gate = ApprovalConsole::Canonical::LOCKED_GATE
    max = ApprovalConsole::Canonical::AUTOPILOT_GATE_MAX_LIFETIME.fetch(gate)
    return "#{gate} must be requested on its own" unless grant_scopes(opts) == [ gate ]

    "#{gate} lasts at most #{max / 3600} hours" if expiry - opts[:now] > max
  end

  def release_tags(opts) = opts[:release_tags].to_s.split(',').map(&:strip).reject(&:empty?).uniq.sort

  # Mirrors Canonical: 1 to 8 family names, never image, only with release.
  def release_tags_refusal(opts)
    return if opts[:release_tags].nil?

    tags = release_tags(opts)
    return '--release-tags needs --scope to include release' unless grant_scopes(opts).include?('release')
    return '--release-tags never includes image: image/v* tags stay per-tag' if tags.include?('image')

    valid = tags.size.between?(1, ApprovalConsole::Canonical::RELEASE_TAGS_MAX) && tags.all? { |tag| tag.match?(ApprovalConsole::Canonical::RELEASE_TAG_FAMILY) }
    "--release-tags needs 1 to #{ApprovalConsole::Canonical::RELEASE_TAGS_MAX} tag family names matching #{ApprovalConsole::Canonical::RELEASE_TAG_FAMILY.source}, such as skills,spec" unless valid
  end

  GUARDRAIL_SENTENCE = 'carve_out also covers guardrail (locked) paths: the guards, CHANGE.md, the autopilot and the console code.'

  # `--renew ID` copies exactly one due window: its gates and narrowing fields,
  # a summary the CLI writes, nothing else. It cannot widen, so it refuses
  # --scope and --summary. Returns a refusal, or nil after filling `opts`.
  def resolve_renewal(opts, ctx)
    return unless opts[:renew]
    return '--renew belongs to --type autopilot' unless opts[:type] == 'autopilot'
    return '--renew copies the gates of that window; it cannot be combined with --scope or --summary' if opts[:scope] || opts[:summary]
    return '--renew copies the release tags of that window; it cannot be combined with --release-tags' if opts[:release_tags]

    root = File.expand_path(opts[:repo] || Dir.pwd)
    autopilot = ctx.io[:autopilot] ||
                ChangeAutopilot.new(project: root, store: ctx.store, now: opts[:now], approvers: ctx.io.fetch(:autopilot_approvers, :authoritative))
    renewals = begin
      autopilot.renewals
    rescue StandardError => e
      return "could not read the active autopilots: #{e.class}: #{e.message}"
    end
    window = renewal_window(renewals, opts[:renew])
    return window if window.is_a?(String)

    problem = renewal_problem(window)
    return problem if problem

    opts[:autopilot] = autopilot
    opts[:renewal] = window
    opts[:scope] = window.gates.join(',')
    opts[:expires] ||= ChangeAutopilotCLI::RENEW_EXPIRES
    expiry = grant_expiry(opts)
    return 'autopilot needs --expires: a duration such as 2h or a UTC time like 2026-11-24T23:00:00Z' unless expiry

    opts[:summary] = renewal_summary(window, expiry, opts[:now])
    nil
  end

  # Built here, never agent-supplied: the gates, the window it replaces, and
  # the new window's lifetime and end, so the phone shows what is being granted.
  def renewal_summary(window, expiry, now)
    seconds = (expiry - now).to_i
    span = (seconds % 3600).zero? ? "#{seconds / 3600}h" : "#{seconds / 60}m"
    tags = window.narrowing&.dig('release_tags')
    "renew autopilot: #{window.gates.join(', ')}#{tags ? " (release tags: #{tags.join(', ')})" : ''}; replaces #{window.id[0, 12]} ending #{window.ends_at.utc.iso8601}; " \
      "new window #{span}, ends #{expiry.utc.iso8601}"
  end

  # The one renewal entry for a full id or a unique prefix of 12 or more
  # characters, else a refusal string.
  def renewal_window(renewals, given)
    found = renewals.select { |entry| entry.id == given || (given.length >= 12 && entry.id.start_with?(given)) }
    return "no active autopilot matches --renew #{given}; run `change_autopilot.rb status`" if found.empty?
    return "--renew #{given} matches more than one autopilot; give the full id" if found.size > 1

    found.first
  end

  def renewal_problem(window)
    name = "autopilot #{window.id[0, 12]}"
    if !window.renewable
      "#{name} lists a gate with a short ceiling and is not renewable; request it deliberately with --scope"
    elsif window.covered
      "#{name} is covered by another active window with the same gates; nothing to renew"
    elsif window.pending
      "#{name} already has a renewal pending; wait for its tap window to close"
    elsif window.backoff_until
      "#{name} was renewed recently; the next renewal request is allowed after #{window.backoff_until.utc.iso8601}"
    elsif !window.ends_within_lead
      "#{name} is not due: it ends #{window.ends_at.utc.iso8601}"
    end
  end

  # Records the renewal against the window it replaces, so it is pending until
  # its tap window closes and then backs off. A failed write never fails the
  # request that already reached the phone.
  def mark_renewal(opts, body, ctx)
    return unless opts[:renewal]

    parsed = ApprovalConsole::Canonical.parse(body)
    opts[:autopilot].mark_renewal!(opts[:renewal].id, request_id: parsed['request_id'], expires_at: ApprovalConsole::Canonical.parse_time(parsed['expires_at']))
  rescue SystemCallError => e
    ctx.stderr.puts "[approval_console] could not record the renewal marker: #{e.message}"
  end

  def grant_scopes(opts) = opts[:scope].to_s.split(',').map(&:strip).reject(&:empty?).uniq.sort

  def grant_scopes_valid?(opts)
    scopes = grant_scopes(opts)
    scopes.size <= ApprovalConsole::Canonical::GRANT_MAX_SCOPES && scopes.all? { |scope| scope.match?(ApprovalConsole::Canonical::GRANT_SCOPE) }
  end

  def grant_expiry(opts)
    text = opts[:expires].to_s.strip
    case text
    when /\A(\d+)([smhd]?)\z/ then opts[:now] + (Regexp.last_match(1).to_i * { '' => 1, 's' => 1, 'm' => 60, 'h' => 3600, 'd' => 86_400 }.fetch(Regexp.last_match(2)))
    else ApprovalConsole::Canonical.parse_time(text)
    end
  end

  def request_attrs(opts, gh = nil, fetch_url = nil)
    root = File.expand_path(opts[:repo] || Dir.pwd)
    return run_script_attrs(opts, root) if opts[:type] == 'run-script'
    return carve_out_attrs(opts, gh || ChangePrFacts.method(:gh), fetch_url) if opts[:type] == 'carve-out'
    return grant_attrs(opts, root) if opts[:type] == 'grant'
    return autopilot_attrs(opts, root) if opts[:type] == 'autopilot'

    attrs = { 'type' => opts[:type], 'repo' => CfProjectIdentity.for(root).id, 'sha' => opts[:sha] || git_head(root),
              'profile' => opts[:profile] }
    case opts[:type]
    when 'release' then attrs.merge('tag' => opts[:tag], 'commit' => attrs['sha'])
    when 'override' then attrs.merge({ 'reason' => opts[:reason] }, opts[:scope] ? { 'scope' => opts[:scope] } : {})
    else attrs.merge('summary' => opts[:summary], 'argv' => opts[:argv])
    end
  end

  # The sha is informational (the HEAD the grant was asked from); a grant is
  # bound to the repo, this machine and its signed scope and expiry.
  def grant_attrs(opts, root)
    { 'type' => 'grant', 'repo' => CfProjectIdentity.for(root).id, 'sha' => opts[:sha] || git_head(root), 'profile' => opts[:profile],
      'summary' => opts[:summary], 'scope_list' => grant_scopes(opts), 'grant_expires_at' => grant_expiry(opts).utc.iso8601 }
  end

  # Bound to this repo and this machine (machine_id is filled in by Remote).
  def autopilot_attrs(opts, root)
    scopes = grant_scopes(opts)
    summary = scopes.include?('carve_out') ? "#{opts[:summary]} #{GUARDRAIL_SENTENCE}" : opts[:summary]
    { 'type' => 'autopilot', 'repo' => CfProjectIdentity.for(root).id, 'sha' => opts[:sha] || git_head(root), 'profile' => opts[:profile],
      'summary' => summary, 'scope_list' => scopes, 'autopilot_expires_at' => grant_expiry(opts).utc.iso8601 }
      .merge(opts[:renewal]&.narrowing || {})
      .merge(opts[:release_tags].nil? ? {} : { 'release_tags' => release_tags(opts) })
  end

  def run_script_refusal(opts)
    return 'run-script needs --script PATH to an existing file' unless opts[:script] && File.file?(File.expand_path(opts[:script]))
    return 'run-script needs a --title' if opts[:title].to_s.strip.empty?
    return '--account must be a 12-digit AWS account id' unless opts[:account].nil? || opts[:account].to_s.match?(ApprovalConsole::Canonical::ACCOUNT)

    nil
  end

  # The phone shows the whole script, so the body carries the exact bytes read
  # here; the runner re-hashes the file on disk and refuses on any difference.
  def run_script_attrs(opts, root)
    path = File.expand_path(opts[:script])
    text = File.binread(path).force_encoding(Encoding::UTF_8)
    raise RequestRefused, 'the script is not valid UTF-8 text' unless text.valid_encoding?

    { 'type' => 'run-script', 'repo' => CfProjectIdentity.for(root).id, 'sha' => opts[:sha] || git_head(root), 'profile' => opts[:profile],
      'script_sha256' => Digest::SHA256.hexdigest(text.b), 'script_path' => path, 'script_text' => text, 'title' => opts[:title],
      'account' => opts[:account] }
  end

  # The sha is the PR's head as GitHub reports it, never the working tree's
  # HEAD; a --sha that differs is refused. The repo comes from the PR URL. The
  # signed files are computed for that exact head in a scratch repository, the
  # same way the merge guard does, so request and guard agree. `fetch_url` is a
  # test seam.
  def carve_out_attrs(opts, gh, fetch_url = nil)
    head = ChangePrFacts.head(opts[:pr_url], runner: gh)
    if opts[:sha] && opts[:sha] != head[:sha]
      raise RequestRefused, "the PR head moved from #{opts[:sha]} to #{head[:sha]} after the ready check; request again" if opts[:head_checked]

      raise RequestRefused, "--sha #{opts[:sha]} is not the PR head #{head[:sha]}"
    end

    change = carve_out_change(opts, head, gh, fetch_url)
    # A push, rebase or retarget between the two reads would pair this sha with
    # another head's files, so the head read again must be the same.
    raise RequestRefused, 'the PR head moved while its files were read; run the request again' unless ChangePrFacts.head(opts[:pr_url], runner: gh) == head

    body = { 'type' => 'carve-out', 'repo' => ChangePrFacts.repo_id(opts[:pr_url]), 'sha' => head[:sha], 'profile' => opts[:profile],
             'summary' => opts[:summary], 'pr_url' => opts[:pr_url], 'pr_title' => head[:title], 'base' => head[:base], 'files' => change.files }
    patch = opts[:bind_patch] ? ChangePrFacts.patch_sha256(change) : nil
    patch ? body.merge('patch_sha256' => patch) : body
  end

  # --bind-patch also computes the patch fingerprint from the same local change.
  def carve_out_change(opts, head, gh, fetch_url)
    ChangePrFacts.local_change(url: opts[:pr_url], head_sha: head[:sha], base_branch: head[:base], gh: gh, remote_url: fetch_url,
                               patch: opts[:bind_patch] ? true : false)
  rescue ChangePrFacts::Unreadable => e
    raise RequestRefused, "the PR's files could not be computed from its repository (#{e.message}); run the request again"
  end

  def git_head(root)
    out, status = Open3.capture2e('git', '-C', root, 'rev-parse', 'HEAD')
    status.success? ? out.strip : ''
  end

  def wait(args, ctx)
    root = repo_opt(args = args.dup)
    body = ctx.store.saved_request(args.first)
    return refuse(ctx.stderr, 'wait', 'no request with that id was made from this machine') unless body

    unrouted = route!(ctx, root, request_id: args.first)
    return refuse(ctx.stderr, 'wait', unrouted) if unrouted
    return refuse(ctx.stderr, 'wait', 'no console is configured') unless ctx.client

    watch_note(body, ctx.stderr)
    finish(ApprovalConsole::Remote.wait(body, expected: ApprovalConsole::Remote.expected_from_body(body), store: ctx.store,
                                              client: ctx.client, sleeper: ctx.sleeper, clock: ctx.clock), ctx)
  rescue OptionParser::ParseError
    usage(ctx.stderr)
  end

  # Resumes a request this machine made (by change_approve --remote,
  # change_override --remote or `request`): waits for the phone, then hands
  # the receipt to ApprovalConsole::Recorder, which checks it against the
  # default branch's policy for the repo at --repo (default: cwd) and writes
  # the store for its signed type.
  def record(args, ctx)
    seen = {}
    code = record_flow(args, ctx, seen)
    outcome = { EXIT_DENIED => 'denied', EXIT_EXPIRED => 'expired', EXIT_OBSOLETE => 'obsolete', 0 => 'approved' }[code]
    ledger_body(ctx, seen[:body], outcome, approved_at: seen[:proof] && signed_approval_time(seen[:proof])) if outcome && seen[:body]
    code
  end

  # Writes one tap ledger row for a signed request body. A ledger error never
  # changes an exit code: one stderr line, and the report's reconciliation
  # against the receipt stores catches the missing row.
  def ledger_body(ctx, body, event, approved_at: nil)
    parsed = ApprovalConsole::Canonical.parse(body)
    window = parsed['type'] == 'autopilot' && event == 'approved' ? ApprovalConsole::Canonical.body_sha256(body) : nil
    ledger_row(ctx, repo_id: parsed['repo'], event: event, type: parsed['type'], request_id: parsed['request_id'], sha: parsed['sha'],
                    window_id: window, approved_at: approved_at, binding: binding_key(parsed))
  rescue StandardError => e
    ctx.stderr.puts "[approval_console] tap ledger not written: #{e.message}"
  end

  def ledger_row(ctx, **row)
    TapLedger.append(**row, now: ctx.clock.call)
  rescue StandardError => e
    ctx.stderr.puts "[approval_console] tap ledger not written: #{e.message}"
  end

  # The approval time the console signed into the receipt, not the time of
  # this record call.
  def signed_approval_time(proof)
    JSON.parse(proof.dig('receipt', 'payload').to_s)['accepted_at']
  rescue JSON::ParserError, TypeError
    nil
  end

  def record_flow(args, ctx, seen)
    args = args.dup
    rerequest = args.delete('--rerequest-once') ? true : false
    root = repo_opt(args)
    body = ctx.store.saved_request(args.first)
    return refuse(ctx.stderr, 'record', 'no request with that id was made from this machine') unless body

    seen[:body] = body

    watch_note(body, ctx.stderr)
    authority = ctx.authority == :default ? ApprovalConsole::Recorder.authority_for(root) : ctx.authority
    unrouted = route!(ctx, root, request_id: args.first, authority: authority)
    return refuse(ctx.stderr, 'record', unrouted) if unrouted
    return refuse(ctx.stderr, 'record', 'no console is configured') unless ctx.client

    expected = ApprovalConsole::Remote.expected_from_body(body)
    waited = ApprovalConsole::Remote.wait(body, expected: expected, store: ctx.store, client: ctx.client,
                                                sleeper: head_watch(body, root, ctx), clock: ctx.clock)
    if rerequest && waited.outcome == :expired
      ctx.stderr.puts "[approval_console] #{waited.error}"
      stop = rerequest_once(body, root, ctx, seen)
      return stop if stop

      body = seen[:body]
      expected = ApprovalConsole::Remote.expected_from_body(body)
      waited = ApprovalConsole::Remote.wait(body, expected: expected, store: ctx.store, client: ctx.client,
                                                  sleeper: head_watch(body, root, ctx), clock: ctx.clock)
    end
    return refuse(ctx.stderr, 'record', waited.error, code: wait_code(waited)) unless waited.ok?

    seen[:proof] = waited.proof
    publisher = ctx.io[:autopilot_publisher] || ChangeProdAutopilotRef.publisher(root)
    result = ApprovalConsole::Recorder.new(authority: authority, store: ctx.store, clock: ctx.clock, autopilot_publisher: publisher)
                                      .record(waited.proof, expected: expected)
    return refuse(ctx.stderr, 'record', result.error) unless result.ok?

    ctx.stdout.puts "[approval_console] recorded #{result.summary}."
    0
  rescue HeadMoved => e
    refuse(ctx.stderr, 'record', e.message, code: EXIT_OBSOLETE)
  rescue ChangePolicy::Unreadable => e
    refuse(ctx.stderr, 'record', "cannot read the authoritative approval policy (#{e.message})")
  rescue OptionParser::ParseError
    usage(ctx.stderr)
  end

  # What `record --rerequest-once` may re-request: the types whose binding it
  # can re-resolve. Others keep exit 4.
  REREQUEST_TYPES = %w[carve-out release run-script].freeze
  BODY_ONLY = %w[v machine_id request_id created_at expires_at].freeze

  # Re-requests an expired request once with the same type and arguments,
  # through the same refusal chain as `request`. Returns nil with the new body
  # in seen[:body], or the exit code to stop with.
  def rerequest_once(body, root, ctx, seen)
    parsed = ApprovalConsole::Canonical.parse(body)
    id = parsed['request_id']
    return refuse(ctx.stderr, 'record', "--rerequest-once does not re-request a #{parsed['type']}", code: EXIT_EXPIRED) unless REREQUEST_TYPES.include?(parsed['type'])

    return refuse(ctx.stderr, 'record', "no second re-request: #{marker_note(id, ctx.store.rerequested(id))}", code: EXIT_EXPIRED) unless ctx.store.claim_rerequest(id)

    claimed = true
    moved = moved_binding(parsed, root, ctx)
    return refuse(ctx.stderr, 'record', "obsolete: #{moved}; nothing was re-requested. Request again for the new head", code: EXIT_OBSOLETE) if moved

    opts = rerequest_opts(parsed, root, ctx)
    refusal = request_refusal(opts, ctx)
    if refusal
      refusal_row(ctx, opts, refusal)
      return refuse(ctx.stderr, 'record', "re-request refused: #{refusal}", code: EXIT_EXPIRED)
    end

    attrs = request_attrs(opts, ctx.io[:gh], ctx.io[:fetch_url])
    changed = changed_fields(parsed, attrs, ctx, opts[:now])
    unless changed.empty?
      return refuse(ctx.stderr, 'record', "obsolete: #{changed.join(', ')} changed since the expired request was signed; " \
                                          'nothing was re-requested. Request again', code: EXIT_OBSOLETE)
    end

    new_body, url = ApprovalConsole::Remote.submit(attrs, store: ctx.store, client: ctx.client, now: opts[:now], ttl: opts[:ttl])
    new_id = ApprovalConsole::Canonical.parse(new_body)['request_id']
    ctx.store.mark_rerequested(id, new_id)
    posted = true
    ledger_body(ctx, body, 'expired')
    ledger_body(ctx, new_body, 'requested')
    seen[:body] = new_body
    link_block(new_body, url, ctx.stdout)
    # A piped stdout would hold the link until the wait ends.
    ctx.stdout.flush
    watch_note(new_body, ctx.stderr)
    nil
  rescue RequestRefused, ChangePrFacts::Unreadable, SystemCallError => e
    refuse(ctx.stderr, 'record', "the re-request could not be built (#{e.message}); nothing was re-requested. Request again", code: EXIT_EXPIRED)
  rescue ApprovalConsole::Client::Refused => e
    why = e.status == 429 ? "the console's rate limit (20 requests an hour per machine) refused the re-request" : e.message
    refuse(ctx.stderr, 'record', "#{why}; nothing was re-requested", code: EXIT_EXPIRED)
  rescue ApprovalConsole::Client::Unreachable, ApprovalConsole::Canonical::Invalid => e
    refuse(ctx.stderr, 'record', "the re-request failed (#{e.message}); nothing was re-requested", code: EXIT_EXPIRED)
  ensure
    # A claim that posted nothing is released, so a later attempt can retry.
    ctx.store.release_rerequest(id) if claimed && !posted
  end

  # The signed fields where a request built now through the normal path
  # differs from the expired one. Any difference means the old tap would not
  # have approved what is there now.
  def changed_fields(parsed, attrs, ctx, now)
    fresh = ApprovalConsole::Canonical.parse(ApprovalConsole::Remote.build_body(attrs, ctx.store, now: now))
    (fresh.keys | parsed.keys).reject { |key| BODY_ONLY.include?(key) || fresh[key] == parsed[key] }.sort
  end

  def marker_note(id, marker)
    return 'another process holds the re-request claim, or stopped between claiming and posting' if marker.to_s.empty?
    return 'this is already a re-request' if marker == id

    "it was re-requested as #{marker[0, 12]}; run `approval_console.rb record #{marker}`"
  end

  # The request options the saved body was built from, for the refusal chain.
  def rerequest_opts(parsed, root, ctx)
    ttl = (ApprovalConsole::Canonical.parse_time(parsed['expires_at']) - ApprovalConsole::Canonical.parse_time(parsed['created_at'])).to_i
    opts = { type: parsed['type'], repo: root, sha: parsed['sha'], profile: parsed['profile'], argv: [], now: ctx.clock.call, ttl: ttl }
    case parsed['type']
    when 'carve-out' then opts.merge(pr_url: parsed['pr_url'], summary: parsed['summary'], bind_patch: parsed.key?('patch_sha256') || nil)
    when 'release' then opts.merge(tag: parsed['tag'])
    else opts.merge(script: parsed['script_path'], title: parsed['title'], account: parsed['account'])
    end
  end

  # What moved since the body was signed, or nil when nothing did. A read
  # that fails here is not a move; rebuilding the request then decides, and
  # refuses when it cannot read the facts it must sign.
  def moved_binding(parsed, root, ctx)
    return moved_script(parsed, root) if parsed['type'] == 'run-script'

    current = head_reader(parsed, root, ctx).call
    signed = parsed['type'] == 'release' ? parsed['commit'] : parsed['sha']
    "#{parsed['type'] == 'release' ? 'tag commit' : 'PR head'} moved from #{signed[0, 7]} to #{current[0, 7]}" if current && current != signed
  rescue StandardError => e
    ctx.stderr.puts "[approval_console] could not re-read what the request is bound to (#{e.message})"
    nil
  end

  # The runner refuses unless both the script bytes and HEAD match the signed
  # ones, so either moving makes a re-request approve nothing.
  def moved_script(parsed, root)
    return 'the script changed since it was signed' unless Digest::SHA256.hexdigest(File.binread(parsed['script_path'])) == parsed['script_sha256']

    head = git_rev(root, 'HEAD')
    "HEAD moved from #{parsed['sha'][0, 7]} to #{head[0, 7]}" if head && head != parsed['sha']
  end

  HeadMoved = Class.new(StandardError)
  HEAD_CHECK_EVERY = 60

  # The wait's sleeper, which also compares the PR head (carve-out) or the
  # tag's commit (release, when the tag exists here) with the signed sha every
  # HEAD_CHECK_EVERY seconds and raises HeadMoved when it moved. A read error
  # never stops the wait; it warns once.
  def head_watch(body, root, ctx)
    parsed = ApprovalConsole::Canonical.parse(body)
    current = head_reader(parsed, root, ctx) or return ctx.sleeper
    signed = parsed['type'] == 'release' ? parsed['commit'] : parsed['sha']
    waited = 0
    warned = false
    lambda do |seconds|
      ctx.sleeper.call(seconds)
      waited += seconds
      next if waited < HEAD_CHECK_EVERY

      waited = 0
      now = begin
        current.call
      rescue StandardError => e
        ctx.stderr.puts "[approval_console] could not read the current head (#{e.message}); still waiting" unless warned
        warned = true
        nil
      end
      next if now.nil? || now == signed

      raise HeadMoved, "obsolete: #{parsed['type'] == 'release' ? 'tag commit' : 'PR head'} moved from #{signed[0, 7]} to #{now[0, 7]}; " \
                       'tapping now would approve nothing. Request again for the new head'
    end
  end

  def head_reader(parsed, root, ctx)
    case parsed['type']
    when 'carve-out' then -> { ChangePrFacts.head(parsed['pr_url'], runner: ctx.io[:gh] || ChangePrFacts.method(:gh))[:sha] }
    when 'release' then -> { git_rev(root, "refs/tags/#{parsed['tag']}") }
    end
  end

  def finish(result, ctx)
    return refuse(ctx.stderr, 'the approval', result.error, code: wait_code(result)) unless result.ok?

    ctx.stdout.puts JSON.generate(result.proof)
    0
  end

  def sync(args, ctx)
    opts = route_opts(args)
    unrouted = route!(ctx, opts[:repo], approver: opts[:approver])
    return refuse(ctx.stderr, 'sync', unrouted) if unrouted
    return refuse(ctx.stderr, 'sync', 'no console is configured') unless ctx.client
    return refuse(ctx.stderr, 'sync', 'this machine has no TOTP seed') unless ctx.store.enrolled?

    report = ApprovalConsole::Sync.run(store: ctx.store, client: ctx.client)
    ctx.stdout.puts "synced: #{report.synced}"
    ctx.stdout.puts "conflicts: #{report.conflicts}"
    ctx.stdout.puts 'console unreachable; the rest stay queued' if report.unreachable
    report.unreachable || report.conflicts.positive? ? 1 : 0
  rescue OptionParser::ParseError
    usage(ctx.stderr)
  end

  # Checks every proof recorded for a sha at the strictest level each passes,
  # without changing anything. Exit 1 when any proof is refused.
  def verify(args, ctx)
    root = Dir.pwd
    profile = nil
    OptionParser.new do |o|
      o.on('--repo PATH') { |value| root = File.expand_path(value) }
      o.on('--profile NAME') { |value| profile = value }
    end.parse!(args = args.dup)
    sha = args.first.to_s
    sha = git_rev(root, sha) unless sha.match?(/\A[0-9a-f]{40}\z/)
    return usage(ctx.stderr) if sha.to_s.empty?

    unrouted = route!(ctx, root)
    ctx.stdout.puts "console: #{unrouted}" if unrouted

    report_proofs(sha, root, profile, ctx)
  rescue ChangePolicy::InvalidApprovers, ChangeFrontmatter::TooLarge => e
    refuse(ctx.stderr, 'verify', e.message, code: 1)
  end

  def git_rev(root, ref)
    out, status = Open3.capture2e('git', '-C', root, 'rev-parse', '--verify', '--quiet', "#{ref}^{commit}")
    status.success? ? out.strip : nil
  end

  # nil when there is no override, a problem for a malformed one.
  def override_report(check, override, **context)
    return nil if override.nil?
    return 'override record is malformed' unless override.is_a?(Hash)

    check.override_problem(override, **context)
  end

  def report_proofs(sha, root, profile, ctx)
    repo = CfProjectIdentity.for(root).id
    entries = ChangeApprovalStore.new(sha).entries
    override = ChangeOverrideStore.new(sha, profile: profile).read
    failed = false
    approvers = ChangePolicy.for_repo(root)&.approvers
    %w[passkey remote local].each do |level|
      check = ApprovalConsole::ProofCheck.new(level: level, store: ctx.store, approvers: approvers)
      problems = [ entries.empty? ? nil : check.approvals_problem(entries, repo: repo, sha: sha),
                   override_report(check, override, repo: repo, sha: sha, profile: profile) ].compact
      ctx.stdout.puts "#{level}: #{problems.empty? ? 'pass' : problems.join('; ')}"
      failed = !problems.empty? if level == 'local'
    end
    ctx.stdout.puts "records: #{entries.size} step approval(s), #{override ? 1 : 0} override"
    failed ? 1 : 0
  end

  def totp_enroll(store, stdin, stderr, env, tty_open, parents)
    refusal = human_only_refusal(stdin, env, parents)
    return refuse(stderr, 'totp-enroll', refusal) if refusal
    return refuse(stderr, 'totp-enroll', 'a TOTP seed is already enrolled on this machine') if store.enrolled?

    tty = tty_open.call
    return refuse(stderr, 'totp-enroll', '/dev/tty cannot be opened; enroll from the console instead') unless tty

    reveal(store, tty, stderr)
  ensure
    tty.close if tty.respond_to?(:close)
  end

  # The seed goes to the tty only: never stdout, stderr or a log. On a failed
  # reveal the seed is discarded so an unseen secret is not left enrolled.
  def reveal(store, tty, stderr)
    seed = store.enroll!
    shown = false
    begin
      show(tty, store, seed)
      shown = true
    rescue StandardError, Errno::EIO
      stderr.puts '[approval_console] could not show the secret on the terminal; nothing was enrolled.'
    ensure
      # Also runs on Interrupt and other signals: an unconfirmed seed is never kept.
      store.discard! unless shown
    end
    return 1 unless shown

    stderr.puts '[approval_console] enrolled. Add the secret to any RFC 6238 TOTP app, one entry per machine.'
    0
  end

  def show(tty, store, seed)
    secret = ApprovalConsole::Base32.encode(seed)
    label = store.label.to_s.gsub(/[^A-Za-z0-9._-]/, '-')
    tty.print(ALT_ON)
    tty.puts 'TOTP secret for this machine (any RFC 6238 app: SHA-1, 6 digits, 30 s).'
    tty.puts 'Type it into your app; it is shown once.'
    tty.puts ''
    tty.puts "  secret: #{secret}"
    tty.puts "  uri:    otpauth://totp/cf:#{label}?secret=#{secret}&issuer=cf"
    tty.puts ''
    tty.print 'Press Enter when saved: '
    tty.flush
    tty.gets
  ensure
    tty.print("\e[2J\e[H#{ALT_OFF}")
    tty.flush
  end

  # Read-only: the scope, release and console profile checks `request --type
  # autopilot` runs, one line each. Exit 0 when all pass, else 2.
  def preflight(args, ctx)
    opts = {}
    OptionParser.new do |o|
      o.on('--type TYPE') { |value| opts[:type] = value }
      o.on('--scope LIST') { |value| opts[:scope] = value }
      o.on('--repo PATH') { |value| opts[:repo] = value }
      o.on('--approver ID') { |value| opts[:approver] = value }
    end.parse!(args.dup)
    return usage(ctx.stderr) unless opts[:type] == 'autopilot'

    unrouted = route!(ctx, File.expand_path(opts[:repo] || Dir.pwd), approver: opts[:approver])
    checks = { 'scope' => autopilot_scope_refusal(opts), 'release' => release_scope_refusal(opts, ctx),
               'console profile' => unrouted || profile_refusal(ctx) }
    checks.each { |name, problem| ctx.stdout.puts "#{name}: #{problem ? "refused: #{problem}" : 'ok'}" }
    checks.values.any? ? 2 : 0
  rescue OptionParser::ParseError
    usage(ctx.stderr)
  end

  def status(args, ctx, now)
    opts = route_opts(args)
    unrouted = route!(ctx, opts[:repo], approver: opts[:approver])
    return refuse(ctx.stderr, 'status', unrouted) if unrouted && opts[:approver]

    store = ctx.store
    stdout = ctx.stdout
    info = store.status(now: now)
    report = ApprovalConsole::HostHealth.check(store: store)
    stdout.puts "enrolled: #{info[:enrolled] ? 'yes' : 'no (run totp-enroll from a real terminal)'}"
    stdout.puts "machine: #{info[:machine_id]}" if info[:machine_id]
    stdout.puts "last accepted step: #{info[:last_step] || 'none'}"
    stdout.puts "locked until: #{info[:locked_until].iso8601}" if info[:locked_until]
    stdout.puts "console: #{unrouted || (info[:console_configured] ? store.base_url : 'not configured (terminal only)')}"
    routed, listed, match = console_profile(ctx)
    stdout.puts "console profile: #{routed || 'none'} (repo pin #{listed.empty? ? 'none' : listed.join(', ')}) #{match ? 'match' : 'MISMATCH'}"
    stdout.puts CfVersionCheck.line(home: Dir.home, now: now, ls_remote: ctx.io.fetch(:ls_remote) { CfVersionCheck.method(:ls_remote) })
    stdout.puts "pending sync: #{info[:pending]}"
    stdout.puts "conflicts: #{info[:conflicts]}" if info[:conflicts].positive?
    consoles_report(store, info, stdout, approver_labels(ctx))
    store.half_enrolled.each { |rp| stdout.puts "  #{rp} not enrolled yet; it has a code here, run enroll for it again" }
    stdout.puts "host: #{report.degraded? ? "degraded (#{report.reasons.join('; ')}); prod-op, carve-out, money, release and override are refused" : 'ok'}"
    0
  rescue OptionParser::ParseError
    usage(ctx.stderr)
  end

  # { rpId => approver id } as the repo lists them; display only.
  def approver_labels(ctx)
    ctx.repo_authority&.policy&.approvers.to_a.to_h { |entry| [ entry.rp_id, entry.id ] }
  rescue ChangePolicy::InvalidApprovers
    {}
  end

  # One line per enrolled console: rpId, URL and queue, marking the default,
  # the one this repo uses and the listed approver id.
  def consoles_report(store, info, stdout, labels = {})
    return if info[:consoles].empty?

    stdout.puts "consoles: #{info[:consoles].size}"
    info[:consoles].each do |rp|
      view = store.for_console(rp)
      marks = [ (rp == info[:default_console] ? 'default' : nil), (rp == store.console_id ? 'this repo' : nil),
                ([ nil, 'default' ].include?(labels[rp]) ? nil : "approver #{labels[rp]}") ].compact
      stdout.puts "  #{rp} #{view.base_url} pending #{view.unsynced.size}#{marks.empty? ? '' : " (#{marks.join(', ')})"}"
      stdout.puts "    receipt key #{ApprovalConsole::LocalStore.key_fingerprint(view.pins['receipt_public_key']) || 'unreadable'}"
      stdout.puts "    code #{code_state(view.own_code)}"
    end
  end

  # Which app entry a console takes, and whether a change to it is unfinished.
  def code_state(own)
    state = own.exist? ? "own (#{own.label})" : 'shared'
    own.unfinished? ? "#{state}; change unfinished, run totp-rotate for it again" : state
  rescue ApprovalConsole::OwnCode::Unreadable
    'unreadable; run totp-rotate for it'
  end

  # Rewrites the store layout, so it is human-only like enroll. Reads never
  # migrate: an unmigrated store keeps working as one console.
  def migrate(ctx)
    refusal = human_only_refusal(ctx.stdin, ctx.env, ctx.parents)
    return refuse(ctx.stderr, 'migrate', refusal) if refusal
    return refuse(ctx.stderr, 'migrate', 'this machine has no TOTP seed') unless ctx.store.enrolled?

    moved = ctx.store.migrate!
    ctx.stderr.puts(moved ? "[approval_console] moved the #{moved} enrollment into consoles/#{moved}/." : '[approval_console] nothing to migrate.')
    0
  end

  def unlock(store, stdin, stderr, env, parents)
    refusal = human_only_refusal(stdin, env, parents)
    return refuse(stderr, 'unlock', refusal) if refusal

    reason = if store.console_configured?
               'unlock needs a passkey approval from the console, which is not available in this release'
    else
               'a terminal-only install has no manual unlock; wait for the lockout to expire (15 minutes, doubling, at most 24 hours)'
    end
    refuse(stderr, 'unlock', reason)
  end

  # Human-only verbs need a real TTY on stdin and no agent harness.
  def human_only_refusal(stdin, env, parents)
    return 'this must be run from a real terminal, not scripted or piped' unless stdin.tty?
    return 'an agent harness is running this command; run it yourself in a terminal' if agent?(env, parents)

    nil
  end

  def agent?(env, parents)
    AGENT_ENV.any? { |name| !env[name].to_s.empty? } || parents.call.any? { |name| name.match?(AGENT_PROCESS) }
  end

  def refuse(stderr, verb, reason, code: 2)
    stderr.puts "[approval_console] refusing #{verb}: #{reason}."
    code
  end

  def wait_code(result)
    { denied: EXIT_DENIED, expired: EXIT_EXPIRED }.fetch(result.outcome, 2)
  end

  def open_tty
    File.open('/dev/tty', 'r+')
  rescue SystemCallError
    nil
  end

  # Command names up the parent process chain, nearest first. Empty when ps
  # is unavailable.
  def parent_names
    names = []
    pid = Process.ppid
    8.times do
      out, status = Open3.capture2('ps', '-o', 'ppid=,comm=', '-p', pid.to_s, err: File::NULL)
      break unless status.success?

      ppid, comm = out.strip.split(' ', 2)
      names << File.basename(comm.to_s)
      break if ppid.to_i <= 1

      pid = ppid.to_i
    end
    names
  rescue SystemCallError
    []
  end
end

require_relative 'approval_console/enroll'
require_relative 'approval_console/prod_pins'
require_relative 'approval_console/rotate'

exit(ApprovalConsoleCli.run(ARGV)) if __FILE__ == $PROGRAM_NAME
