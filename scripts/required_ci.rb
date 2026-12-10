# frozen_string_literal: true

require 'json'
require 'set'

# GitHub CI at one exact commit, judged the way the merge guard and the ready
# bar both judge it (schema 0.40.0): every required context has a check run at
# exactly that sha, from the required app, posted by the workflow file the base
# CHANGE.md pins for it (change_policy.required_check_workflows), and the
# newest such run concluded success. Commit statuses never count: anyone with a
# token can post one. The workflow pin matters because every workflow posts as
# the same app (GitHub Actions), so without it a workflow the PR adds could
# post a later green run under a required name and hide the real red one.
#
# The required contexts are the base branch's protection list joined with the
# list pinned in the base branch's CHANGE.md (change_policy.required_checks),
# so a protection list that is empty or unreadable never drops a pinned check.
# A protection entry's own app_id is honored; required_check_app_id applies
# where protection names none. When neither names a context (a branch with no
# protection, or protection with no required checks, and no pinned list) there
# is no CI to require and the caller skips the check, so a consumer repo with
# no CI keeps merging. An unreadable protection (403, 5xx, a timeout) is not
# "names none": with no pinned list it raises, unless CHANGE.md declares
# `required_checks: []`, the explicit opt-out.
#
# `api` is a lambda taking `gh api` arguments and returning stdout, raising on
# failure; tests pass a fake and never reach GitHub.
module RequiredCi
  class Unreadable < StandardError; end

  # Branch protection could not be read, and the base CHANGE.md does not
  # settle which contexts are required.
  class ProtectionUnreadable < Unreadable; end

  NOT_PROTECTED = /Branch not protected/

  # state is :passed, :pending or :failed; reasons name each unmet context.
  Verdict = Struct.new(:state, :reasons) do
    def passed? = state == :passed
  end

  module_function

  # { context => app id from protection, or nil }. `declared` is whether the
  # base CHANGE.md has the required_checks key at all; `pinned` is its list
  # ([] when absent or empty).
  def contexts(api, repo, base, pinned, declared:)
    join(protection_contexts(api, repo, base), pinned)
  rescue ProtectionUnreadable
    return join({}, pinned) unless pinned.empty?
    return {} if declared

    raise
  end

  def join(protection, pinned)
    found = protection.dup
    pinned.each { |name| found[name] = nil unless found.key?(name) }
    found.reject { |name, _| name.to_s.empty? }
  end

  # The protection's required contexts with their app ids; {} for a 404
  # "Branch not protected" (readable, names none). Any other failure raises
  # ProtectionUnreadable.
  def protection_contexts(api, repo, base)
    data = JSON.parse(api.call("repos/#{repo}/branches/#{base}/protection/required_status_checks"))
    found = Array(data['contexts']).to_h { |name| [ name.to_s, nil ] }
    Array(data['checks']).each do |check|
      name = check['context'].to_s
      id = check['app_id']
      found[name] = id if id.is_a?(Integer) && id.positive?
      found[name] = nil unless found.key?(name)
    end
    found
  rescue StandardError => e
    return {} if e.message.match?(NOT_PROTECTED)

    raise ProtectionUnreadable, "the protection of #{base} could not be read (#{e.message[0, 200]}); a non-admin token is the common " \
                                'cause: declare change_policy.required_checks in the base CHANGE.md, or set it to [] to opt out'
  end

  def runs(api, repo, sha)
    pages = JSON.parse(api.call('--paginate', '--slurp', "repos/#{repo}/commits/#{sha}/check-runs?per_page=100"))
    raise Unreadable, 'the check runs response is not a list of pages' unless pages.is_a?(Array)

    pages.flat_map { |page| page.fetch('check_runs') }
  rescue JSON::ParserError, KeyError, TypeError, NoMethodError => e
    raise Unreadable, "the check runs could not be parsed (#{e.class})"
  end

  # A lambda from a check run to the path of the workflow file it is a job of,
  # or nil when it is not one of that run's jobs. The suite's workflow run is
  # read once per suite (actions/runs?check_suite_id=) and its jobs once per
  # run (all attempts). Membership matters because a workflow holding
  # `checks: write` can POST a check run under any name, and GitHub may file it
  # in the pinned workflow's suite; only a job the run itself started counts.
  # Unreadable raises, so the caller fails closed.
  def workflow_lookup(api, repo)
    suites = {}
    jobs = {}
    lambda do |run|
      suite = run.dig('check_suite', 'id') or raise Unreadable, 'a check run carries no check suite id'
      path, run_id = suites[suite] ||= suite_workflow(api, repo, suite)
      (jobs[run_id] ||= job_check_runs(api, repo, run_id)).include?(run['id']) ? path : nil
    end
  end

  def suite_workflow(api, repo, suite)
    data = JSON.parse(api.call("repos/#{repo}/actions/runs?check_suite_id=#{suite}"))
    found = Array(data['workflow_runs']).map { |run| [ run['path'].to_s, run['id'] ] }.uniq
    unless found.size == 1 && !found.first[0].empty? && found.first[1].is_a?(Integer)
      raise Unreadable, "the workflow of check suite #{suite} could not be read"
    end

    found.first
  rescue JSON::ParserError, TypeError, NoMethodError => e
    raise Unreadable, "the workflow of check suite #{suite} could not be parsed (#{e.class})"
  end

  # The check run ids of a workflow run's jobs: each job's id and the tail of
  # its check_run_url.
  def job_check_runs(api, repo, run_id)
    pages = JSON.parse(api.call('--paginate', '--slurp', "repos/#{repo}/actions/runs/#{run_id}/jobs?filter=all&per_page=100"))
    raise Unreadable, "the jobs of workflow run #{run_id} are not a list of pages" unless pages.is_a?(Array)

    pages.flat_map { |page| page.fetch('jobs') }.flat_map do |job|
      tail = job['check_run_url'].to_s[%r{/check-runs/(\d+)\z}, 1]
      [ job['id'], tail&.to_i ].compact
    end.to_set
  rescue JSON::ParserError, KeyError, TypeError, NoMethodError => e
    raise Unreadable, "the jobs of workflow run #{run_id} could not be parsed (#{e.class})"
  end

  # `contexts` is { name => app id or nil }; nil means `app_id`. `workflows` is
  # change_policy.required_check_workflows; `workflow_of` a workflow_lookup.
  def verdict(runs, contexts:, sha:, app_id:, workflows:, workflow_of:)
    problems = contexts.filter_map do |context, own_app|
      problem(runs, context, sha: sha, app_id: own_app || app_id, pin: workflows[context], workflow_of: workflow_of)
    end
    return Verdict.new(:passed, []) if problems.empty?

    state = problems.any? { |kind, _| kind == :failed } ? :failed : :pending
    Verdict.new(state, problems.map(&:last))
  end

  # [kind, reason] for one context, or nil when its newest run from the
  # required app and the pinned workflow at exactly `sha` concluded success.
  # Newest is the highest check run id: a re-run gets a new id. A candidate
  # with no id is unreadable, never id 0.
  def problem(runs, context, sha:, app_id:, pin:, workflow_of:)
    unless pin
      return [ :failed, "#{context} has no pinned workflow; add change_policy.required_check_workflows.#{context}: " \
                        '<the workflow file that defines it> to the base CHANGE.md' ]
    end

    named = runs.select { |run| run['name'] == context }
    here = named.select { |run| run['head_sha'] == sha }
    ours = here.select { |run| run.dig('app', 'id') == app_id }
    return missing(context, sha, app_id, named, here) if ours.empty?

    ours.each { |run| raise Unreadable, "a #{context} check run carries no id" unless run['id'].is_a?(Integer) }
    pinned = ours.select { |run| workflow_of.call(run) == pin }
    if pinned.empty?
      return [ :failed, "#{context} has a check run at #{sha[0, 12]} only from a workflow other than #{pin}, or not as one of its jobs" ]
    end

    latest = pinned.max_by { |run| run['id'] }
    return [ :pending, "#{context} is #{latest['status'] || 'not started'}" ] unless latest['status'] == 'completed'
    return nil if latest['conclusion'] == 'success'

    [ :failed, "#{context} concluded #{latest['conclusion'] || 'with no conclusion'}" ]
  end

  def missing(context, sha, app_id, named, here)
    if here.any?
      apps = here.map { |run| run.dig('app', 'id').inspect }.uniq.join(', ')
      return [ :failed, "#{context} has a check run only from app #{apps}, not the required app #{app_id}" ]
    end
    return [ :failed, "#{context} has a check run only at another sha, not #{sha[0, 12]}" ] if named.any?

    [ :pending, "#{context} has no check run at #{sha[0, 12]}" ]
  end
end
