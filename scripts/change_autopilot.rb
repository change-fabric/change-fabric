#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'json'
require 'optparse'
require 'time'
require_relative 'approval_console/canonical'
require_relative 'approval_console/local_store'
require_relative 'approval_console/route'
require_relative 'approval_console/standing_receipt'
require_relative 'change_autopilot_store'
require_relative 'change_prod_autopilot_ref'
require_relative 'cf_project_identity'
require_relative 'model_roles'
require_relative 'tap_ledger'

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
#   - the receipt verifies, for this machine, against the authoritative approvers;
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
  # The files that make CI proof: the workflows, the test runners and hooks,
  # and the readers of CI and remote receipts. A window never waives a PR that
  # changes one (owner decision 19 narrows D1a): it always needs a
  # phone-tapped carve-out receipt. A `dir/**` entry matches at any depth.
  # The test-proof files (the runners, the cache, the Rakefile's -r preloads,
  # the gems, the test manifest) and the files that define this list, its
  # checks and the policy they read, so a window can never widen its own
  # reach. In a repo whose base policy has an admin_bypass block these are
  # pinned carve-outs whatever carve_out_paths says (see pinned), so a window
  # can't first strip one from the list and then change it. A test ties the
  # preloads to the Rakefile.
  # Decision 23: everything the guard and the CI verdict load (the require
  # closure of required_ci, change_merge_guard, change_autopilot, change_pr_facts
  # and change_policy). A test recomputes it, so a new require fails CI.
  GUARD_CLOSURE = %w[scripts/approval_console/** scripts/cf_provider_registry.rb scripts/cf_secret_store.rb
                     scripts/cf_state.rb scripts/change_approval_store.rb scripts/change_apps.rb
                     scripts/change_backup_probe_gen.rb scripts/change_carve_out_store.rb
                     scripts/change_case_result.rb scripts/change_command_config.rb scripts/change_config.rb
                     scripts/change_delivery_schema.rb scripts/change_docker.rb scripts/change_env.rb
                     scripts/change_findings.rb scripts/change_flake_triage.rb scripts/change_flow_compiler.rb
                     scripts/change_flow_selector.rb scripts/change_frontmatter.rb scripts/change_gate_store.rb
                     scripts/change_grant_store.rb scripts/change_lane.rb scripts/change_lane_testcases_playwright.rb
                     scripts/change_local_tls.rb scripts/change_override_store.rb scripts/change_process.rb
                     scripts/change_prod_autopilot_ref.rb scripts/change_prod_claim.rb scripts/change_prod_classes.rb
                     scripts/change_prod_envelope.rb scripts/change_prod_gate.rb scripts/change_prod_runner_gen.rb
                     scripts/change_prod_schema.rb scripts/change_prod_store.rb scripts/change_receipt_store.rb
                     scripts/change_reconcile_gen.rb scripts/change_release_store.rb
                     scripts/change_run_script_store.rb scripts/change_schedule_config.rb scripts/change_schema.rb
                     scripts/change_sha_record.rb scripts/change_suite.rb scripts/change_suite_schema.rb
                     scripts/change_testcases_evidence.rb scripts/change_trust.rb scripts/change_trust_files.rb
                     scripts/contributors_team.rb scripts/docker_doctrine_guard.rb scripts/emit_digest.rb
                     scripts/execution_config_schema.rb scripts/figma_url.rb scripts/guarded_command.rb
                     scripts/merge_mode_slug.rb scripts/model_roles.rb scripts/path_canon.rb scripts/review_key.rb
                     scripts/shell_git.rb scripts/tap_ledger.rb scripts/tracker_policy.rb].freeze

  NEVER_WAIVED = (%w[.github/workflows/** Rakefile scripts/test_shards.rb scripts/ci_local.rb scripts/ready_bar.rb
                    scripts/changed_tests.rb .githooks/** scripts/required_ci.rb
                    .github/cf-prod-approval-credentials.json .github/cf-prod/scripts/**
                    scripts/suite_pass_cache.rb scripts/test_manifest.rb scripts/test_run.rb
                    test/run_report.rb test/test_caps.rb test/git_fixture.rb test/hang_watchdog.rb
                    test/home_fixture.rb test/isolation_check.rb
                    scripts/change_autopilot*.rb scripts/change_merge_guard.rb scripts/change_pr_facts.rb
                    CHANGE.md scripts/change_policy.rb Gemfile Gemfile.lock test/manifest.yml
                    scripts/triage/command.rb scripts/triage/gh_live.rb scripts/change_gate_check.rb
                    scripts/merge_command.rb scripts/hook_event.rb scripts/cf_project_identity.rb
                    test/change_autopilot_test.rb test/test_helpers.rb test/require_docker.rb test/enroll_helpers.rb test/pulse_helper.rb
                    test/secret_intake_helpers.rb test/support/phone_console.rb test/support/bounded_command.rb
                    test/imagegen_helpers.rb package.json package-lock.json
                    site/package.json site/package-lock.json .rubocop.yml config/**
                    test/change_merge_guard*_test.rb test/change_policy*_test.rb test/ready_bar*_test.rb
                    test/required_ci*_test.rb] + GUARD_CLOSURE).freeze

  Active = Struct.new(:id, :repo, :scope_list, :expires_at, :narrowing, :approver, keyword_init: true) do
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
  Renewal = Struct.new(:id, :gates, :narrowing, :ends_at, :ends_within_lead, :covered, :pending, :backoff_until, :renewable, :approver,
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
  # policy file outside LOCKED_PATHS (a registered app config still taps)
  # and no NEVER_WAIVED file. The guard and the request path both ask this;
  # neither keeps a copy.
  def self.carve_out_waivable?(policy, files, pr_repo:, root:)
    return false if files.any? { |file| policy.policy_file?(file) && !locked_path?(file) }
    return false if pinned(policy, files).any?

    pr_repo == CfProjectIdentity.for(root).id
  end

  # The files in `files` a window never waives under `policy`, in order: the
  # NEVER_WAIVED ones when the policy has an admin_bypass block (pinned
  # carve-outs, listed or not), else only those it carves out. A repo with no
  # admin_bypass block is unaffected. The guard and carve_out_waivable? share it.
  def self.pinned(policy, files)
    matches = never_waived(files)
    policy.admin_bypass_block? ? matches : matches.select { |file| policy.carve_out?(file) }
  end

  # The files in `files` matching NEVER_WAIVED, in order.
  def self.never_waived(files)
    files.select do |file|
      NEVER_WAIVED.any? do |glob|
        # The bare directory counts too: a symlink or file put in its place
        # would otherwise escape the trailing-slash prefix.
        if glob.end_with?('/**')
          dir = glob.delete_suffix('/**')
          next file.to_s == dir || file.to_s.start_with?("#{dir}/")
        end

        File.fnmatch?(glob, file.to_s, File::FNM_PATHNAME | File::FNM_DOTMATCH)
      end
    end
  end

  def self.locked_path?(path)
    LOCKED_PATHS.any? do |glob|
      glob = "#{glob}/*" if glob.end_with?('/**')
      File.fnmatch?(glob, path.to_s, File::FNM_PATHNAME | File::FNM_DOTMATCH | File::FNM_EXTGLOB)
    end
  end

  attr_reader :rejected

  def initialize(project: Dir.pwd, store: ApprovalConsole::LocalStore.new, autopilots: ChangeAutopilotStore.new, now: Time.now,
                 project_id: nil, approvers: :authoritative)
    @project = project
    @project_id = project_id
    @store = store
    @autopilots = autopilots
    @now = now
    @receipts = ApprovalConsole::StandingReceipt.new(project: project, store: store, now: now, approvers: approvers)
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
    active.find do |autopilot|
      autopilot.scope_list.include?(gate.to_s) && autopilot.admits?(gate, match) && ledger_sound?(autopilot.id, gate)
    end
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
                  renewable: (window.scope_list & SHORT_CEILING_GATES.keys).empty?, approver: window.approver)
    end
  end

  # The approver whose console a request from this machine goes to, or nil
  # when the repo lists none. Raises Route::Refused when there is no single one.
  def routed_approver
    listed = @receipts.approvers
    rp_id = ApprovalConsole::Route.choose(listed, nil, @store)
    listed.find { |entry| entry.rp_id == rp_id }&.id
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
    begin
      @autopilots.append_ledger(autopilot.id, { 'at' => @now.utc.iso8601, 'gate' => gate.to_s, 'guard' => guard.to_s,
                                                'command_sha256' => command && Digest::SHA256.hexdigest(command.to_s),
                                                'approver' => autopilot.approver,
                                                'detail' => detail, 'session' => session })
    rescue StandardError => e
      # No ledger row, no waiver: the action taps as it would with no window.
      warn "change_autopilot: #{gate} not waived, the waiver ledger refused the row: #{e.message}"
      return nil
    end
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

  def verify_ledger(autopilot_id) = @autopilots.verify_ledger(autopilot_id)

  # The end-of-window report for one window of this repo, ended or not. Its
  # start, end and tap counts come from the tap ledger report (phase 1's
  # metric); `taps` counts the window's own approval. Raises when this repo
  # has no receipt for the id.
  def report(autopilot_id)
    record, body = receipt(autopilot_id)
    body or raise ArgumentError, "no autopilot #{autopilot_id.to_s[0, 12]} for this repo"
    window = TapLedger.new(repo_id: project_id, change_dir: @autopilots.change_dir).report['windows'].find { |w| w['id'] == autopilot_id }
    rows = ledger(autopilot_id)
    waivers = rows.reject { |row| row['corrupt'] }.group_by { |row| row.values_at('gate', 'guard') }
                  .map { |(gate, guard), each| { 'gate' => gate, 'guard' => guard, 'count' => each.size } }
    { 'id' => autopilot_id, 'gates' => body['scope_list'], 'approver' => derived_approver(record), 'narrowing' => body.slice(*ApprovalConsole::Canonical::OPTIONAL.fetch('autopilot', [])),
      'start' => window&.fetch('start'), 'end' => window ? window['end'] : body['autopilot_expires_at'], 'ended' => @autopilots.ended?(autopilot_id),
      'waivers' => waivers, 'chain' => verify_ledger(autopilot_id).to_h.transform_keys(&:to_s),
      'taps_inside' => window && (window['taps'] - 1), 'taps' => window&.fetch('count'),
      'incomplete' => window ? window['reasons'] : [ 'no tap ledger window for this id' ] }
  end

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

  # A window whose waiver ledger does not verify covers nothing, so the
  # action goes to the phone. A torn tail past the checkpoint still covers:
  # the next append trims it.
  def ledger_sound?(autopilot_id, gate)
    verdict = verify_ledger(autopilot_id)
    return true if verdict.ok || verdict.reason == ChangeAutopilotStore::TORN_TAIL

    where = verdict.broken_line ? "line #{verdict.broken_line}: " : ''
    warn "change_autopilot: autopilot #{autopilot_id} does not cover #{gate}: its waiver ledger does not verify (#{where}#{verdict.reason})"
    false
  rescue StandardError => e
    warn "change_autopilot: autopilot #{autopilot_id} does not cover #{gate}: its waiver ledger cannot be read (#{e.class}: #{e.message})"
    false
  end

  # The signed body of this repo's receipt whose body hash is the id, verified
  # or not: a report reads what the store holds, as the tap ledger does.
  def receipt(autopilot_id)
    @autopilots.all.each do |record|
      body = ApprovalConsole::StandingReceipt.body_of(record, 'autopilot')
      next unless body && record['repo'] == project_id && body['repo'] == project_id

      return [ record, body ] if ApprovalConsole::Canonical.body_sha256(record['proof']['body']) == autopilot_id
    end
    nil
  end

  # nil when the receipt does not verify here.
  def derived_approver(record)
    @receipts.verification_problem(record['proof'])
    @receipts.approver_id
  end

  def load(record, index)
    body = ApprovalConsole::StandingReceipt.body_of(record, 'autopilot')
    id = body ? ApprovalConsole::Canonical.body_sha256(record['proof']['body']) : "record-#{index}"
    reason = body ? problem(record, body, id) : 'malformed'
    return Active.new(id: id, repo: body['repo'], scope_list: body['scope_list'], expires_at: Time.iso8601(body['autopilot_expires_at']),
                          narrowing: body.slice(*ApprovalConsole::Canonical::OPTIONAL.fetch('autopilot', [])),
                          approver: @receipts.approver_id) unless reason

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
# `ledger ID --verify` checks the waiver ledger's chain and checkpoint (exit 6
# when broken); `report ID [--json]` is the end-of-window report, which `end`
# also prints for each window it ends.
class ChangeAutopilotCLI
  USAGE = 'usage: change_autopilot.rb status [--json] | end [--reason TEXT] | ledger [ID] | ledger ID --verify | report ID [--json] | ' \
          'renew-check [--lead 12h] [--json]'
  EXIT_RENEWAL_DUE = 10
  EXIT_LEDGER_BROKEN = 6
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
      o.on('--verify') { opts[:verify] = true }
    end.parse!(rest)
    autopilot ||= ChangeAutopilot.new
    case verb
    when 'status' then status(autopilot, out, opts[:json])
    when 'renew-check' then renew_check(autopilot, out, err, opts)
    when 'end' then finish(autopilot, out, err, by, opts[:reason] || 'ended early', root || CfProjectIdentity.for(Dir.pwd).root, ender)
    when 'ledger' then opts[:verify] ? verify(autopilot, out, err, rest.first) : ledger(autopilot, out, rest.first)
    when 'report' then report(autopilot, out, err, rest.first, opts[:json])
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
      { 'id' => a.id, 'approver' => a.approver, 'gates' => a.scope_list, 'ends_at' => a.expires_at.utc.iso8601, 'renewal' => renewals[a.id]&.state }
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
        out.puts "autopilot #{row['id'][0, 12]}: #{row['gates'].join(', ')}#{tags} until #{row['ends_at']} (approver #{row['approver']})"
        out.puts "  renewal due: #{renew_command(row['id'], row['approver'])}" if row['renewal'] == 'due'
      end
      waiting.each { |id| out.puts "autopilot #{id[0, 12]}: ended locally, runner not yet told (run `end` to retry)" }
    end
    0
  end

  # Names the approver, so the renewal goes to the console that approved the
  # window; a legacy approval_pins repo has only `default`.
  def self.renew_command(id, approver)
    route = [ nil, 'default' ].include?(approver) ? '' : " --approver #{approver}"
    "ruby ~/.claude/cf/bin/approval_console.rb request --type autopilot --renew #{id} --expires #{RENEW_EXPIRES}#{route} --no-wait"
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
  # Only windows approved on the console this machine routes to are listed; a
  # machine with no single routable console lists none and warns, rather than
  # renewing another approver's window. Coverage still counts every window.
  def self.renew_check(autopilot, out, err, opts)
    lead = parse_lead(opts[:lead])
    renewals = routed_renewals(autopilot, autopilot.renewals(lead: lead), err)
    due = renewals.select(&:due)
    if opts[:json]
      out.puts JSON.generate('windows' => renewals.map { |r| renewal_row(r) }, 'due' => due.map(&:id))
    else
      out.puts 'no autopilot is active for this repo' if renewals.empty?
      renewals.each { |r| out.puts renewal_line(r) }
      due.each { |r| out.puts renew_command(r.id, r.approver) }
    end
    due.empty? ? 0 : EXIT_RENEWAL_DUE
  end

  def self.routed_renewals(autopilot, renewals, err)
    return renewals if renewals.empty?

    routed = autopilot.routed_approver
    renewals.select { |renewal| renewal.approver == routed }
  rescue ApprovalConsole::Route::Refused => e
    err.puts "change_autopilot: renew-check skipped #{renewals.size} window(s): #{e.message}"
    []
  end

  def self.renewal_row(renewal)
    { 'id' => renewal.id, 'gates' => renewal.gates, 'ends_at' => renewal.ends_at.utc.iso8601, 'state' => renewal.state,
      'due' => renewal.due, 'command' => renewal.due ? renew_command(renewal.id, renewal.approver) : nil }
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
    ids.each { |id| report(autopilot, out, err, id, false) }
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

  # Exit 0 when the chain and checkpoint hold, 6 naming the first broken line
  # or the checkpoint mismatch, 2 for a missing or malformed id.
  def self.verify(autopilot, out, err, id)
    verdict = autopilot.verify_ledger(id.to_s)
    out.puts chain_line(verdict.to_h.transform_keys(&:to_s))
    verdict.ok ? 0 : EXIT_LEDGER_BROKEN
  rescue ArgumentError => e
    err.puts "change_autopilot: #{e.message}"
    2
  end

  def self.chain_line(chain)
    prefix = chain['unchained'].to_i.positive? ? ", unchained prefix: #{chain['unchained']} rows" : ''
    return "chain ok: #{chain['rows']} rows#{prefix}, last row_sha256 #{chain['last_row_sha256'] || 'none'}" if chain['ok']
    return "chain broken at line #{chain['broken_line']}: #{chain['reason']}" if chain['broken_line']

    "chain broken: #{chain['reason']}"
  end

  # Prints the window report; 1 when this repo has no such window.
  def self.report(autopilot, out, err, id, json)
    result = autopilot.report(id.to_s)
    out.puts(json ? JSON.generate(result) : report_lines(result))
    0
  rescue StandardError => e
    err.puts "change_autopilot: report failed: #{e.message}"
    1
  end

  def self.report_lines(result)
    narrowing = result['narrowing'].map { |key, value| " (#{key}: #{Array(value).join(', ')})" }.join
    waivers = result['waivers'].map { |row| "#{row['gate']}/#{row['guard']} #{row['count']}" }
    taps = result['incomplete'].empty? ? result['taps'].to_s : "incomplete (#{result['incomplete'].join('; ')})"
    [ "autopilot #{result['id']}: #{result['gates'].join(', ')}#{narrowing}",
      "  window: #{result['start'] || 'unknown'} to #{result['end']}#{result['ended'] ? ' (ended)' : ''}",
      "  waivers: #{waivers.empty? ? 'none' : waivers.join(', ')}",
      "  #{chain_line(result['chain'])}",
      "  console taps inside the window: #{result['taps_inside'] || 'unknown'}",
      "  taps for this window: #{taps}",
      "  approver: #{result['approver'] || 'unverified'}" ]
  end
end

exit(ChangeAutopilotCLI.run(ARGV)) if __FILE__ == $PROGRAM_NAME
