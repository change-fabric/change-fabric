# frozen_string_literal: true

require 'json'

# GitHub CI at one exact commit, judged the way the merge guard and the ready
# bar both judge it (schema 0.40.0): every required context has a check run at
# exactly that sha from the required app, and the latest such run concluded
# success. Commit statuses never count: anyone with a token can post one.
#
# The required contexts are the base branch's protection list joined with the
# list pinned in the base branch's CHANGE.md (change_policy.required_checks),
# so a protection list that is empty or unreadable never drops a pinned check.
# When neither names a context (a branch with no protection, or protection with
# no required checks, and no pinned list) there is no CI to require and the
# caller skips the check, so a consumer repo with no CI keeps merging. An
# unreadable protection (403, 5xx, a timeout) is not "names none": with no
# pinned list it raises, unless CHANGE.md declares `required_checks: []`, the
# explicit opt-out.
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

  # `declared` is whether the base CHANGE.md has the required_checks key at
  # all; `pinned` is its list ([] when absent or empty).
  def contexts(api, repo, base, pinned, declared:)
    (protection_contexts(api, repo, base) + pinned).map(&:to_s).reject(&:empty?).uniq
  rescue ProtectionUnreadable
    return pinned unless pinned.empty?
    return [] if declared

    raise
  end

  # The protection's required contexts; [] for a 404 "Branch not protected"
  # (readable, names none). Any other failure raises ProtectionUnreadable.
  def protection_contexts(api, repo, base)
    data = JSON.parse(api.call("repos/#{repo}/branches/#{base}/protection/required_status_checks"))
    Array(data['contexts']) + Array(data['checks']).map { |check| check['context'] }
  rescue StandardError => e
    return [] if e.message.match?(NOT_PROTECTED)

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

  def verdict(runs, contexts:, sha:, app_id:)
    problems = contexts.filter_map { |context| problem(runs, context, sha, app_id) }
    return Verdict.new(:passed, []) if problems.empty?

    state = problems.any? { |kind, _| kind == :failed } ? :failed : :pending
    Verdict.new(state, problems.map(&:last))
  end

  # [kind, reason] for one context, or nil when its latest run from the
  # required app at exactly `sha` concluded success. Latest is the highest
  # check run id: a re-run gets a new id.
  def problem(runs, context, sha, app_id)
    named = runs.select { |run| run['name'] == context }
    here = named.select { |run| run['head_sha'] == sha }
    ours = here.select { |run| run.dig('app', 'id') == app_id }
    return missing(context, sha, app_id, named, here) if ours.empty?

    latest = ours.max_by { |run| run['id'].to_i }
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
