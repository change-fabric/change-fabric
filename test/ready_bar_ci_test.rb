# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "tmpdir"
require "fileutils"
require_relative "../scripts/ready_bar"

# ReadyBar.live_commit_ci under the merge guard's rule (schema 0.40.0), over a
# fake gh runner: each required context's latest check run at exactly the sha,
# from GitHub Actions, concluded success. Nothing here reaches GitHub.
class ReadyBarCiTest < Minitest::Test
  SHA = "c3" * 20
  OTHER = "d4" * 20
  CONTEXTS = %w[ci platform platform-web].freeze
  ACTIONS = 15_368
  Status = Struct.new(:success?)
  FORBIDDEN = "gh: Resource not accessible by integration (HTTP 403)"
  NOT_PROTECTED = "gh: Branch not protected (HTTP 404)"
  CI_YML = ".github/workflows/ci.yml"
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
  PINS = { "ci" => CI_YML, "platform" => CI_YML, "platform-web" => CI_YML }.freeze

  def setup
    @root = Dir.mktmpdir
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def policy(**extra)
    body = { "promotion" => { "main" => { "require_change_pass" => true } } }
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

  # `protection` is a context list or a gh error; `runs` a check-run list, or
  # :timeout for a failed read. The combined status always reads success.
  def ci(runs: green, protection: CONTEXTS, policy: self.policy(required_checks: CONTEXTS), base: "main", repo: "acme/widgets")
    @calls = []
    @argvs = []
    runner = lambda do |argv, _dir|
      path = argv.last
      @calls << path
      @argvs << argv
      if path.include?("/protection/")
        next [ protection, Status.new(false) ] if protection.is_a?(String)

        [ JSON.generate("contexts" => protection), Status.new(true) ]
      elsif (suite = path[/check_suite_id=(\d+)/, 1])
        workflow = SUITES[suite.to_i]
        next [ "HTTP 502", Status.new(false) ] unless workflow

        [ JSON.generate("workflow_runs" => [ { "path" => workflow, "id" => 500 + suite.to_i } ]), Status.new(true) ]
      elsif (run_id = path[%r{actions/runs/(\d+)/jobs}, 1])
        suite = run_id.to_i - 500
        next [ "HTTP 502 listing jobs", Status.new(false) ] if suite == 3

        [ JSON.generate([ { "jobs" => ReadyBarCiTest.jobs_for(runs, suite) } ]), Status.new(true) ]
      elsif path.include?("/check-runs")
        next [ "timed out", Status.new(false) ] if runs == :timeout

        [ JSON.generate([ { "check_runs" => runs } ]), Status.new(true) ]
      else
        [ JSON.generate("state" => "success", "total_count" => 1, "statuses" => [ { "state" => "success" } ]), Status.new(true) ]
      end
    end
    ReadyBar.live_commit_ci(@root, SHA, policy, base, repo, runner: runner)
  end

  def test_all_three_passing_is_passed
    assert_equal "passed", ci
  end

  %w[skipped neutral cancelled timed_out action_required failure].each do |conclusion|
    define_method("test_a_#{conclusion}_conclusion_is_failed") do
      assert_equal "failed: platform concluded #{conclusion}", ci(runs: with_ci(run_of("platform", conclusion)))
    end
  end

  def test_a_missing_context_is_pending
    assert_equal "pending: platform-web has no check run at #{SHA[0, 12]}", ci(runs: green.first(2))
  end

  def test_a_same_name_run_from_another_app_does_not_count
    assert_match(/\Afailed: ci has a check run only from app 999/, ci(runs: with_ci(run_of("ci", app: 999))))
  end

  def test_a_run_at_another_sha_does_not_count
    assert_match(/\Afailed: ci has a check run only at another sha/, ci(runs: with_ci(run_of("ci", sha: OTHER))))
  end

  def test_a_newer_failing_rerun_after_an_older_success_is_failed
    assert_equal "failed: ci concluded failure", ci(runs: green + [ run_of("ci", "failure", id: 900) ])
  end

  def test_a_rerun_race_older_success_newer_in_progress_is_pending
    assert_equal "pending: ci is in_progress", ci(runs: green + [ run_of("ci", nil, status: "in_progress", id: 900) ])
  end

  def test_an_unreadable_check_run_list_is_unknown
    assert_match(/\Aunknown \(gh api .*check-runs.* failed/, ci(runs: :timeout))
  end

  def test_a_commit_status_never_stands_in_for_a_check_run
    assert_match(/\Apending: ci has no check run/, ci(runs: green.reject { |run| run["name"] == "ci" }))
    refute(@calls.any? { |path| path.end_with?("/status") })
  end

  def test_protection_listing_none_still_gates_on_the_change_md_list
    assert_equal "failed: ci concluded cancelled", ci(protection: [], runs: with_ci(run_of("ci", "cancelled")))
  end

  def test_protection_only_contexts_gate
    assert_match(/\Apending: ci has no check run/, ci(policy: policy, protection: %w[ci], runs: []))
  end

  def test_neither_naming_a_context_falls_back_to_the_aggregate
    assert_equal "passed", ci(policy: policy, protection: NOT_PROTECTED, runs: [])
  end

  def test_forbidden_protection_with_the_key_absent_is_unknown_naming_the_fix
    assert_match(/\Aunknown \(.*set it to \[\] to opt out/, ci(policy: policy, protection: FORBIDDEN))
  end

  def test_forbidden_protection_with_an_explicit_empty_list_falls_back
    assert_equal "passed", ci(policy: policy(required_checks: []), protection: FORBIDDEN, runs: [])
  end

  def test_forbidden_protection_with_a_listed_context_runs_the_check
    assert_match(/\Apending: ci has no check run/, ci(policy: policy(required_checks: %w[ci]), protection: FORBIDDEN, runs: []))
  end

  def test_a_release_without_a_base_reads_only_the_pinned_list
    assert_equal "passed", ci(base: nil)
    refute(@calls.any? { |path| path.include?("/protection/") })
  end

  def test_a_newer_green_run_from_a_workflow_the_pr_added_does_not_hide_a_red_one
    assert_equal "failed: ci concluded failure", ci(runs: with_ci(run_of("ci", "failure", id: 10)) + [ run_of("ci", id: 11, suite: 2) ])
  end

  def test_a_run_only_from_an_unpinned_workflow_is_failed
    assert_match(/\Afailed: ci has a check run at .* only from a workflow other than/, ci(runs: with_ci(run_of("ci", suite: 2))))
  end

  def test_a_pinned_rerun_newer_than_an_old_failure_passes
    assert_equal "passed", ci(runs: with_ci(run_of("ci", "failure", id: 10)) + [ run_of("ci", id: 11) ])
  end

  def test_an_api_created_run_in_the_pinned_suite_that_is_not_a_job_does_not_count
    assert_equal "failed: ci concluded failure", ci(runs: with_ci(run_of("ci", "failure", id: 10)) + [ run_of("ci", id: 11, job: false) ])
  end

  # On Actions a job's id is its check run id: a job whose check_run_url
  # merely ends in the run's id names some other check run.
  def test_a_job_named_only_by_its_check_run_url_tail_does_not_count
    assert_match(/\Afailed: ci has a check run at \h+ only from a workflow other than/, ci(runs: with_ci(run_of("ci", url: true))))
  end

  def test_an_unreadable_jobs_list_is_unknown
    assert_match(/\Aunknown \(gh api .*jobs.* failed: HTTP 502 listing jobs/, ci(runs: with_ci(run_of("ci", suite: 3))))
  end

  def test_a_check_run_with_no_id_is_unknown
    assert_equal "unknown (a ci check run carries no id)", ci(runs: with_ci(run_of("ci", id: nil)))
  end

  def test_every_read_names_the_github_host_explicitly
    previous = ENV.fetch("GH_HOST", nil)
    ENV["GH_HOST"] = "ghe.example.com"
    assert_equal "passed", ci
    refute_empty @argvs
    @argvs.each { |argv| assert_equal [ "gh", "api", "--hostname", "github.com" ], argv.first(4) }
  ensure
    previous ? ENV["GH_HOST"] = previous : ENV.delete("GH_HOST")
  end

  def test_unreadable_workflow_info_is_unknown
    assert_match(/\Aunknown \(gh api .*check_suite_id=9 failed/, ci(runs: with_ci(run_of("ci", suite: 9))))
  end

  # gh would otherwise take {owner}/{repo} from the cwd or GH_REPO: every read
  # names the PR's repository explicitly.
  def test_every_read_names_the_prs_repository_even_with_gh_repo_set
    previous = ENV.fetch("GH_REPO", nil)
    ENV["GH_REPO"] = "someone/else"
    assert_equal "passed", ci
    refute_empty @calls
    @calls.each { |path| assert_match(%r{\Arepos/acme/widgets/}, path) }
  ensure
    previous ? ENV["GH_REPO"] = previous : ENV.delete("GH_REPO")
  end

  def test_the_carve_out_check_passes_the_pr_url_repository
    seen = []
    via = ReadyBar::Sources.new(pr: ->(_url) { { state: "OPEN", clean: true, unresolved_threads: 0, head: SHA, base: "main" } },
                                commit_ci: lambda { |_root, _sha, _policy, _base, repo|
                                  seen << repo
                                  "passed"
                                },
                                change_pass: ->(*) { true }, ancestor: ->(*) { true }, base_policy: ->(*) { nil })
    ReadyBar.check(@root, type: "carve-out", pr_url: "https://github.com/acme/widgets/pull/7", sha: SHA, via: via)
    assert_equal [ "acme/widgets" ], seen
  end

  def test_an_unresolvable_repository_is_unknown
    assert_match(/\Aunknown \(the repository could not be resolved\)/, ReadyBar.live_commit_ci(@root, SHA, policy, "main", nil))
  end

  # The spec (0.40.0): CI green means GitHub CI at the exact head; a red
  # required context is unmet and named.
  def test_the_ready_bar_item_for_red_ci_names_the_failed_context_and_the_sha
    item = ReadyBar.ci_item(ci(runs: with_ci(run_of("ci", "failure"))), SHA)
    refute_nil item
    assert_match(/\AGitHub CI is /, item)
    assert_includes item, "ci concluded failure"
    assert_includes item, SHA[0, 7]
  end

  # A release reads CI from its origin's host, not github.com.
  # A tag goes to the push URL, so a push URL naming another repo is refused.
  def test_a_release_whose_push_url_names_another_repo_has_no_ci_repo
    Dir.mktmpdir do |dir|
      system("git", "init", "-q", dir, exception: true)
      system("git", "-C", dir, "remote", "add", "origin", "https://github.com/acme/widgets.git", exception: true)
      system("git", "-C", dir, "remote", "set-url", "--push", "origin", "git@github.com:evil/widgets.git", exception: true)
      assert_nil ReadyBar.origin_ci_repo(dir)
      system("git", "-C", dir, "remote", "set-url", "--push", "origin", "git@github.com:acme/widgets.git", exception: true)
      assert_equal "acme/widgets", ReadyBar.origin_ci_repo(dir)
      system("git", "-C", dir, "config", "--unset", "remote.origin.pushurl", exception: true)
      system("git", "-C", dir, "config", "url.git@github.com:evil/.pushInsteadOf", "https://github.com/acme/", exception: true)
      assert_nil ReadyBar.origin_ci_repo(dir), "a pushInsteadOf rewrite sends the tag to another repo"
    end
  end

  # A tag push goes to every push URL, so each one must name the fetch repo.
  def test_a_second_push_url_naming_another_repo_gives_no_ci_repo
    Dir.mktmpdir do |dir|
      system("git", "init", "-q", dir, exception: true)
      system("git", "-C", dir, "remote", "add", "origin", "https://github.com/acme/widgets.git", exception: true)
      system("git", "-C", dir, "remote", "set-url", "--add", "--push", "origin", "git@github.com:acme/widgets.git", exception: true)
      assert_equal "acme/widgets", ReadyBar.origin_ci_repo(dir)
      system("git", "-C", dir, "remote", "set-url", "--add", "--push", "origin", "git@github.com:evil/widgets.git", exception: true)
      assert_nil ReadyBar.origin_ci_repo(dir)
    end
  end

  def test_a_release_origin_on_another_host_keeps_its_host
    Dir.mktmpdir do |dir|
      system("git", "init", "-q", dir, exception: true)
      system("git", "-C", dir, "remote", "add", "origin", "git@ghe.example.com:acme/widgets.git", exception: true)
      assert_equal "ghe.example.com/acme/widgets", ReadyBar.origin_ci_repo(dir)
      system("git", "-C", dir, "remote", "set-url", "origin", "https://github.com/acme/widgets.git", exception: true)
      assert_equal "acme/widgets", ReadyBar.origin_ci_repo(dir)
    end
  end
end
