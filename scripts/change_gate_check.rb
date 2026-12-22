#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'change_apps'
require_relative 'change_approval_store'
require_relative 'cf_project_identity'
require_relative 'approval_console/proof_check'
require_relative 'change_gate_store'
require_relative 'change_override_store'
require_relative 'change_pr_facts'
require_relative 'change_trust'

# The one question both release gates ask, extracted so `change_merge_guard.rb`
# (gh pr merge into a protected branch) and `change_tag_guard.rb` (pushing a
# protected release tag) resolve "is there a passing record for this exact
# commit" identically. Everything upstream of this question differs by event
# (command surface, fact resolution, ref-to-rule matching, deny wording); only
# the final gate check is shared, so it lives here rather than in either hook.
class ChangeGateCheck
  # `root` (0.17.0) is the repo the guard is deciding for. When given, a
  # passing record must also prove its host-run steps were trusted (see
  # trust_problem); without it the check is the pre-0.17.0 question.
  #
  # `proof_level` is change_policy.require_approval_proof: 'local', 'remote',
  # or nil for the compatibility window (a missing proof only warns). An
  # invalid proof is refused at every level.
  #
  # `budget` (a ChangePrFacts::Budget) bounds the snapshot reads and parses; when
  # it runs out the check raises, so the guard denies.
  def initialize(sha:, profile:, apps: nil, root: nil, proof_level: nil, proof_store: nil, proof_approvers: nil, scope: nil, budget: nil)
    @budget = budget
    @sha = sha
    @scope = scope
    @profile = profile
    @apps = apps
    @root = root
    @proof_level = proof_level
    @proof_store = proof_store
    @proof_approvers = proof_approvers
  end

  # True when a human-recorded override covers this (sha, profile), or a
  # passing comprehensive cf:change run is on record, scoped to `apps` (0.4.0
  # monorepo mode) when given, or the unscoped 0.3.1 question otherwise, and
  # that run executed only trusted step definitions.
  def satisfied?
    return true if overridden?

    store.comprehensive_pass?(apps: @apps) && trust_problem.nil?
  end

  # nil when the recorded run's trust block covers every boot step and
  # command lane entry defined at this sha (each equal to the base branch's
  # definition or approved for this sha), else the reason. A record written
  # before 0.17.0 has no trust block and fails here whenever the sha defines
  # any such step, so a pass earned by a rewritten check cannot stand.
  def trust_problem
    return @trust_problem if defined?(@trust_problem)

    @trust_problem = @root && (record_problem || approval_proof_problem)
  end

  def record_problem
    check = -> { ChangeTrust.record_problem(root: @root, sha: @sha, record: store.read, profile: @profile, apps: @apps) }
    @budget ? ChangePrFacts.within(@budget, &check) : check.call
  end

  # nil, or why a step approval recorded for this sha has a proof that does
  # not verify (or none, once require_approval_proof is set).
  def approval_proof_problem
    proof_check.approvals_problem(ChangeApprovalStore.new(@sha).entries, repo: repo_id, sha: @sha)
  end

  # nil, or why the recorded override does not stand on its proof.
  def override_problem
    return @override_problem if defined?(@override_problem)

    @override_problem = problem_for(override_store)
  end

  def problem_for(store)
    record = store.read
    if record.nil? then nil
    elsif record.is_a?(Hash) then proof_check.override_problem(record, repo: repo_id, sha: @sha, profile: @profile, scope: record['scope'])
    else 'override record is malformed'
    end
  end

  # Missing-proof warnings collected during the compatibility window.
  def proof_warnings = proof_check.warnings

  # " (trust: <reason>)" or '', for a deny message.
  # Empty when no passing record exists at all: that case already has its own
  # wording, and a trust reason would only confuse it.
  def trust_clause
    return " (#{override_problem})" if override_problem
    return '' unless store.comprehensive_pass?(apps: @apps) && trust_problem

    " (trust: #{trust_problem})"
  end

  # Whether a human recorded an override for this (sha, profile). Exposed so a
  # caller asking a second, narrower question on top of `satisfied?` (the
  # merge guard's require_testcases check, 0.10.0) can tell a real recorded
  # pass from an override, and let the override waive that question too: it is
  # the escape hatch for the whole gate, not for part of it.
  def overridden?
    return @overridden if defined?(@overridden)

    @overridden = override_store.authorized? && override_problem.nil?
  end

  # The override record this gate's consumer may honor: its own scoped one
  # (`merge` or `tag`) when that stands on its proof, else the unscoped one, so
  # an expired scoped record never shadows a valid unscoped approval. When none
  # stands, the first recorded one is kept so the deny names its problem.
  def override_store
    @override_store ||= begin
      candidates = [ (ChangeOverrideStore.new(@sha, profile: @profile, scope: @scope) if @scope),
                     ChangeOverrideStore.new(@sha, profile: @profile) ].compact
      present = candidates.select(&:authorized?)
      present.find { |candidate| problem_for(candidate).nil? } || present.first || candidates.last
    end
  end

  # The app set this check is scoped to, or nil in single-app mode.
  attr_reader :apps

  # The subset of `apps` with no passing comprehensive entry recorded, or []
  # in single-app mode (where `apps` is nil and the question is unscoped).
  def missing_apps
    return [] unless @apps

    store.missing_apps(@apps)
  end

  # " for app(s): a, b", or '' in single-app mode. Named so a deny message can
  # be built without the caller re-deriving it from `missing_apps`.
  def missing_apps_clause
    return '' unless @apps

    " for app(s): #{missing_apps.join(', ')}"
  end

  # CLI flags (`--profile X --app a --app b`) a rerun would need to close the
  # gap this check found, or [] when nothing beyond a bare rerun is required.
  def flags
    flags = []
    flags << "--profile #{@profile}" if @profile
    flags << "--app #{missing_apps.join(' --app ')}" if @apps
    flags
  end

  def store
    @store ||= ChangeGateStore.new(@sha, profile: @profile)
  end

  def proof_check
    @proof_check ||= ApprovalConsole::ProofCheck.new(level: @proof_level, approvers: @proof_approvers, **({ store: @proof_store }.compact))
  end

  def repo_id = CfProjectIdentity.for(@root || Dir.pwd).id

  # The app names (0.4.0) a passing gate record must cover for a promotion
  # rule, or nil in single-app mode (where `satisfied?` asks its original,
  # unscoped question). Registry read failures fail open (nil, meaning "do
  # not scope by app") rather than deny a promotion this check cannot
  # actually evaluate. An oversized CHANGE.md raises instead: unscoped, a pass
  # for one app would satisfy a rule that needs them all.
  def self.required_apps(root, apps_from_rule)
    registry = ChangeAppRegistry.load(File.join(root, 'CHANGE.md'))
    return nil unless registry.multi_app?

    apps_from_rule || registry.enabled_entries.map(&:name)
  rescue ChangeFrontmatter::TooLarge
    raise
  rescue StandardError
    nil
  end

  # Whether the gate applies at all to this event (0.14.0). `kind` is
  # :pr_merge or :tag. A tag publish is always a promotion, so the
  # `promotion` scope never relaxes it; a PR merge is gated unless the repo
  # scopes the gate to promotions and the merge lands on trunk.
  def self.required?(policy, base:, kind:)
    return true if kind == :tag

    policy.gate_required_for_pr_merge?(base)
  end

  # CF_ALLOW_UNGATED_MERGE=1 only works if it was exported before this
  # session's own hook process started, which an agent mid-session cannot
  # arrange. The reachable path: a human runs change_override.rb themselves,
  # from their own real terminal (it refuses without one), to record an
  # auditable, sha-scoped override this class's `satisfied?` checks. Shared by
  # both guards, deliberately: one escape hatch and one override script, not a
  # second name to get wrong for tags.
  # Leads with the phone path an agent can start itself; the terminal override
  # and the session variable are the fallbacks a human arranges.
  def self.escape_note
    "To override, request Patrick's phone approval: start ruby ~/.claude/cf/bin/change_override.rb <sha> --remote " \
      "--reason '<why, at least 20 characters>' as a background task (run_in_background), post the console link it prints, " \
      'and let it record the override when the phone decides (never ask the human to type approved). ' \
      'Fallbacks: a human runs the same command without --remote from their own terminal, ' \
      'or CF_ALLOW_UNGATED_MERGE=1 was exported before this session started.'
  end
end
