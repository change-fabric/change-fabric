#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'open3'
require_relative 'hook_event'
require_relative 'change_policy'
require_relative 'change_gate_check'
require_relative 'change_pr_facts'
require_relative 'change_tag_refs'
require_relative 'guarded_command'
require_relative 'change_release_store'
require_relative 'approval_console/local_store'
require_relative 'approval_console/proof_check'
require_relative 'change_autopilot'
require_relative 'cf_project_identity'

# PreToolUse hook: gates publishing a protected release tag on a passing
# comprehensive cf:change run for its commit. Publishing is a `git push` that
# would publish a matching tag, or `gh release create`; the run must have passed
# for the exact commit the tag would point at, plus any `require_trunk_ancestor`
# / `require_prior_tag` rule the repo's CHANGE.md states. Same shape as change_merge_guard.rb, and shares
# its gate question via ChangeGateCheck: reads the Bash command text, denies
# with a reason, fails open on anything it cannot determine, bypassable the
# same way (CF_ALLOW_UNGATED_MERGE=1, or a change_override.rb record) - one
# escape hatch shared by both guards, not a second one for tags.
#
# Under `require_approval_proof: passkey` a protected tag also needs a phone
# release approval: a ChangeReleaseStore record for this repo, tag and exact
# commit whose receipt passes the release row of the claim table and is under
# 24h old now. A standing override does not waive it; the one escape hatch
# stays CF_ALLOW_UNGATED_MERGE.
#
# An active autopilot that lists `release` stands in for that per-tag phone
# approval on this repo's own tags, logging a waiver row per tag. It never
# covers `image/v*` (human-pushed) and never waives the cf:change pass or the
# ancestor and prior-tag rules; those still deny.
#
# A local `git tag` is free and private; this hook never fires on it. The
# gated moment is publication - the tag becoming visible to whatever deploys
# from it - matching change_merge_guard.rb's own trigger (a real merge, not a
# local commit). A repo with no CHANGE.md, or a CHANGE.md with no tag rules,
# is entirely unaffected.
#
# The whole check, every tag in the push included, runs under one time budget
# (the merge guard's), because a hook that times out does not block. When it
# runs out the push is denied, governed or not: which one is then unknown.
class ChangeTagGuard
  EVENT = 'PreToolUse'

  def initialize(event)
    @event = event
  end

  def emit(io = $stdout)
    return if ENV['CF_ALLOW_UNGATED_MERGE'] == '1'
    return unless @event['tool_name'] == 'Bash'
    return unless GuardedCommand.push?(command) || GuardedCommand.release_create?(command)

    reason = bounded_violation
    io.puts(JSON.generate(deny(reason))) if reason
  rescue StandardError
    nil
  end

  private

  def bounded_violation
    within_budget do
      violation
    rescue StandardError
      nil
    end
  rescue StandardError => e
    "publishing this tag could not be checked (#{e.message}); the guard fails closed. #{ChangeGateCheck.escape_note}"
  end

  def within_budget(&) = ChangePrFacts.within(budget, &)
  def budget = ChangePrFacts::Budget.new

  def command
    input = @event['tool_input']
    input.is_a?(Hash) ? input['command'].to_s : ''
  end

  # The deny reason, or nil to allow. Every branch that cannot determine the
  # facts (no repo, no CHANGE.md, no tag rules at all, an unresolvable ref)
  # fails open: an advisory guard must not wedge a release on an inability to
  # check.
  def violation
    root = repo_root or return nil
    refs, unexpandable = published_refs(root)
    return nil if refs.empty? && !unexpandable

    source = policy_source(root)
    return ambiguous_violation(root) if source == :ambiguous

    trunk = source && default_branch(source)
    policy = trunk ? base_policy(source, trunk) : :unreadable
    return broken_violation(trunk) if policy == :broken
    return unreadable_violation(root, trunk) if policy == :unreadable
    return nil if policy.nil?
    return nil if policy.protected_tag_patterns.empty?
    return unexpandable_violation(unexpandable) if unexpandable

    @source = source
    @root = root
    reasons = refs.flat_map { |tag, sha| tag_violations(policy, tag, sha, root) }
    reasons.empty? ? nil : reasons.join(' ')
  end

  # [the [tag, sha] pairs the command publishes, why they cannot be listed or nil].
  def published_refs(root)
    [ ChangeTagRefs.for_command(command, root), nil ]
  rescue ChangeTagRefs::Unexpandable => e
    [ [], e.message ]
  end

  def unexpandable_violation(problem)
    "this push may publish protected tags the guard cannot list: #{problem}. #{ChangeGateCheck.escape_note}"
  end

  # The repository this command publishes the tag to, resolved by
  # ChangePolicy::Source alone (#553): the `git push <repository>` argument
  # (a remote name or URL; the branch's push remote, else origin, when
  # absent), or `gh release create`'s --repo/-R (else the default push
  # remote). nil when the destination names no remote or URL, so a governed
  # repo fails closed on it.
  def policy_source(root)
    return release_source(root) if GuardedCommand.release_create?(command)

    destination = push_destination
    return :ambiguous if destination == :ambiguous

    ChangePolicy::Source.for_destination(root, destination)
  end

  PUSH_FLAGS = %w[
    -v --verbose -q --quiet --all --branches --mirror -d --delete --tags -n --dry-run --porcelain
    -f --force --force-if-includes --no-force-if-includes --atomic --no-atomic --signed --no-signed
    --verify --no-verify --follow-tags --no-follow-tags --thin --no-thin -u --set-upstream --prune
    --no-recurse-submodules --force-with-lease --no-force-with-lease -4 -6 --ipv4 --ipv6
    --progress --no-progress
  ].freeze
  PUSH_VALUE_OPTIONS = ChangeTagRefs::VALUE_OPTIONS
  PUSH_EQUALS_OPTIONS = %w[
    --push-option --repo --receive-pack --exec --signed --force-with-lease --recurse-submodules
  ].freeze

  # The `git push` <repository>: --repo's value, else the first positional,
  # else nil (git's default push remote). Option values are skipped, never
  # read as the destination. :ambiguous when an option before the first
  # positional is not one this parser knows, so a governed repo denies.
  def push_destination
    toks = GuardedCommand.tokens(command)
    rest = toks[(toks.index('push') + 1)..] || []
    repo = nil
    until rest.empty?
      tok = rest.shift
      return repo || rest.first if tok == '--'
      return repo || tok unless tok.start_with?('-')

      name, value = tok.split('=', 2)
      if value && PUSH_EQUALS_OPTIONS.include?(name)
        repo = value if name == '--repo'
      elsif PUSH_VALUE_OPTIONS.include?(tok)
        value = rest.shift
        repo = value if tok == '--repo'
      elsif !PUSH_FLAGS.include?(tok)
        return :ambiguous
      end
    end
    repo
  end

  def release_source(root)
    toks = GuardedCommand.tokens(command)
    idx = toks.index { |t| %w[-R --repo].include?(t) }
    value = idx ? toks[idx + 1] : toks.find { |t| t.start_with?('--repo=') }&.delete_prefix('--repo=')
    return default_release_source(root) unless value

    parts = value.sub(%r{\Ahttps?://}, '').split('/')
    parts.unshift('github.com') if parts.size == 2
    parts.size == 3 ? ChangePolicy::Source.for_identity(root, parts.map(&:downcase)) : nil
  end

  # Without --repo, gh releases to its own default repository. When
  # `gh repo set-default` names a remote other than the push remote, the
  # destination is ambiguous: :ambiguous, so a governed repo denies and asks
  # for --repo rather than guess (full gh default resolution is follow-up work).
  def default_release_source(root)
    gh_remote = ChangePolicy::Source.gh_default_remote(root)
    push_remote = ChangePolicy::Source.default_push_remote(root)
    return :ambiguous if gh_remote && gh_remote != push_remote
    # gh releases to a remote's repository, not its pushurl; when they differ,
    # the git push destination is not gh's.
    return :ambiguous if ChangePolicy::Source.split_push?(root, push_remote)

    ChangePolicy::Source.for_destination(root, nil)
  end

  def ambiguous_violation(root)
    return nil unless File.exist?(File.join(root, 'CHANGE.md'))

    "publishing this tag is gated and its destination repository is ambiguous. #{ambiguous_hint} " \
      "#{ChangeGateCheck.escape_note}"
  end

  def ambiguous_hint
    if GuardedCommand.release_create?(command)
      '`gh release create` has no --repo and `gh repo set-default` names a different remote than the push ' \
        'remote (or that remote has a separate pushurl). Pass --repo OWNER/REPO.'
    else
      '`git push` has an option this guard does not recognize before the remote. Put the remote first: ' \
        '`git push <remote> [options] <tag>`.'
    end
  end

  # The gating policy as CHANGE.md stands on the destination repository's
  # default branch, never the working tree (#553). The branch name is asked
  # of that repository itself, not of origin or CHANGE.md, so neither a fork
  # origin nor a PR's own copy can redirect the guard.
  def default_branch(source) = source.default_branch

  def base_policy(source, trunk)
    source.policy(trunk)
  rescue ChangePolicy::Broken
    :broken
  rescue ChangePolicy::Unreadable
    :unreadable
  end

  # emit swallows a crash into an allow, so a policy with malformed approvers,
  # or both approvers and approval_pins, is denied here rather than raised later.
  def approvers_violation(policy)
    policy.approvers
    nil
  rescue StandardError => e
    "publishing this tag is gated and its approvals cannot be checked: #{e.message}. #{ChangeGateCheck.escape_note}"
  end

  # The default branch has a CHANGE.md, so the repo is governed whatever the
  # checkout holds: deleting the local copy must not open the tag.
  def broken_violation(trunk)
    "publishing this tag is gated: the default branch's ('#{trunk}') CHANGE.md is over the " \
      "#{ChangeFrontmatter::MAX_BYTES / 1024} KB limit or does not parse, so its tag rules are unknown and this guard " \
      "fails closed. No phone approval verifies against it: a human merges the PR that repairs it on GitHub, or from a " \
      "session started with CF_ALLOW_UNGATED_MERGE=1 exported (RELEASING.md, Recovery)."
  end

  # Here it is unknown whether the default branch has a CHANGE.md at all.
  def unreadable_violation(root, trunk)
    return nil unless File.exist?(File.join(root, 'CHANGE.md'))

    "publishing this tag is gated: the default branch's ('#{trunk || 'unresolved'}') CHANGE.md could not be read " \
      "(fetch or git show failed), so this guard fails closed rather than judge the tag " \
      "by the working tree's own copy. #{ChangeGateCheck.escape_note}"
  end

  # Every tag rule matching this tag must independently be satisfied (the
  # platform's fail-closed reading for overlapping patterns, ChangePolicy's
  # own doc comment on #tag_rules_for). For each matching rule, the
  # first condition that fails is the one the deny names; the gate check goes
  # last, since it alone parses the tagged commit's files.
  def tag_violations(policy, tag, sha, root)
    rules = policy.tag_rules_for(tag)
    return [] if rules.empty?

    broken = approvers_violation(policy)
    return [ broken ] if broken

    # The approval first: the rules below parse the tagged commit's own
    # CHANGE.md and app configs, which an unapproved commit must not reach.
    release = release_violation(policy, tag, sha)
    return [ release ] if release

    rules.filter_map { |_pattern, rule| rule_violation(policy, tag, rule, sha, root) }
  rescue StandardError => e
    # A protected tag whose check crashes is denied: emit would allow it.
    [ "publishing tag '#{tag}' is gated and could not be checked (#{e.message}); the guard fails closed. #{ChangeGateCheck.escape_note}" ]
  end

  # Under `require_approval_proof: passkey`, publishing a protected tag needs
  # Patrick's phone approval of this exact tag and commit. Fails closed on any
  # store or receipt problem, and when the destination repository has no
  # identity to compare the signed repo against.
  def release_violation(policy, tag, sha)
    return nil unless policy.require_approval_proof == 'passkey'
    return nil if autopilot_waives?(tag, sha)

    problem = release_problem(policy, tag, sha)
    return nil unless problem

    "publishing tag '#{tag}' needs a phone release approval: #{problem} Request it with approval_console.rb " \
      "request --type release --tag #{tag} --sha #{sha} --no-wait, post the link, start approval_console.rb record <id> as a background task " \
      "(run_in_background) so the session is woken on the decision (never ask the human to type approved), then push. " \
      "#{ChangeGateCheck.escape_note}"
  rescue StandardError => e
    "publishing tag '#{tag}' needs a phone release approval and it could not be checked (#{e.message}); the guard fails closed. " \
      "#{ChangeGateCheck.escape_note}"
  end

  # An active autopilot naming `release` waives the per-tag tap for this
  # repo's own release tags, and logs it. image/v* stays human-pushed.
  def autopilot_waives?(tag, sha)
    return false if tag.start_with?('image/')

    repo = release_repo or return false
    return false unless repo == CfProjectIdentity.for(@root).id

    !ChangeAutopilot.waive!('release', project: @root, guard: 'change_tag_guard', detail: "tag #{tag} at #{sha}",
                                       command: command, session: @event['session_id'], match: { release_tag: tag_family(tag) }).nil?
  end

  # The text before the first `/` when it is a valid family name, else nil. A
  # window narrowed to some families admits only a tag with a listed family.
  def tag_family(tag)
    family, rest = tag.split('/', 2)
    rest && family.match?(ApprovalConsole::Canonical::RELEASE_TAG_FAMILY) ? family : nil
  end

  def release_problem(policy, tag, sha)
    repo = release_repo or return 'the destination repository has no host/owner/repo identity to bind the approval to.'
    record = ChangeReleaseStore.new.lookup(repo: repo, tag: tag, sha: sha)
    return "no phone-approved release is recorded for #{tag} at commit #{sha[0, 12]}." unless record

    proof = record['proof']
    expected = { 'type' => 'release', 'repo' => repo, 'sha' => sha, 'profile' => nil, 'tag' => tag, 'commit' => sha }
    check = ApprovalConsole::ProofCheck.new(level: 'passkey', store: proof_store, approvers: policy.approvers, now: Time.now)
    problem = check.receipt_problem(proof, expected)
    return "the recorded release receipt is refused: #{problem}." if problem
    return nil if ApprovalConsole::ProofCheck.fresh?(proof, at: Time.now)

    'the release receipt is 24h old or older (or dated in the future); request a new approval.'
  end

  # "repo:host/owner/name" of the repository this tag publishes to, as the
  # console signs it, or nil when the destination has no parsed identity.
  def release_repo
    identity = @source.respond_to?(:identity) ? @source.identity : nil
    identity ? "repo:#{identity.join('/')}" : nil
  end

  def proof_store = ApprovalConsole::LocalStore.new

  def rule_violation(policy, tag, rule, sha, root)
    ancestor_violation(policy, tag, rule, sha, root) ||
      prior_tag_violation(policy, tag, rule, sha, root) ||
      gate_violation(policy, tag, rule, sha, root)
  end

  # Shared gate check: a comprehensive cf:change run must have passed for the
  # tagged commit, scoped to the rule's named profile and (0.4.0 monorepo
  # mode) its required app set, exactly as change_merge_guard.rb asks the same
  # question for a merge. ChangeGateCheck is the shared decision object;
  # everything here is deny-wording specific to a tag publish.
  def gate_violation(policy, tag, rule, sha, root)
    return nil unless ChangeGateCheck.required?(policy, base: tag, kind: :tag)

    profile = policy.profile_for_rule(rule)
    apps = ChangeGateCheck.required_apps(root, policy.apps_for_rule(rule))
    check = ChangeGateCheck.new(sha: sha, profile: profile, apps: apps, root: root, proof_level: policy.require_approval_proof,
                                      proof_approvers: policy.approvers, scope: 'tag')
    return nil if check.satisfied?

    conditions = policy.admin_bypass_conditions
    note = conditions.empty? ? '' : "Repo policy: #{conditions}. "
    target = profile ? "the '#{profile}' profile" : 'a comprehensive'
    "publishing tag '#{tag}' is gated: no passing #{target} cf:change run recorded for commit " \
      "#{sha[0, 12]}#{check.missing_apps_clause}#{check.trust_clause}. #{rerun_hint(check, tag)} #{note}#{ChangeGateCheck.escape_note}"
  end

  def rerun_hint(check, tag)
    extra = check.flags.reject { |flag| flag.start_with?('--profile') }
    suffix = extra.empty? ? '' : " #{extra.join(' ')}"
    "Run /cf:change against this commit first with --for-tag #{tag}#{suffix}."
  end

  # `require_trunk_ancestor: main` (0.9.0): the tagged commit must be
  # an ancestor of (or equal to) the named branch, checked against the
  # destination repository's copy when it can be fetched (a fresher signal
  # than a possibly stale local branch). Fails open (nil) whenever the branch cannot be
  # resolved at all, rather than deny on a fact the guard could not establish.
  def ancestor_violation(policy, tag, rule, sha, root)
    branch = policy.require_trunk_ancestor_for_rule(rule)
    return nil unless branch

    ancestor = trunk_ancestor?(sha, branch, root)
    return nil if ancestor.nil? || ancestor

    "publishing tag '#{tag}' is gated: commit #{sha[0, 12]} is not an ancestor of '#{branch}'. " \
      "Merge to '#{branch}' first, then tag. #{ChangeGateCheck.escape_note}"
  end

  def trunk_ancestor?(sha, branch, root)
    ref = resolve_branch_ref(branch, root)
    return nil unless ref

    _out, status = Open3.capture2e('git', '-C', root, 'merge-base', '--is-ancestor', sha, ref)
    return status.success? if [ 0, 1 ].include?(status.exitstatus)

    nil
  rescue StandardError
    nil
  end

  # The branch as the destination repository has it (fetched through the
  # same ChangePolicy::Source as the policy), else the local branch. Fetched
  # once per run, however many tags ask.
  def resolve_branch_ref(branch, root)
    @branch_refs ||= {}
    @branch_refs.fetch(branch) do
      @branch_refs[branch] = @source&.fetch(branch) || (branch if ref_exists?(branch, root))
    end
  end

  def ref_exists?(ref, root)
    _out, status = Open3.capture2e('git', '-C', root, 'rev-parse', '--verify', '--quiet', ref)
    status.success?
  rescue StandardError
    false
  end

  # `require_prior_tag: "staging/v*"` (0.9.0): some already-published
  # tag matching this glob must already point at the same commit. Fails open
  # when `git tag --points-at` cannot even run.
  def prior_tag_violation(policy, tag, rule, sha, root)
    glob = policy.require_prior_tag_for_rule(rule)
    return nil unless glob

    prior_tags = points_at_tags(sha, root)
    return nil if prior_tags.nil?
    return nil if prior_tags.any? { |name| File.fnmatch(glob, name, File::FNM_PATHNAME) }

    "publishing tag '#{tag}' is gated: no tag matching '#{glob}' points at commit " \
      "#{sha[0, 12]}. Release to that environment first, then tag. #{ChangeGateCheck.escape_note}"
  end

  def points_at_tags(sha, root)
    out, status = Open3.capture2e('git', '-C', root, 'tag', '--points-at', sha)
    return nil unless status.success?

    out.each_line.map(&:strip).reject(&:empty?)
  rescue StandardError
    nil
  end

  def repo_root
    out, status = Open3.capture2e('git', 'rev-parse', '--show-toplevel')
    status.success? ? out.strip : nil
  rescue StandardError
    nil
  end

  def deny(reason)
    {
      hookSpecificOutput: {
        hookEventName: EVENT,
        permissionDecision: 'deny',
        permissionDecisionReason: "[cf:change] #{reason}"
      }
    }
  end
end

if __FILE__ == $PROGRAM_NAME
  event = HookEvent.read
  HookEvent.instrument('change_tag_guard', event) { ChangeTagGuard.new(event).emit }
end
