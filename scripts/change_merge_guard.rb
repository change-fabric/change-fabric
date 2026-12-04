#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'open3'
require_relative 'hook_event'
require_relative 'change_policy'
require_relative 'change_gate_check'
require_relative 'change_override_store'
require_relative 'guarded_command'
require_relative 'merge_command'
require_relative 'change_pr_facts'
require_relative 'change_carve_out_store'
require_relative 'change_autopilot'
require_relative 'cf_project_identity'
require_relative 'approval_console/canonical'
require_relative 'approval_console/local_store'
require_relative 'approval_console/proof_check'

# PreToolUse hook: gates a `gh pr merge` into a protected branch on a
# comprehensive cf:change run. The branch is a repo's staging/production or
# whatever CHANGE.md names, the run must have passed for the PR's head commit,
# and the repo's own admin-bypass policy from CHANGE.md is enforced. Same shape as merge_mode_guard: it
# reads the Bash command text and denies with a reason, a loud guardrail rather
# than a sandbox, bypassable (CF_ALLOW_UNGATED_MERGE=1) for the genuine
# exception.
#
# One file informs the decision: the repo-root CHANGE.md, whose `change_policy:`
# frontmatter block this hook reads. A repo with no CHANGE.md is ungoverned and
# merges freely; presence of CHANGE.md is the opt-in. So this hook never blocks
# an unrelated repo on the machine, only one that has chosen change-fabric
# governance.
class ChangeMergeGuard
  EVENT = 'PreToolUse'

  # `fetch_url` replaces the canonical https URL the change is fetched from; only
  # tests pass it, there is no environment or config way to set it.
  def initialize(event, fetch_url: nil)
    @event = event
    @fetch_url = fetch_url
  end

  def emit(io = $stdout)
    return if ENV['CF_ALLOW_UNGATED_MERGE'] == '1'
    return unless @event['tool_name'] == 'Bash'
    return if parsed.kind == :none

    budget # starts the one clock
    reason = violation
    io.puts(JSON.generate(deny(reason))) if reason
  rescue StandardError => e
    # Once the command is a merge, any failure of the guard itself (a spent
    # budget included) denies: whether the target is governed is unknown.
    io.puts(JSON.generate(deny(crash_violation(e))))
  end

  private

  def command
    input = @event['tool_input']
    input.is_a?(Hash) ? input['command'].to_s : ''
  end

  # The command read once: a plain merge (with its own argv and target repo),
  # or a shape the guard refuses.
  def parsed = @parsed ||= MergeCommand.parse(command)
  def budget = @budget ||= ChangePrFacts::Budget.new

  FORM = 'gh pr merge <n> --squash --admin --match-head-commit <the full 40-character sha of the PR head>'

  # The deny for a merge the guard cannot vouch for: chained with other commands,
  # unreadable, or made through the API or an alias. Nil for a plain merge.
  def shape_violation
    case parsed.kind
    when :compound
      return nil unless fail_closed?

      "this merge is chained with other commands, or runs in a subshell, a substitution, a pipe or a redirection, so what runs between " \
        "the check and the merge is not what was checked. Run the merge as its own command with no pipe or redirection: #{FORM}. " \
        "A leading `cd <dir> &&` is the only chaining allowed. #{escape_note}"
    when :unparseable
      "this command merges a PR in a form the guard cannot read (behind bash -c or eval, in a subshell, or with flags it cannot follow), " \
        "so it fails closed. Run it as its own command: #{FORM}. #{escape_note}"
    when :api_opaque
      return nil unless governed?

      "this `gh api graphql` call reads its query from a file, so the guard cannot see whether it merges. Pass the query inline, or merge " \
        "with its own command: #{FORM}. #{escape_note}"
    when :api_merge, :alias_merge
      return nil unless governed?

      "merging through `gh api` or a `gh alias` skips the merge guard's checks. Run it as its own command: #{FORM}. #{escape_note}"
    end
  end

  # The merge names its repository or PR explicitly (-R, --repo, GH_REPO or a URL),
  # so the checkout's own CHANGE.md says nothing about what is being merged.
  def explicit_target?
    !parsed.repo.nil? || MergeCommand.positional(parsed.args).to_s.match?(%r{\Ahttps?://})
  end

  # A governed checkout (a CHANGE.md in it) or an explicit target: where a chained
  # merge is refused.
  def fail_closed? = governed? || explicit_target?

  # The deny reason, or nil to allow. No resolvable repo fails closed: a
  # merge run from outside a checkout would otherwise skip every check. Past
  # that, no CHANGE.md or an unreadable PR fails open.
  def violation
    shape = shape_violation
    return shape if shape
    return nil if %i[api_merge alias_merge api_opaque].include?(parsed.kind)

    root = repo_root or return no_repo_violation
    pr = pr_facts or return pr_unreadable_violation
    base, sha, url = pr
    policy = base_policy(root, base, url)
    if policy == :unreadable
      return match_head_violation(sha) || (phone_override?(root, base, sha) ? nil : unreadable_violation(base))
    end
    return nil if policy.nil?

    unbound = match_head_violation(sha)
    return unbound if unbound

    carve_out = carve_out_violation(policy, base, sha, url)
    return carve_out if carve_out && !(@unclassified && phone_override?(root, base, sha))
    return nil unless policy.protects?(base)
    # An override counts only when its proof stands (ChangeGateCheck#overridden?).
    return nil if ChangeGateCheck.new(sha: sha, profile: policy.profile_for(base), root: root,
                                      proof_level: policy.require_approval_proof,
                                      proof_pins: policy.approval_pins, scope: 'merge').overridden?

    admin? ? admin_violation(policy, base, sha) : normal_violation(policy, base, sha)
  end

  # The policy as CHANGE.md stands on the base branch, never the PR's own
  # working tree (#553): a PR cannot loosen the rule it is judged by. Fetches
  # the base first so a stale local remote-tracking ref never reads as fresh.
  # Returns :unreadable rather than letting ChangePolicy::Unreadable escape,
  # so `violation` can decide fail-open-vs-fail-closed against the
  # working-tree CHANGE.md's mere presence.
  #
  # The policy comes from the repository that owns the PR, fetched from the
  # canonical https URL built from the PR's URL into a guard-owned scratch
  # repository with a clean git environment (ChangePrFacts.base_change_md): not
  # from `origin`, and never through the agent's checkout or git configuration.
  def base_policy(_root, base, url = nil)
    text = ChangePrFacts.base_change_md(url: url, base_branch: base, gh: api_runner, remote_url: @fetch_url, budget: budget)
    text && ChangePolicy.parse_ref_policy(text, "#{base}:CHANGE.md")
  rescue ChangePrFacts::Unreadable, ChangePolicy::Unreadable
    :unreadable
  end

  def pr_unreadable_violation
    "the PR could not be read (gh pr view failed), so the guard cannot tell what is being merged or whether its repository is governed, " \
      "and the merge would fail anyway. Check the PR number or URL, then run: #{FORM}. #{escape_note}"
  end

  # A PR whose changed files (both names of a rename) touch a policy file (the
  # repo-root CHANGE.md or a registered app config, always carve-outs since
  # 0.36.0) or match the base policy's `carve_out_paths` merges only at a
  # phone-approved head: a ChangeCarveOutStore
  # record for this repo, PR and exact head, its receipt passing the carve-out
  # row of the claim table (passkey level, signed files and base equal to the
  # recomputed ones) and under 24h old now, and `--match-head-commit <head>` on
  # the merge. Fails closed on every gh or store error: the changed files are
  # always classified, since every governed repo has policy files. A standing
  # override does not waive it.
  def carve_out_violation(policy, base, sha, url)
    files = changed_files(url, base, sha)
    hits = files.select { |file| policy.carve_out?(file) }
    return nil if hits.empty?

    problem = carve_out_problem(policy, base, sha, url, files)
    return nil unless problem

    "this PR is a carve-out (#{hits.first(3).join(', ')}#{hits.size > 3 ? ", and #{hits.size - 3} more" : ''}): #{problem} " \
      "Request Patrick's phone approval of the exact head with approval_console.rb request " \
      "--type carve-out --pr-url #{url || '<pr-url>'} --summary <what and why>, add --no-wait, post the link, then start approval_console.rb record <id> as a background task (run_in_background) so the session is woken on the decision (never ask the human to type approved), then merge with " \
      "--match-head-commit #{sha}. #{escape_note}"
  rescue StandardError => e
    @unclassified = true
    "the PR could not be classified (#{e.message}) against the carve-out paths; the guard fails closed. #{escape_note}"
  end

  def carve_out_problem(policy, base, sha, url, files)
    return "a carve-out must merge now, not with --auto: auto-merge lands a later head than the one approved." if parsed.args.include?('--auto')
    return nil if autopilot_waives?(policy, files, sha, url)

    repo = ChangePrFacts.repo_id(url)
    number = ChangePrFacts.parse_url(url).last
    record = carve_out_store.lookup(repo: repo, pr: number, sha: sha)
    return fingerprint_problem(policy, base, sha, url, files) unless record

    receipt_problem(record['proof'], policy, repo: repo, sha: sha, url: url, base: base, files: files)
  end

  # `sha` is the head the receipt approved: the merged head on the exact path,
  # the signed one on the fingerprint path, where `patch` is the recomputed
  # fingerprint. On the exact path the signed fingerprint, when there is one,
  # passes through like the other signed text.
  def receipt_problem(proof, policy, repo:, sha:, url:, base:, files:, patch: :signed)
    signed = ApprovalConsole::Canonical.parse(proof.is_a?(Hash) ? proof['body'] : nil)
    expected = { 'type' => 'carve-out', 'repo' => repo, 'sha' => sha, 'profile' => signed['profile'], 'summary' => signed['summary'],
                 'pr_url' => url, 'pr_title' => signed['pr_title'], 'base' => base, 'files' => files,
                 'patch_sha256' => patch == :signed ? signed['patch_sha256'] : patch }
    check = ApprovalConsole::ProofCheck.new(level: 'passkey', store: proof_store, pins: policy.approval_pins, now: Time.now)
    problem = check.receipt_problem(proof, expected)
    return "the recorded carve-out receipt is refused: #{problem}." if problem
    return nil if ApprovalConsole::ProofCheck.fresh?(proof, at: Time.now)

    'the carve-out receipt is 24h old or older (or dated in the future); request a new approval.'
  end

  # No receipt for this exact head: a receipt for the same PR and the same
  # patch fingerprint (a rebase or amend that left the diff byte-identical) may
  # stand in. Everything the receipt is checked against is recomputed from the
  # head being merged, a second time and in full, so no value read for another
  # head is reused; only the approved head, the profile and the agent text come
  # from the signed body. A diff with no fingerprint keeps the exact-head rule.
  def fingerprint_problem(policy, base, sha, url, files)
    none = "no phone-approved carve-out is recorded for head #{sha[0, 12]}"
    change = checked_change(url, base, sha, patch: true)
    return "#{none}, and its files changed between reads; request a new approval." unless change.files == files

    patch = ChangePrFacts.patch_sha256(change)
    return "#{none}, and its diff has no fingerprint (empty, binary or ambiguous), so only an exact-head approval applies." unless patch

    repo = ChangePrFacts.repo_id(url)
    record = carve_out_store.lookup_patch(repo: repo, pr: ChangePrFacts.parse_url(url).last, patch_sha256: patch)
    return "#{none}, and no approval matches this diff (the diff changed since the approved head)." unless record

    approved = ApprovalConsole::Canonical.parse(record['proof'].is_a?(Hash) ? record['proof']['body'] : nil)['sha'].to_s
    receipt_problem(record['proof'], policy, repo: repo, sha: approved, url: url, base: base, files: files, patch: patch)
  end

  # An active autopilot naming carve_out stands in for the per-head tap on
  # this repo's own PR, locked paths included (the owner's D1a: the phone
  # granted the autopilot, so it covers the guards and CHANGE.md too; every
  # waiver is logged). A registered app config that is not a locked path
  # still needs its tap. --auto and --match-head-commit were already enforced
  # above; cf:change still gates.
  def autopilot_waives?(policy, files, sha, url)
    return false if files.any? { |file| policy.policy_file?(file) && !ChangeAutopilot.locked_path?(file) }

    root = repo_root or return false
    return false unless ChangePrFacts.repo_id(url) == CfProjectIdentity.for(root).id

    !autopilot_waive('carve_out', root, "PR #{url} at #{sha}").nil?
  end

  def autopilot_waive(gate, root, detail)
    ChangeAutopilot.waive!(gate, project: root, guard: 'change_merge_guard', detail: detail, command: command, session: @event['session_id'])
  end

  # The PR's changed files, computed locally (ChangePrFacts.local_change) for the
  # head the guard read from the PR, never for a value the command supplies. The
  # PR is then read again: its base branch and head must be what was classified,
  # and the API's changed-file count must agree with the local one (an empty local
  # list for a PR the API says changes files, or any count difference, denies).
  # Unreadable (no fetch, a deadline, a moved head or base) denies the merge.
  def changed_files(url, base, head) = checked_change(url, base, head).files

  # `patch: true` also computes the patch fingerprint, from the same objects.
  def checked_change(url, base, head, patch: false)
    change = ChangePrFacts.local_change(url: url, head_sha: head, base_branch: base, gh: api_runner, remote_url: @fetch_url, budget: budget, patch: patch)
    again = pr_facts or raise ChangePrFacts::Unreadable, 'the PR could not be read again after its files were computed'
    raise ChangePrFacts::Unreadable, 'the PR base changed while it was being checked' unless again[0] == base
    raise ChangePrFacts::Unreadable, 'the PR head changed while it was being checked' unless again[1] == head

    count = Integer(again[3].to_s, 10)
    raise ChangePrFacts::Unreadable, "the PR has #{count} changed files by the API but none were found locally" if change.files.empty? && count.positive?
    raise ChangePrFacts::Unreadable, "the API counts #{count} changed files, the local diff #{change.entries}" unless count == change.entries

    change
  rescue ArgumentError
    raise ChangePrFacts::Unreadable, 'the PR changed-file count could not be read'
  end

  def api_runner = ->(*args) { ChangePrFacts.gh(*args, timeout: budget.left) }

  # Every merge into a governed repo must carry exactly one `--match-head-commit`
  # whose value is the full sha of the head the guard read, so GitHub merges the
  # commit that was classified. A duplicate, a spaced and an `=` form together, a
  # short sha, anything with shell syntax in it, or another sha denies.
  def match_head_violation(sha)
    values = match_head_values(parsed.args)
    return nil if values.size == 1 && values.first.match?(/\A\h{40}\z/) && values.first == sha

    "the merge must carry --match-head-commit #{sha} exactly once: the full sha of the head the guard read, spelled out " \
      "(no variable or substitution), so GitHub merges the commit that was checked. #{escape_note}"
  end

  # Every value given to `--match-head-commit` (spaced or `=` form) in the merge's own argv, in order.
  # Values of the real --match-head-commit options; a token that another value
  # flag consumed (a --body that reads "--match-head-commit=x") is message text.
  def match_head_values(tokens)
    values = []
    index = 0
    while index < tokens.size
      token = tokens[index]
      if token == '--match-head-commit'
        values << tokens[index + 1].to_s
        index += 2
      elsif token.start_with?('--match-head-commit=')
        values << token.split('=', 2).last.to_s
        index += 1
      else
        index += MergeCommand.value_flag_step(token)
      end
    end
    values
  end

  def governed? = !repo_root.nil? && File.exist?(File.join(repo_root, 'CHANGE.md'))

  def crash_violation(error)
    "the merge guard failed (#{error.class}) and fails closed. Run it as its own command: #{FORM}. #{escape_note}"
  end

  def carve_out_store = ChangeCarveOutStore.new
  def proof_store = ApprovalConsole::LocalStore.new

  # The PR was read but its base branch's CHANGE.md could not be fetched or
  # parsed: whether the target is governed is unknown, so it denies wherever
  # the merge runs.
  # When the fetch-backed checks cannot run (the base CHANGE.md is unreadable
  # or the PR cannot be classified), a phone-approved override for this exact
  # head still unblocks the merge, so the phone path works when the network
  # does not. The proof must be passkey level, checked against the pins of
  # CHANGE.md at the local origin/<base> (never the working tree, which the PR
  # controls). With no readable base policy there, nothing is waived.
  def phone_override?(root, base, sha)
    local = ChangePolicy.for_ref(root, "origin/#{base}") or return false
    ChangeGateCheck.new(sha: sha, profile: local.profile_for(base), root: root, proof_level: 'passkey',
                        proof_pins: local.approval_pins, scope: 'merge').overridden?
  rescue StandardError
    false
  end

  def unreadable_violation(base)
    "merge into '#{base}' is gated: the base branch's CHANGE.md could not be read " \
      "(fetch or git show failed), so this guard fails closed rather than judge the merge " \
      "by the PR's own copy. #{escape_note}"
  end

  # An admin-bypass merge (`--admin`): first the repo must permit the practice at
  # all, then, if it does, the change gate still applies unless the repo waived
  # it for bypasses.
  def admin_violation(policy, base, sha)
    unless policy.admin_bypass_allowed?
      return "admin-bypass merge into '#{base}' is not permitted by this repo's CHANGE.md. " \
             "Merge through the normal reviewed path. #{escape_note}"
    end
    return nil unless policy.admin_bypass_requires_change_pass?
    return nil unless ChangeGateCheck.required?(policy, base: base, kind: :pr_merge)

    gate_violation(base, sha, policy, kind: 'admin-bypass merge')
  end

  def normal_violation(policy, base, sha)
    return nil unless policy.require_change_pass?(base)
    return nil unless ChangeGateCheck.required?(policy, base: base, kind: :pr_merge)

    gate_violation(base, sha, policy, kind: 'merge')
  end

  # Shared gate check: a comprehensive cf:change run must have passed for this
  # exact head SHA, scoped to the branch's named profile (v0.2.0) when its
  # promotion rule names one, and (0.4.0) to the branch's required app set in a
  # monorepo -- the policy's own promotion.<branch>.apps list, or every
  # registered enabled app when that is absent. Single-app mode asks the same
  # question it always has: `apps` stays nil, so ChangeGateCheck#satisfied?
  # falls back to its 0.3.1 top-level scope/status check. The gate question
  # itself is asked by ChangeGateCheck, shared with change_tag_guard.rb; only
  # the deny wording below is specific to a merge.
  def gate_violation(base, sha, policy, kind:)
    profile = policy.profile_for(base)
    apps = ChangeGateCheck.required_apps(repo_root, policy.apps_for(base))
    check = ChangeGateCheck.new(sha: sha, profile: profile, apps: apps, root: repo_root, proof_level: policy.require_approval_proof,
                                      proof_pins: policy.approval_pins, scope: 'merge')
    return check.overridden? ? nil : testcases_violation(base, sha, policy, check, kind: kind) if check.satisfied?

    conditions = policy.admin_bypass_conditions
    note = conditions.empty? ? '' : "Repo policy: #{conditions}. "
    target = profile ? "the '#{profile}' profile" : 'a comprehensive'
    "#{kind} into '#{base}' is gated (gate.require_on: #{policy.gate_require_on}): " \
      "no passing #{target} cf:change run recorded for head " \
      "#{sha[0, 12]}#{check.missing_apps_clause}#{check.trust_clause}. #{rerun_hint(check)} " \
      "#{note}#{ChangeGateCheck.escape_note}"
  end

  # The second, narrower question a branch may ask (0.10.0): the run passed
  # overall, but did the regression lane itself pass? A comprehensive run whose
  # testcases lane never ran satisfies `require_change_pass` and answers
  # nothing about the repo's committed cases, which is exactly the gap a repo
  # setting `require_testcases: true` is closing.
  def testcases_violation(base, sha, policy, check, kind:)
    return nil unless policy.require_testcases?(base)
    return nil if check.store.lane_passed?('testcases', apps: check.apps)

    "#{kind} into '#{base}' is gated: the recorded cf:change run for head #{sha[0, 12]} carries no " \
      "passing testcases lane, and this branch's promotion rule sets require_testcases. " \
      "Run /cf:change against this PR with the testcases lane enabled. #{escape_note}"
  end

  def rerun_hint(check)
    suffix = check.flags.empty? ? '' : " with #{check.flags.join(' ')}"
    "Run /cf:change against this PR first#{suffix}."
  end

  # CF_ALLOW_UNGATED_MERGE=1 only works if it was exported before this
  # session's own hook process started, which an agent mid-session cannot
  # arrange. The reachable path: a human runs change_override.rb themselves,
  # from their own real terminal (it refuses without one), to record an
  # auditable, sha-scoped override the guard checks in #violation above.
  def escape_note = ChangeGateCheck.escape_note

  def admin? = parsed.args.include?('--admin')

  def no_repo_violation
    "the merge guard could not resolve the repository this merge targets (no git checkout at #{command_dir}); " \
      "the guard fails closed. Run the merge from the repo's checkout, or prefix it with cd <checkout> &&. #{escape_note}"
  end

  # The checkout the merge runs in: the last `cd <dir>` before `gh pr merge`
  # in the command, resolved against the hook's cwd, else the hook's cwd.
  def repo_root
    @repo_root ||= begin
      out, status = Open3.capture2e('git', '-C', command_dir, 'rev-parse', '--show-toplevel')
      status.success? ? out.strip : nil
    end
  rescue StandardError
    nil
  end

  # Each `cd` before the merge moves from where the previous one landed; `cd -`
  # returns to the directory before it (OLDPWD, starting at the hook's cwd).
  def command_dir
    dir = @event['cwd'].to_s.empty? ? Dir.pwd : @event['cwd'].to_s
    previous = dir
    GuardedCommand.segments(GuardedCommand.tokens(command)).each do |segment|
      break if MergeCommand.invocation(segment)
      next unless segment.first == 'cd'

      operand = cd_operand(segment.drop(1))
      target = operand == '-' ? previous : File.expand_path(operand, dir)
      previous = dir
      dir = target
    end
    dir
  end

  # The directory operand of `cd [-L|-P [-e]] [-@] [--] [dir]`; no operand is home.
  def cd_operand(args)
    args = args.drop_while { |arg| arg.match?(/\A-[LPe@]+\z/) }
    args = args.drop(1) if args.first == '--'
    (args.first || '~').sub(%r{\A~(?=/|\z)}, Dir.home)
  end

  # [base_branch, head_sha] for the PR the command targets: an explicit
  # number/url/branch argument, or the current branch's PR when bare. Uses the
  # gh CLI, the same tool the merge command itself uses, so if gh cannot resolve
  # the PR the merge would fail anyway and failing open here is harmless.
  def pr_facts
    args = [ 'gh', 'pr', 'view' ]
    ref = MergeCommand.positional(parsed.args)
    args << ref if ref
    args += [ '-R', parsed.repo ] if parsed.repo
    args += [ '--json', 'baseRefName,headRefOid,url,changedFiles',
              '-q', '.baseRefName + "\t" + .headRefOid + "\t" + .url + "\t" + (.changedFiles | tostring)' ]
    out, _err, ok = ChangePrFacts.capture(ENV.to_h, args, budget.left, clean: false, chdir: repo_root || command_dir)
    return nil unless ok

    base, sha, url, count = out.strip.split("\t", 4)
    base && sha ? [ base, sha, url, count ] : nil
  rescue SystemCallError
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
  HookEvent.instrument('change_merge_guard', event) { ChangeMergeGuard.new(event).emit }
end
