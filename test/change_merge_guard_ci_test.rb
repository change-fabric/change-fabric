# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"
require_relative "../scripts/change_merge_guard"
require_relative "../scripts/change_gate_store"

# The merge guard's GitHub CI check (schema 0.40.0) over a fake `gh api`: the
# required contexts come from branch protection joined with the base
# CHANGE.md's change_policy.required_checks, and each needs its latest check
# run at exactly the head sha, from GitHub Actions, concluded success. Nothing
# here reaches GitHub.
class ChangeMergeGuardCiTest < Minitest::Test
  SHA = "a1" * 20
  OTHER = "b2" * 20
  URL = "https://github.com/acme/widgets/pull/7"
  CONTEXTS = %w[ci platform platform-web].freeze
  ACTIONS = 15_368
  FORBIDDEN = "gh api failed: gh: Resource not accessible by integration (HTTP 403)"
  NOT_PROTECTED = "gh api failed: gh: Branch not protected (HTTP 404)"
  CI_YML = ".github/workflows/ci.yml"
  # Check suite id to the workflow file whose run owns it. Suite 2 is a
  # workflow a PR added; suite 9 cannot be read.
  SUITES = { 1 => CI_YML, 2 => ".github/workflows/zz.yml", 3 => CI_YML }.freeze

  # The jobs of the workflow run a suite maps to: every run in that suite not
  # flagged `job: false`. A job names its check run by id, or (url: true) only
  # by the tail of its check_run_url, which no longer counts. Suite 3's run cannot list its jobs.
  def self.jobs_for(runs, suite)
    runs.select { |run| run.dig("check_suite", "id") == suite && run["_job"] != false }.map do |run|
      if run["_url"]
        { "id" => run["id"].to_i + 100_000, "check_run_url" => "https://api.github.com/repos/acme/widgets/check-runs/#{run['id']}" }
      else
        { "id" => run["id"], "check_run_url" => "https://api.github.com/repos/acme/widgets/check-runs/#{run['id']}" }
      end
    end
  end
  PINS = { "ci" => CI_YML, "platform" => CI_YML, "platform-web" => CI_YML, "extra" => CI_YML }.freeze

  # A guard whose PR reads, base policy and `gh api` are fakes. `reads` are
  # successive PR views (base, head), the last repeating; `protection` is a
  # context list or an error message; `runs` a check-run list or an error.
  class Guard < ChangeMergeGuard
    attr_reader :calls, :hostname

    def initialize(event, root:, policy:, protection:, runs:, reads:, waived: false)
      super(event)
      @root = root
      @policy = policy
      @protection = protection
      @runs = runs
      @reads = reads.dup
      @waived = waived
      @calls = []
    end

    private

    def repo_root = @root
    def changed_files(_url, _base = nil, _head = nil) = @waived ? [ "scripts/x_guard.rb" ] : []
    def autopilot_waives?(*) = @waived
    def base_policy(*) = @policy

    def pr_facts
      read = @reads.size > 1 ? @reads.shift : @reads.first
      [ "main", read, URL, "1" ]
    end

    def ci_api(hostname)
      @hostname = hostname
      lambda do |*args|
        path = args.last
        @calls << path
        if path.include?("/protection/")
          raise ChangePrFacts::Unreadable, @protection if @protection.is_a?(String)

          apps = @protection.is_a?(Hash) ? @protection : @protection.to_h { |name| [ name, ACTIONS ] }
          JSON.generate("contexts" => apps.keys, "checks" => apps.map { |name, id| { "context" => name, "app_id" => id } })
        elsif (suite = path[/check_suite_id=(\d+)/, 1])
          workflow = SUITES[suite.to_i] or raise ChangePrFacts::Unreadable, "gh api failed: HTTP 502"
          JSON.generate("workflow_runs" => [ { "path" => workflow, "id" => 500 + suite.to_i } ])
        elsif (run_id = path[%r{actions/runs/(\d+)/jobs}, 1])
          suite = run_id.to_i - 500
          raise ChangePrFacts::Unreadable, "gh api failed: HTTP 502 listing jobs" if suite == 3

          JSON.generate([ { "jobs" => ChangeMergeGuardCiTest.jobs_for(@runs, suite) } ])
        elsif path.include?("/check-runs")
          raise ChangePrFacts::TimedOut, "the merge check did not finish within 25s" if @runs == :timeout

          JSON.generate([ { "check_runs" => @runs } ])
        else
          JSON.generate("state" => "success", "statuses" => [ { "context" => "ci", "state" => "success" } ])
        end
      end
    end
  end

  def setup
    @home = Dir.mktmpdir
    @prev = Dir.home
    ENV["HOME"] = @home
    ENV.delete("CF_ALLOW_UNGATED_MERGE")
    @root = Dir.mktmpdir
    File.write(File.join(@root, "CHANGE.md"), "---\nchange_policy: {}\n---\n")
    ChangeGateStore.new(SHA).record(scope: "all", status: "pass", project: "app", lanes: {}, report: "r.md")
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
    FileUtils.remove_entry(@root)
  end

  def policy(**extra)
    body = { "promotion" => { "main" => { "require_change_pass" => true } },
             "admin_bypass" => { "allowed" => true, "require_change_pass" => true, "carve_out_paths" => [ "scripts/*guard*.rb" ] } }
    body["required_check_workflows"] = PINS
    extra.each { |key, value| body[key.to_s] = value }
    ChangePolicy.new(body, "base")
  end

  def run_of(name, conclusion = "success", status: "completed", sha: SHA, app: ACTIONS, id: 100, suite: 1, job: true, url: false)
    { "id" => id, "name" => name, "head_sha" => sha, "status" => status, "conclusion" => conclusion, "app" => { "id" => app },
      "check_suite" => { "id" => suite }, "_job" => job, "_url" => url }
  end

  def green = CONTEXTS.each_with_index.map { |name, index| run_of(name, id: 100 + index) }

  def with_ci(run) = green.reject { |other| other["name"] == run["name"] } + [ run ]

  def merge(flags = "--squash") = "gh pr merge 7 #{flags} --match-head-commit #{SHA}"

  # The deny reason, or nil when allowed. Leaves the guard in @guard.
  def verdict(command: merge, runs: green, protection: CONTEXTS, reads: [ SHA ], policy: self.policy(required_checks: CONTEXTS), waived: false)
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command }, "cwd" => @root }
    @guard = Guard.new(event, root: @root, policy: policy, protection: protection, runs: runs, reads: reads, waived: waived)
    io = StringIO.new
    @guard.emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  def assert_ci_deny(reason, pattern)
    refute_nil reason, "expected a deny"
    assert_match(/GitHub CI/, reason)
    assert_match(pattern, reason)
  end

  # --- the matrix ---

  def test_all_three_passing_allows
    assert_nil verdict
  end

  %w[skipped neutral cancelled timed_out action_required failure stale].each do |conclusion|
    define_method("test_a_#{conclusion}_conclusion_denies_naming_the_context") do
      assert_ci_deny verdict(runs: with_ci(run_of("platform", conclusion))), /platform concluded #{conclusion}/
    end
  end

  def test_a_missing_context_denies
    assert_ci_deny verdict(runs: green.reject { |run| run["name"] == "platform-web" }), /platform-web has no check run at #{SHA[0, 12]}/
  end

  def test_a_same_name_check_run_from_another_app_does_not_count
    assert_ci_deny verdict(runs: with_ci(run_of("ci", app: 999))), /ci has a check run only from app 999, not the required app 15368/
  end

  def test_a_check_run_at_a_different_sha_does_not_count
    assert_ci_deny verdict(runs: with_ci(run_of("ci", sha: OTHER))), /ci has a check run only at another sha/
  end

  def test_a_newer_failing_rerun_after_an_older_success_denies
    runs = green + [ run_of("ci", "failure", id: 900) ]
    assert_ci_deny verdict(runs: runs), /ci concluded failure/
  end

  def test_an_older_failure_then_a_newer_success_allows
    assert_nil verdict(runs: green.map { |run| run.merge("id" => run["id"] + 500) } + [ run_of("ci", "failure", id: 1) ])
  end

  def test_a_rerun_race_older_success_newer_in_progress_denies
    runs = green + [ run_of("ci", nil, status: "in_progress", id: 900) ]
    assert_ci_deny verdict(runs: runs), /ci is in_progress/
  end

  def test_an_in_progress_run_denies
    assert_ci_deny verdict(runs: with_ci(run_of("platform", nil, status: "queued"))), /platform is queued/
  end

  def test_an_api_timeout_fails_closed_with_the_escape_hatch
    reason = verdict(runs: :timeout)
    assert_match(/could not be read .*did not finish/, reason)
    assert_match(/CF_ALLOW_UNGATED_MERGE=1/, reason)
    assert_match(/change_override\.rb/, reason)
  end

  def test_a_commit_status_named_ci_does_not_count
    reason = verdict(runs: green.reject { |run| run["name"] == "ci" })
    assert_ci_deny reason, /ci has no check run/
    refute(@guard.calls.any? { |path| path.include?("/status") }, "the guard must never read commit statuses")
  end

  def test_a_head_pushed_after_the_read_denies
    reason = verdict(reads: [ SHA, OTHER ])
    refute_nil reason
    assert_match(/head moved from #{SHA[0, 12]} after GitHub CI was read/, reason)
  end

  # A {owner}/{repo} placeholder would let gh fill the repo from the cwd or
  # GH_REPO; every read must name the PR URL's repo outright.
  def test_every_read_names_the_prs_repository_not_a_placeholder
    assert_nil verdict
    refute_empty @guard.calls
    @guard.calls.each { |path| assert_match(%r{\Arepos/acme/widgets/}, path) }
  end

  def test_check_runs_are_read_at_the_exact_head
    verdict
    assert_includes @guard.calls, "repos/acme/widgets/commits/#{SHA}/check-runs?per_page=100"
  end

  # --- where the contexts come from ---

  def test_protection_listing_no_contexts_still_gates_on_the_change_md_list
    assert_ci_deny verdict(protection: [], runs: with_ci(run_of("ci", "cancelled"))), /ci concluded cancelled/
  end

  def test_protection_only_contexts_gate
    assert_ci_deny verdict(policy: policy, protection: %w[ci], runs: []), /ci has no check run/
  end

  def test_protection_contexts_join_the_change_md_list
    reason = verdict(protection: %w[extra], runs: green)
    assert_ci_deny reason, /extra has no check run/
  end

  def test_change_md_only_contexts_gate
    assert_ci_deny verdict(protection: NOT_PROTECTED, runs: []), /ci has no check run/
  end

  def test_neither_naming_a_context_requires_no_ci
    assert_nil verdict(policy: policy, protection: [], runs: [])
    refute(@guard.calls.any? { |path| path.include?("/check-runs") })
  end

  def test_not_protected_with_the_key_absent_skips
    assert_nil verdict(policy: policy, protection: NOT_PROTECTED, runs: [])
  end

  def test_forbidden_protection_with_the_key_absent_denies_naming_the_fix
    reason = verdict(policy: policy, protection: FORBIDDEN, runs: green)
    refute_nil reason
    assert_match(/protection of main could not be read/, reason)
    assert_match(/declare change_policy\.required_checks in the base CHANGE\.md, or set it to \[\] to opt out/, reason)
    assert_match(/CF_ALLOW_UNGATED_MERGE=1/, reason)
  end

  def test_forbidden_protection_with_an_explicit_empty_list_skips
    assert_nil verdict(policy: policy(required_checks: []), protection: FORBIDDEN, runs: [])
  end

  def test_forbidden_protection_with_a_listed_context_runs_the_check
    assert_ci_deny verdict(policy: policy(required_checks: %w[ci]), protection: FORBIDDEN, runs: []), /ci has no check run/
    assert_nil verdict(policy: policy(required_checks: %w[ci]), protection: FORBIDDEN, runs: [ run_of("ci") ])
  end

  MALFORMED_FIX = /malformed.*Fix it on the base branch: required_checks must be a list of check run names \(or \[\] to opt out\), required_check_app_id a positive integer/

  def test_a_malformed_required_checks_fails_closed_naming_the_fix
    assert_match MALFORMED_FIX, verdict(policy: policy(required_checks: "ci"))
  end

  def test_a_malformed_required_check_app_id_fails_closed_naming_the_fix
    assert_match MALFORMED_FIX, verdict(policy: policy(required_checks: CONTEXTS, required_check_app_id: "15368"))
  end

  # --- the workflow pin: every workflow posts as GitHub Actions ---

  def test_a_newer_green_run_from_a_workflow_the_pr_added_does_not_hide_a_red_one
    runs = with_ci(run_of("ci", "failure", id: 10)) + [ run_of("ci", id: 11, suite: 2) ]
    assert_ci_deny verdict(runs: runs), /ci concluded failure/
  end

  def test_a_run_only_from_an_unpinned_workflow_denies
    assert_ci_deny verdict(runs: with_ci(run_of("ci", suite: 2))), /ci has a check run at #{SHA[0, 12]} only from a workflow other than #{CI_YML}/
  end

  def test_a_pinned_rerun_newer_than_an_old_failure_passes
    assert_nil verdict(runs: with_ci(run_of("ci", "failure", id: 10)) + [ run_of("ci", id: 11) ])
  end

  def test_an_api_created_run_in_the_pinned_suite_that_is_not_a_job_does_not_count
    runs = with_ci(run_of("ci", "failure", id: 10)) + [ run_of("ci", id: 11, job: false) ]
    assert_ci_deny verdict(runs: runs), /ci concluded failure/
  end

  # On Actions a job's id is its check run id: a job whose check_run_url
  # merely ends in the run's id names some other check run.
  def test_a_job_named_only_by_its_check_run_url_tail_does_not_count
    assert_ci_deny verdict(runs: with_ci(run_of("ci", url: true))), /ci has a check run at \h+ only from a workflow other than/
  end

  def test_an_unreadable_jobs_list_fails_closed
    reason = verdict(runs: with_ci(run_of("ci", suite: 3)))
    assert_match(/could not be read \(gh api failed: HTTP 502 listing jobs\)/, reason.to_s)
    assert_match(/CF_ALLOW_UNGATED_MERGE=1/, reason)
  end

  def test_a_check_run_with_no_id_fails_closed
    reason = verdict(runs: with_ci(run_of("ci", id: nil)))
    assert_match(/could not be read \(a ci check run carries no id\)/, reason.to_s)
  end

  def test_every_read_names_the_github_host_explicitly
    verdict
    assert_equal [ "--hostname", "github.com" ], @guard.hostname
  end

  def test_unreadable_workflow_info_denies_with_the_escape_hatch
    reason = verdict(runs: with_ci(run_of("ci", suite: 9)))
    refute_nil reason, "an unreadable workflow run must deny, not pass"
    assert_match(/could not be read \(gh api failed: HTTP 502\)/, reason)
    assert_match(/CF_ALLOW_UNGATED_MERGE=1/, reason)
  end

  def test_a_context_with_no_pinned_workflow_denies_naming_the_fix
    reason = verdict(policy: policy(required_checks: CONTEXTS, required_check_workflows: { "ci" => CI_YML }))
    assert_ci_deny reason, /platform has no pinned workflow; add change_policy\.required_check_workflows\.platform/
  end

  def test_a_malformed_required_check_workflows_fails_closed
    assert_match(/required_check_workflows a map of check run name to workflow file path/,
                 verdict(policy: policy(required_checks: CONTEXTS, required_check_workflows: [ CI_YML ])))
  end

  def test_a_protection_app_id_wins_over_required_check_app_id
    runs = green.map { |run| run["name"] == "ci" ? run.merge("app" => { "id" => 77 }) : run }
    protection = { "ci" => 77, "platform" => ACTIONS, "platform-web" => ACTIONS }
    assert_nil verdict(protection: protection, runs: runs)
    assert_ci_deny verdict(protection: protection, runs: green), /ci has a check run only from app 15368, not the required app 77/
  end

  # Where protection names no app id (here it names no contexts), required_check_app_id decides.
  def test_a_custom_app_id_is_honored
    runs = green.map { |run| run.merge("app" => { "id" => 42 }) }
    assert_nil verdict(policy: policy(required_checks: CONTEXTS, required_check_app_id: 42), protection: [], runs: runs)
    assert_ci_deny verdict(protection: [], runs: runs), /not the required app 15368/
  end

  # --- every landing form the guard recognizes ---

  def test_the_admin_path_is_gated
    reason = verdict(command: merge("--squash --admin"), runs: [])
    assert_ci_deny reason, /admin-bypass merge into 'main'/
    assert_nil verdict(command: merge("--squash --admin"))
  end

  [ "--squash", "--squash --admin", "--squash --auto", "--merge", "--rebase", "--squash -R acme/widgets" ].each do |flags|
    define_method("test_the_plain_merge_form_#{flags.tr(' -/', '_')}_is_gated") do
      assert_ci_deny verdict(command: merge(flags), runs: with_ci(run_of("ci", "failure"))), /ci concluded failure/
      assert_nil verdict(command: merge(flags))
    end
  end

  def test_a_url_target_is_gated
    command = "gh pr merge #{URL} --squash --match-head-commit #{SHA}"
    assert_ci_deny verdict(command: command, runs: []), /no check run/
    assert_nil verdict(command: command)
  end

  def test_a_cd_prefixed_merge_is_gated
    command = "cd #{@root} && #{merge}"
    assert_ci_deny verdict(command: command, runs: []), /no check run/
    assert_nil verdict(command: command)
  end

  def test_an_autopilot_waiver_does_not_waive_ci
    reason = verdict(waived: true, runs: with_ci(run_of("ci", "failure")))
    assert_ci_deny reason, /ci concluded failure/
    assert_nil verdict(waived: true)
  end

  # The API, alias, chained and unreadable forms are denied by the shape check
  # whatever CI says, so none of them lands a red head. Each asserts its own
  # shape denial, so a CI deny cannot make it pass.
  {
    "rest_put" => [ "gh api -X PUT repos/acme/widgets/pulls/7/merge", /merging through `gh api` or a `gh alias` skips/ ],
    "graphql_mutation" => [ "gh api graphql -f query='mutation { mergePullRequest(input: {pullRequestId: \"x\"}) { clientMutationId } }'",
                            /merging through `gh api` or a `gh alias` skips/ ],
    "graphql_file" => [ "gh api graphql -F query=@merge.gql", /reads its query from a file/ ],
    "alias_set" => [ "gh alias set m 'pr merge'", /merging through `gh api` or a `gh alias` skips/ ],
    "chained" => [ "gh pr merge 7 --squash --match-head-commit #{SHA} && echo done", /chained with other commands/ ],
    "bash_c" => [ "bash -c 'gh pr merge 7 --squash'", /in a form the guard cannot read/ ]
  }.each do |name, (command, shape)|
    define_method("test_the_#{name}_form_gets_the_shape_denial_even_with_green_ci") do
      reason = verdict(command: command)
      refute_nil reason, "#{command} must be denied"
      assert_match shape, reason
      refute_match(/GitHub CI/, reason)
    end
  end
end
