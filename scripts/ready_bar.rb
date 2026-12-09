# frozen_string_literal: true

require 'json'
require 'open3'
require_relative 'change_gate_check'
require_relative 'change_policy'
require_relative 'change_pr_facts'
require_relative 'ci_local'
require_relative 'triage/command'
require_relative 'triage/gh_live'

# The ready bar a carve-out or release request must meet before it may reach
# the phone, so no tap is spent on something that cannot merge or publish yet.
# `check` returns the unmet items, one line each; empty means ready. It only
# reads: GitHub through Triage::GhLive and ChangePrFacts, the ci_local receipt,
# and the cf:change record through ChangeGateCheck.
module ReadyBar
  # The facts the bar reads, each a lambda so a test can supply them:
  #   pr:          url -> { state:, ci:, clean:, unresolved_threads:, head:, base: }
  #   commit_ci:   (root, sha) -> 'passed' | 'failed' | 'pending' | 'none'
  #   ci_local:    sha -> true when a ci_local PASS receipt exists for it
  #   change_pass: (root, sha, profile, apps, policy) -> true when cf:change passed at sha, judged as the
  #                guard does: proofs at the policy's level against its approval_pins
  #   ancestor:    (root, sha, branch) -> true, false, or nil when unresolvable
  #   base_policy: (url, base, head) -> the ChangePolicy on the PR's base branch, or nil
  Sources = Struct.new(:pr, :commit_ci, :ci_local, :change_pass, :ancestor, :base_policy, keyword_init: true)

  module_function

  def sources
    Sources.new(pr: method(:live_pr), commit_ci: method(:live_commit_ci), ci_local: ->(sha) { CiLocal.pass_at?(sha) },
                change_pass: lambda { |root, sha, profile, apps, policy|
                  ChangeGateCheck.new(sha: sha, profile: profile, apps: apps, root: root, proof_level: policy&.require_approval_proof,
                                      proof_pins: policy&.approval_pins).satisfied?
                }, ancestor: method(:trunk_ancestor?), base_policy: method(:live_base_policy))
  end

  # `type` is carve-out or release (the CLI gates which types reach here).
  # `sha` is the sha the request will sign; for a carve-out nil means the PR
  # head GitHub reports.
  def check(root, type:, sha:, pr_url: nil, tag: nil, via: sources)
    type == 'carve-out' ? carve_out(root, pr_url, sha, via) : release(root, tag, sha, via)
  end

  def carve_out(root, pr_url, sha, via)
    facts = via.pr.call(pr_url)
    sha ||= facts[:head]
    policy, unreadable = governing_policy(pr_url, facts, via)
    return [ unreadable ] if unreadable

    [ ("PR is #{facts[:state]}, not OPEN" unless facts[:state] == 'OPEN'),
      ("PR head #{short(facts[:head])} is not the signed sha #{short(sha)}" unless facts[:head] == sha),
      ci_item(facts[:ci], sha, via),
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
    items << ci_item(via.commit_ci.call(root, sha), sha, via)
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

  def ci_item(ci, sha, via)
    return if ci == 'passed' || via.ci_local.call(sha)

    "CI is #{ci} at #{short(sha)} and no ci_local PASS is recorded for it"
  end

  def change_item(root, sha, policy, profile, apps, via)
    return if via.change_pass.call(root, sha, profile, ChangeGateCheck.required_apps(root, apps), policy)

    "no cf:change pass recorded at #{short(sha)}"
  end

  def short(sha) = sha.to_s[0, 7]

  def live_pr(url)
    head = ChangePrFacts.head(url, runner: ChangePrFacts.method(:gh))
    host, owner, name, number = ChangePrFacts.parse_url(url)
    raise ChangePrFacts::Unreadable, "not a pull request URL: #{url}" unless number

    facts = Triage::GhLive.new.pr(host == 'github.com' ? "#{owner}/#{name}" : "#{host}/#{owner}/#{name}", number)
    { state: facts.state, ci: facts.ci, clean: facts.clean, unresolved_threads: facts.unresolved_threads, head: head[:sha], base: head[:base] }
  end

  # The aggregate of every GitHub check run (all pages) and the commit
  # statuses on one commit of the repo at `root`: any failure fails, any
  # pending is pending, and passed needs at least one passing signal. The
  # statuses count through the combined status's top-level state, which covers
  # every context, not the first page of its contexts list. Any read that fails
  # makes it 'unknown'.
  def live_commit_ci(root, sha, runner: ->(argv, dir) { Open3.capture2e(*argv, chdir: dir) })
    pages = gh_json(runner, root, [ 'gh', 'api', '--paginate', '--slurp', "repos/{owner}/{repo}/commits/#{sha}/check-runs?per_page=100" ])
    combined = gh_json(runner, root, [ 'gh', 'api', "repos/{owner}/{repo}/commits/#{sha}/status" ])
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
