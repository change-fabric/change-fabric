#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'json'
require 'optparse'
require 'time'
require_relative 'approval_console/canonical'
require_relative 'approval_console/local_store'
require_relative 'approval_console/standing_receipt'
require_relative 'change_autopilot_store'
require_relative 'change_prod_autopilot_ref'
require_relative 'cf_project_identity'
require_relative 'model_roles'

# Autopilot: a phone-approved, time-boxed receipt that lets agents on one repo,
# on one machine, skip the approval gates it lists until its signed end. It is
# a separate axis from merge modes and doctrine levels: it never reads or
# changes the merge mode, and no merge mode opens or extends it.
#
# The guards ask `ChangeAutopilot.waive!(gate, ...)` only on a would-deny path;
# a true answer means allow, and a ledger row records the waiver. The locked
# core never asks: secrets, image/v* tags, change_override and
# CF_ALLOW_UNGATED_MERGE, and force-push to trunk. The `release` scope lets the
# tag guard skip the per-tag phone tap for skills, spec, site and app tags.
#
# An autopilot covers a gate only when all of these hold (StandingReceipt plus):
#   - the receipt verifies, for this machine, against the authoritative pins;
#   - the signed repo is this project and the record's repo; the file's id is
#     the body hash;
#   - now is before autopilot_expires_at (lazy expiry: checked on every call);
#   - no <id>.ended tombstone exists;
#   - the gate is in the signed scope_list.
# Any error means not covered.
class ChangeAutopilot
  GATES = ApprovalConsole::Canonical::AUTOPILOT_GATES
  # The guards, the autopilot code and CHANGE.md. An active carve_out grant
  # waives their merge tap too (owner decision D1a, logged per waiver); the
  # merge guard uses the list to tell CHANGE.md from other policy files.
  LOCKED_PATHS = %w[CHANGE.md install.rb scripts/*guard*.rb scripts/change_autopilot*.rb scripts/change_*_store.rb
                    scripts/review_gate.rb scripts/change_gate_check.rb scripts/change_policy.rb scripts/cf_host_hook.rb
                    scripts/approval_console*.rb scripts/approval_console/** approval_console/**
                    .github/workflows/release-*.yml .github/workflows/bump-tap-formula.yml .github/workflows/cf-prod.yml].freeze

  Active = Struct.new(:id, :repo, :scope_list, :expires_at, :narrowing, keyword_init: true) do
    # Tag families a release scope is narrowed to, or nil for every family.
    def release_tags = narrowing && narrowing['release_tags']

    # Whether this window admits the request. Only `release_tags` narrows
    # today, and only the release gate: a narrowed window admits a tag whose
    # family it lists and nothing else (a tag with no family never matches).
    def admits?(gate, match)
      return true unless gate.to_s == 'release' && release_tags

      !match[:release_tag].nil? && release_tags.include?(match[:release_tag])
    end
  end

  # A gate here has a short signed ceiling (gate => seconds) and is granted
  # deliberately each time: a window listing one is never renewed.
  SHORT_CEILING_GATES = ApprovalConsole::Canonical::AUTOPILOT_GATE_MAX_LIFETIME
  RENEW_LEAD = 12 * 3600
  RENEW_BACKOFF = 3 * 3600

  # One renewal question, for one active window. `due` is the only actionable
  # state; the others say why a window needs nothing now.
  Renewal = Struct.new(:id, :gates, :narrowing, :ends_at, :ends_within_lead, :covered, :pending, :backoff_until, :renewable,
                       keyword_init: true) do
    def due = ends_within_lead && renewable && !covered && !pending && backoff_until.nil?

    def state
      return 'not renewable' unless renewable
      return 'covered' if covered
      return 'pending' if pending
      return 'backoff' if backoff_until
      ends_within_lead ? 'due' : 'ok'
    end
  end

  def self.covers?(gate, project: Dir.pwd, now: Time.now)
    new(project: project, now: now).covers?(gate)
  rescue StandardError
    false
  end

  # The autopilot id that waived `gate` (and logged it), or nil. Never raises.
  def self.waive!(gate, project: Dir.pwd, now: Time.now, **row)
    new(project: project, now: now).waive!(gate, **row)
  rescue StandardError
    nil
  end

  # The merge guard's pure decision whether a carve_out window may stand in
  # for a PR's tap: the PR belongs to `root`'s own repo, and it changes no
  # policy file outside LOCKED_PATHS (a registered app config still taps).
  # The guard and the request path both ask this; neither keeps a copy.
  def self.carve_out_waivable?(policy, files, pr_repo:, root:)
    return false if files.any? { |file| policy.policy_file?(file) && !locked_path?(file) }

    pr_repo == CfProjectIdentity.for(root).id
  end

  def self.locked_path?(path)
    LOCKED_PATHS.any? do |glob|
      glob = "#{glob}/*" if glob.end_with?('/**')
      File.fnmatch?(glob, path.to_s, File::FNM_PATHNAME | File::FNM_DOTMATCH | File::FNM_EXTGLOB)
    end
  end

  attr_reader :rejected

  def initialize(project: Dir.pwd, store: ApprovalConsole::LocalStore.new, autopilots: ChangeAutopilotStore.new, now: Time.now,
                 project_id: nil, pins: :authoritative)
    @project = project
    @project_id = project_id
    @store = store
    @autopilots = autopilots
    @now = now
    @receipts = ApprovalConsole::StandingReceipt.new(project: project, store: store, now: now, pins: pins)
    @rejected = {}
  end

  def active
    @rejected = {}
    @autopilots.all.each_with_index.filter_map { |record, index| load(record, index) }
  end

  # The one coverage predicate guards and the request path share: the first
  # active window that lists the gate and admits `match` (for the release
  # gate, `release_tag: family`). With several, any one that admits is enough.
  def covering(gate, **match)
    active.find { |autopilot| autopilot.scope_list.include?(gate.to_s) && autopilot.admits?(gate, match) }
  end

  # One entry per active window, judged on its own: a window is covered when
  # another active window with the same gates and narrowing fields ends past
  # the lead. A renewal is pending until its request window closes, then the
  # next one waits out the back-off.
  def renewals(lead: RENEW_LEAD)
    windows = active
    windows.map do |window|
      marker = @autopilots.renewal(window.id)
      Renewal.new(id: window.id, gates: window.scope_list, narrowing: window.narrowing, ends_at: window.expires_at,
                  ends_within_lead: window.expires_at <= @now + lead, covered: covered?(window, windows, lead),
                  pending: renewal_pending?(marker), backoff_until: backoff_until(marker),
                  renewable: (window.scope_list & SHORT_CEILING_GATES.keys).empty?)
    end
  end

  # The marker a successful renewal request left, keyed by the window id.
  def mark_renewal!(window_id, request_id:, expires_at:)
    @autopilots.mark_renewal(window_id, request_id: request_id, expires_at: expires_at, at: @now)
  end

  def covers?(gate)
    !covering(gate).nil?
  rescue StandardError
    false
  end

  # A Haiku session (doctrine tier strict by default) never takes a waiver.
  def waive!(gate, guard:, detail: nil, command: nil, session: nil, match: {})
    return nil unless ModelRoles.autopilot_eligible?(session)

    autopilot = covering(gate, **match) or return nil
    @autopilots.append_ledger(autopilot.id, { 'at' => @now.utc.iso8601, 'gate' => gate.to_s, 'guard' => guard.to_s,
                                              'command_sha256' => command && Digest::SHA256.hexdigest(command.to_s),
                                              'detail' => detail, 'session' => session })
    autopilot.id
  rescue StandardError
    nil
  end

  # Tombstones every active autopilot for this repo; returns their ids.
  def end!(by:, reason:)
    active.map do |autopilot|
      @autopilots.mark_pending(autopilot.id, repo: project_id, by: by, reason: reason)
      @autopilots.end!(autopilot_id: autopilot.id, by: by, reason: reason, at: @now)
      autopilot.id
    end
  end

  def ledger(autopilot_id) = @autopilots.ledger(autopilot_id)

  # Ended here, but the prod runner has not confirmed its end marker.
  def unannounced = @autopilots.pending(repo: project_id)

  # Where it was published to the prod runner from, or nil if it never was.
  def published_root(autopilot_id) = @autopilots.published_root(autopilot_id)

  def told!(autopilot_id) = @autopilots.clear_pending(autopilot_id)

  private

  def covered?(window, windows, lead)
    windows.any? do |other|
      other.id != window.id && other.scope_list == window.scope_list && other.narrowing == window.narrowing &&
        other.expires_at > @now + lead && other.expires_at > window.expires_at
    end
  end

  def renewal_pending?(marker) = !marker.nil? && marker[:expires_at] > @now

  def backoff_until(marker)
    return nil if marker.nil? || renewal_pending?(marker)

    limit = marker[:at] + RENEW_BACKOFF
    limit > @now ? limit : nil
  end

  def project_id = @project_id ||= CfProjectIdentity.for(@project).id

  def load(record, index)
    body = ApprovalConsole::StandingReceipt.body_of(record, 'autopilot')
    id = body ? ApprovalConsole::Canonical.body_sha256(record['proof']['body']) : "record-#{index}"
    reason = body ? problem(record, body, id) : 'malformed'
    return Active.new(id: id, repo: body['repo'], scope_list: body['scope_list'], expires_at: Time.iso8601(body['autopilot_expires_at']),
                          narrowing: body.slice(*ApprovalConsole::Canonical::OPTIONAL.fetch('autopilot', []))) unless reason

    @rejected[id] = reason
    nil
  end

  def problem(record, body, id)
    return 'wrong-project' unless body['repo'] == project_id && record['repo'] == body['repo']
    return 'tampered' unless record['autopilot_id'] == id
    return 'ended' if @autopilots.ended?(id)
    return 'unverified' if @receipts.verification_problem(record['proof'])

    @receipts.time_problem(record['proof'], body, 'autopilot_expires_at')
  end
end

# CLI. `status [--json]`, `end [--reason TEXT]`, `ledger [ID]`, `renew-check
# [--lead 12h] [--json]`. There is no verb that opens or extends an autopilot:
# that is a new phone request. `renew-check` only reads; it prints the request
# command for each window that is due and exits 10 when there is one (`status`
# only reports a due window and exits 0). The lead is at most 12h.
class ChangeAutopilotCLI
  USAGE = 'usage: change_autopilot.rb status [--json] | end [--reason TEXT] | ledger [ID] | renew-check [--lead 12h] [--json]'
  EXIT_RENEWAL_DUE = 10
  RENEW_EXPIRES = '72h'
  EXPIRED_NOTICE = 'the autopilot window expired and covers nothing now. An autopilot cannot be extended: ' \
                   'request a new one with `ruby ~/.claude/cf/bin/approval_console.rb request --type autopilot ' \
                   "--scope review,run_script --expires 2h --summary 'renew autopilot' --no-wait` (adjust --scope to the " \
                   'gates you need), then approve it on the phone.'

  def self.run(argv, out: $stdout, err: $stderr, autopilot: nil, by: ENV['USER'] || 'agent', root: nil, ender: ChangeProdAutopilotRef.method(:publish_end))
    verb, *rest = argv
    opts = {}
    OptionParser.new do |o|
      o.on('--json') { opts[:json] = true }
      o.on('--reason TEXT') { |value| opts[:reason] = value }
      o.on('--lead DURATION') { |value| opts[:lead] = value }
    end.parse!(rest)
    autopilot ||= ChangeAutopilot.new
    case verb
    when 'status' then status(autopilot, out, opts[:json])
    when 'renew-check' then renew_check(autopilot, out, opts)
    when 'end' then finish(autopilot, out, err, by, opts[:reason] || 'ended early', root || CfProjectIdentity.for(Dir.pwd).root, ender)
    when 'ledger' then ledger(autopilot, out, rest.first)
    else
      err.puts USAGE
      2
    end
  rescue OptionParser::ParseError => e
    err.puts "change_autopilot: #{e.message}"
    err.puts USAGE
    2
  end

  def self.status(autopilot, out, json)
    active = autopilot.active
    renewals = autopilot.renewals.to_h { |renewal| [ renewal.id, renewal ] }
    rows = active.map do |a|
      { 'id' => a.id, 'gates' => a.scope_list, 'ends_at' => a.expires_at.utc.iso8601, 'renewal' => renewals[a.id]&.state }
        .merge(a.release_tags ? { 'release_tags' => a.release_tags } : {})
    end
    waiting = autopilot.unannounced.map { |row| row['id'] }
    if json
      out.puts JSON.generate('autopilot' => rows, 'rejected' => autopilot.rejected, 'ended_runner_not_told' => waiting)
    else
      out.puts 'no autopilot is active for this repo' if rows.empty?
      out.puts EXPIRED_NOTICE if rows.empty? && autopilot.rejected.value?('expired')
      rows.each do |row|
        tags = row['release_tags'] ? " (release tags: #{row['release_tags'].join(', ')})" : ''
        out.puts "autopilot #{row['id'][0, 12]}: #{row['gates'].join(', ')}#{tags} until #{row['ends_at']}"
        out.puts "  renewal due: #{renew_command(row['id'])}" if row['renewal'] == 'due'
      end
      waiting.each { |id| out.puts "autopilot #{id[0, 12]}: ended locally, runner not yet told (run `end` to retry)" }
    end
    0
  end

  def self.renew_command(id)
    "ruby ~/.claude/cf/bin/approval_console.rb request --type autopilot --renew #{id} --expires #{RENEW_EXPIRES} --no-wait"
  end

  def self.parse_lead(text)
    return ChangeAutopilot::RENEW_LEAD if text.nil?

    match = text.to_s.strip.match(/\A(\d+)([smhd]?)\z/) or raise OptionParser::InvalidArgument, "--lead #{text}"
    seconds = match[1].to_i * { '' => 1, 's' => 1, 'm' => 60, 'h' => 3600, 'd' => 86_400 }.fetch(match[2])
    # The request judges every window by the default lead, so a longer one
    # would print commands the request refuses.
    raise OptionParser::InvalidArgument, "--lead #{text} is over the default #{ChangeAutopilot::RENEW_LEAD / 3600}h" if seconds > ChangeAutopilot::RENEW_LEAD

    seconds
  end

  # Judges every window on its own. Exit 0 when none is due, 10 when one is.
  def self.renew_check(autopilot, out, opts)
    lead = parse_lead(opts[:lead])
    renewals = autopilot.renewals(lead: lead)
    due = renewals.select(&:due)
    if opts[:json]
      out.puts JSON.generate('windows' => renewals.map { |r| renewal_row(r) }, 'due' => due.map(&:id))
    else
      out.puts 'no autopilot is active for this repo' if renewals.empty?
      renewals.each { |r| out.puts renewal_line(r) }
      due.each { |r| out.puts renew_command(r.id) }
    end
    due.empty? ? 0 : EXIT_RENEWAL_DUE
  end

  def self.renewal_row(renewal)
    { 'id' => renewal.id, 'gates' => renewal.gates, 'ends_at' => renewal.ends_at.utc.iso8601, 'state' => renewal.state,
      'due' => renewal.due, 'command' => renewal.due ? renew_command(renewal.id) : nil }
  end

  def self.renewal_line(renewal)
    note = renewal.backoff_until ? " (next request after #{renewal.backoff_until.utc.iso8601})" : ''
    "autopilot #{renewal.id[0, 12]}: #{renewal.gates.join(', ')} until #{renewal.ends_at.utc.iso8601}: #{renewal.state}#{note}"
  end

  # The local tombstone is the source of truth for the gates. The prod runner
  # reads its own end marker, so a failure to write it is loud and exits 1.
  def self.finish(autopilot, out, err, by, reason, root, ender)
    ids = autopilot.end!(by: by, reason: reason)
    out.puts(ids.empty? ? 'no autopilot was active' : "ended autopilot #{ids.map { |id| id[0, 12] }.join(', ')}")
    # Includes ones ended by an earlier `end` whose runner marker never landed.
    autopilot.unannounced.reduce(0) do |status, row|
      published = autopilot.published_root(row['id'])
      outcome = ender.call(root: published.nil? || published.empty? ? root : published, id: row['id'], by: row['by'] || by,
                           reason: row['reason'] || reason, published: !published.nil?)
      autopilot.told!(row['id']) if outcome.ok?
      (outcome.ok? ? out : err).puts("change_autopilot: #{outcome.note}") if outcome.note
      outcome.ok? ? status : 1
    end
  rescue StandardError => e
    err.puts "change_autopilot: end failed: #{e.message}"
    1
  end

  def self.ledger(autopilot, out, id)
    ids = id ? [ id ] : autopilot.active.map(&:id)
    ids.each { |each| autopilot.ledger(each).each { |row| out.puts JSON.generate(row.merge('autopilot' => each)) } }
    0
  end
end

exit(ChangeAutopilotCLI.run(ARGV)) if __FILE__ == $PROGRAM_NAME
