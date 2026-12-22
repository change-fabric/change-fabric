# frozen_string_literal: true

require 'json'
require 'open3'
require_relative 'change_gate_check'
require_relative 'change_policy'
require_relative 'change_pr_facts'
require_relative 'required_ci'
require_relative 'triage/command'
require_relative 'triage/gh_live'

# The ready bar a carve-out or release request must meet before it may reach
# the phone, so no tap is spent on something that cannot merge or publish yet.
# `check` returns the unmet items, one line each; empty means ready. It only
# reads: GitHub through Triage::GhLive and ChangePrFacts, and the cf:change
# record through ChangeGateCheck. CI is GitHub CI at the exact sha (0.40.0); a
# ci_local PASS is a pre-push convenience and never meets the bar.
module ReadyBar
  # The facts the bar reads, each a lambda so a test can supply them:
  #   pr:          url -> { state:, clean:, unresolved_threads:, head:, base: }
  #   commit_ci:   (root, sha, policy, base, repo) -> 'passed', or what is unmet ('failed: ...', 'pending: ...', 'none', 'unknown')
  #   change_pass: (root, sha, profile, apps, policy) -> true when cf:change passed at sha, judged as the
  #                guard does: proofs at the policy's level against its approvers
  #   ancestor:    (root, sha, branch) -> true, false, or nil when unresolvable
  #   base_policy: (url, base, head) -> the ChangePolicy on the PR's base branch, or nil
  Sources = Struct.new(:pr, :commit_ci, :change_pass, :ancestor, :base_policy, keyword_init: true)

  module_function

  def sources
    Sources.new(pr: method(:live_pr), commit_ci: method(:live_commit_ci),
                change_pass: lambda { |root, sha, profile, apps, policy|
                  ChangeGateCheck.new(sha: sha, profile: profile, apps: apps, root: root, proof_level: policy&.require_approval_proof,
                                      proof_approvers: policy&.approvers).satisfied?
                }, ancestor: method(:trunk_ancestor?), base_policy: method(:live_base_policy))
  end

  # `type` is carve-out or release (the CLI gates which types reach here).
  # `sha` is the sha the request will sign; for a carve-out nil means the PR
  # head GitHub reports.
  def check(root, type:, sha:, pr_url: nil, tag: nil, via: sources)
    type == 'carve-out' ? carve_out(root, pr_url, sha, via) : release(root, tag, sha, via)
  rescue ChangeFrontmatter::TooLarge => e
    [ "CHANGE.md is too large (#{e.message})" ]
  end

  def carve_out(root, pr_url, sha, via)
    facts = via.pr.call(pr_url)
    sha ||= facts[:head]
    policy, unreadable = governing_policy(pr_url, facts, via)
    return [ unreadable ] if unreadable

    [ ("PR is #{facts[:state]}, not OPEN" unless facts[:state] == 'OPEN'),
      ("PR head #{short(facts[:head])} is not the signed sha #{short(sha)}" unless facts[:head] == sha),
      ci_item(via.commit_ci.call(root, sha, policy, facts[:base], pr_repo(pr_url)), sha),
      ('merge state is not CLEAN' unless facts[:clean] == true),
      threads_item(facts[:unresolved_threads]),
      change_item(root, sha, policy, policy&.profile_for(facts[:base]), policy&.apps_for(facts[:base]), via) ].compact
  rescue Triage::GhLive::Unavailable, Triage::GhLive::QueryError, ChangePrFacts::Unreadable => e
    [ "GitHub facts for the PR are unreadable (#{e.message})" ]
  end

  # The base branch's policy, as the merge guard reads it; [policy, nil], or
  # [nil, item] when it cannot be read.
  def governing_policy(pr_url, facts, via)
    [ via.base_policy.call(pr_url, facts[:base], facts[:head]), nil ]
  rescue ChangePolicy::Unreadable, ChangePrFacts::Unreadable => e
    [ nil, "the governing CHANGE.md on #{facts[:base]} is unreadable (#{e.message})" ]
  end

  def live_base_policy(url, base, head)
    session = ChangePrFacts::Session.new(url: url, base_branch: base, head_sha: head)
    ChangePolicy.for_pr_base(session, base)
  ensure
    session&.close
  end

  def release(root, tag, sha, via)
    policy = ChangePolicy.for_repo(root)
    rules = policy ? policy.tag_rules_for(tag).map { |_pattern, rule| rule } : []
    items = rules.filter_map { |rule| ancestor_item(root, sha, policy.require_trunk_ancestor_for_rule(rule), via) }
    items << ci_item(via.commit_ci.call(root, sha, policy, nil, origin_ci_repo(root)), sha)
    gates = rules.empty? ? [ [ nil, nil ] ] : rules.map { |rule| [ policy.profile_for_rule(rule), policy.apps_for_rule(rule) ] }
    gates.uniq.each { |profile, apps| items << change_item(root, sha, policy, profile, apps, via) }
    items.compact
  end

  def ancestor_item(root, sha, branch, via)
    return unless branch

    case via.ancestor.call(root, sha, branch)
    when true then nil
    when false then "commit #{short(sha)} is not an ancestor of #{branch}"
    else "trunk #{branch} cannot be resolved to check that #{short(sha)} is on it"
    end
  end

  # An unknown count is unmet, never read as zero.
  def threads_item(count)
    return if count == 0
    return 'unresolved review thread count is unknown' unless count.is_a?(Integer)

    "#{count} unresolved review thread(s)"
  end

  def ci_item(ci, sha)
    return if ci == 'passed'

    "GitHub CI is #{ci} at #{short(sha)} (a ci_local PASS does not count)"
  end

  def change_item(root, sha, policy, profile, apps, via)
    return if via.change_pass.call(root, sha, profile, ChangeGateCheck.required_apps(root, apps), policy)

    "no cf:change pass recorded at #{short(sha)}"
  end

  def short(sha) = sha.to_s[0, 7]

  # owner/name from a pull request URL (host/owner/name off github.com), or nil.
  def pr_repo(url)
    host, owner, name, = ChangePrFacts.parse_url(url)
    return unless name

    host == 'github.com' ? "#{owner}/#{name}" : "#{host}/#{owner}/#{name}"
  end

  # The checkout's origin as live_commit_ci names a repo: owner/name, or
  # host/owner/name off github.com, so a release on another host reads CI there.
  # A tag is pushed to origin's push URL, so the fetch and push URLs (after
  # insteadOf) must name the same repo; nil when they differ or don't parse.
  def origin_ci_repo(root)
    fetch, *pushes = [ [], [ '--push', '--all' ] ].flat_map do |flags|
      urls = ChangePolicy::Source.git(root, 'remote', 'get-url', *flags, 'origin').to_s.split("\n")
      urls.empty? ? [ nil ] : urls.map { |url| ChangePolicy::Source.parse_url(url) }
    end
    return unless fetch && pushes.all?(fetch)

    host, owner, name = fetch

    host == 'github.com' ? "#{owner}/#{name}" : "#{host}/#{owner}/#{name}"
  end

  # [host, owner/name] from owner/name or host/owner/name; nil when malformed.
  def split_repo(repo)
    parts = repo.to_s.split('/')
    return unless parts.size.between?(2, 3) && parts.none? { |part| part.empty? || part.match?(/\s/) }

    parts.size == 3 ? [ parts[0], parts[1..].join('/') ] : [ 'github.com', parts.join('/') ]
  end

  def live_pr(url)
    head = ChangePrFacts.head(url, runner: ChangePrFacts.method(:gh))
    host, owner, name, number = ChangePrFacts.parse_url(url)
    raise ChangePrFacts::Unreadable, "not a pull request URL: #{url}" unless number

    facts = Triage::GhLive.new.pr(host == 'github.com' ? "#{owner}/#{name}" : "#{host}/#{owner}/#{name}", number)
    { state: facts.state, clean: facts.clean, unresolved_threads: facts.unresolved_threads, head: head[:sha], base: head[:base] }
  end

  # GitHub CI at `sha` under the merge guard's rule (RequiredCi): each required
  # context (the protection of `base` when given, joined with the governing
  # policy's change_policy.required_checks) has its newest check run at exactly
  # `sha`, from the required app and the pinned workflow file, concluded success. When neither names a
  # context (or a release, which has no base, pins none) it falls back to the
  # aggregate below; an unreadable protection that CHANGE.md does not settle
  # is 'unknown'.
  # `repo` is owner/name, or host/owner/name off github.com, named explicitly
  # (from the PR URL, or the checkout's origin for a release) so gh never
  # resolves the repo from the cwd or GH_REPO, nor the host from GH_HOST.
  def live_commit_ci(root, sha, policy = nil, base = nil, repo = nil, runner: ->(argv, dir) { Open3.capture2e(*argv, chdir: dir) })
    host, repo = split_repo(repo)
    return 'unknown (the repository could not be resolved)' unless repo

    pinned = policy ? policy.required_checks : []
    app_id = policy ? policy.required_check_app_id : ChangeSchema::GITHUB_ACTIONS_APP_ID
    workflows = policy ? policy.required_check_workflows : {}
    if pinned.nil? || app_id.nil? || workflows.nil?
      return 'unknown (change_policy.required_checks, required_check_app_id or required_check_workflows is malformed)'
    end

    api = lambda do |*args|
      out, status = runner.call([ 'gh', 'api', '--hostname', host, *args ], root)
      raise RequiredCi::Unreadable, "gh api #{args.last} failed: #{out.to_s.strip[0, 200]}" unless status.success?

      out
    end
    declared = policy&.required_checks_declared? || false
    contexts = base ? RequiredCi.contexts(api, repo, base, pinned, declared: declared) : RequiredCi.join({}, pinned)
    return aggregate_commit_ci(root, sha, repo, host: host, runner: runner) if contexts.empty?

    verdict = RequiredCi.verdict(RequiredCi.runs(api, repo, sha), contexts: contexts, sha: sha, app_id: app_id, workflows: workflows,
                                                                   workflow_of: RequiredCi.workflow_lookup(api, repo))
    verdict.passed? ? 'passed' : "#{verdict.state}: #{verdict.reasons.join('; ')}"
  rescue RequiredCi::Unreadable, SystemCallError => e
    "unknown (#{e.message})"
  end

  # The aggregate of every GitHub check run (all pages) and the commit
  # statuses on one commit of the repo at `root`: any failure fails, any
  # pending is pending, and passed needs at least one passing signal. The
  # statuses count through the combined status's top-level state, which covers
  # every context, not the first page of its contexts list. Any read that fails
  # makes it 'unknown'.
  def aggregate_commit_ci(root, sha, repo, runner:, host: 'github.com')
    pages = gh_json(runner, root, [ 'gh', 'api', '--hostname', host, '--paginate', '--slurp', "repos/#{repo}/commits/#{sha}/check-runs?per_page=100" ])
    combined = gh_json(runner, root, [ 'gh', 'api', '--hostname', host, "repos/#{repo}/commits/#{sha}/status" ])
    return 'unknown' unless pages.is_a?(Array) && combined.is_a?(Hash)

    runs = pages.flat_map { |page| page.fetch('check_runs') }
                .map { |run| { 'conclusion' => run['conclusion'], 'state' => run['status'] == 'completed' ? '' : 'PENDING' } }
    statuses = combined.fetch('total_count').zero? ? [] : [ { 'state' => combined.fetch('state').to_s } ]
    Triage::GhLive.aggregate(runs + statuses)
  rescue JSON::ParserError, SystemCallError, KeyError, NoMethodError, TypeError
    'unknown'
  end

  def gh_json(runner, root, argv)
    out, status = runner.call(argv, root)
    status.success? ? JSON.parse(out) : nil
  end

  def trunk_ancestor?(root, sha, branch)
    ref = [ "origin/#{branch}", branch ].find { |name| system('git', '-C', root, 'rev-parse', '--verify', '--quiet', name, out: File::NULL, err: File::NULL) }
    return nil unless ref

    _out, status = Open3.capture2e('git', '-C', root, 'merge-base', '--is-ancestor', sha, ref)
    [ 0, 1 ].include?(status.exitstatus) ? status.success? : nil
  end
end
