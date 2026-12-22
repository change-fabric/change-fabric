# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "openssl"
require_relative "support/phone_console"
require_relative "../scripts/ready_bar"
require_relative "../scripts/change_override_store"
require_relative "../scripts/cf_project_identity"

# ReadyBar.check: the unmet items that keep a carve-out or release request
# from reaching the phone. Every fact comes from a stub source, so each test
# names the one fact that is off and the one line it must produce.
class ReadyBarTest < Minitest::Test
  HEAD = "a" * 40
  PR = "https://github.com/acme/widgets/pull/7"
  READY_PR = { state: "OPEN", clean: true, unresolved_threads: 0, head: HEAD, base: "main" }.freeze

  def setup
    @root = Dir.mktmpdir
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def via(pr: {}, commit_ci: "passed", change_pass: true, ancestor: true, seen: [], base_policy: ->(_url, _base, _head) { nil })
    ReadyBar::Sources.new(pr: ->(_url) { READY_PR.merge(pr) }, commit_ci: ->(_root, _sha, _policy, _base, _repo) { commit_ci },
                          change_pass: lambda { |_root, sha, profile, apps, _policy|
                            seen << [ sha, profile, apps ]
                            change_pass
                          }, ancestor: ->(_root, _sha, _branch) { ancestor }, base_policy: base_policy)
  end

  def carve_out(sha: HEAD, **facts) = ReadyBar.check(@root, type: "carve-out", pr_url: PR, sha: sha, via: via(**facts))

  def release(**facts) = ReadyBar.check(@root, type: "release", tag: "skills/v1.0.0", sha: HEAD, via: via(**facts))

  def write_policy(rule)
    File.write(File.join(@root, "CHANGE.md"), "---\nchange_policy:\n  promotion:\n    tag:skills/v*: #{rule}\n---\n\nbody\n")
  end

  # The release reads CI from its origin's host: a ghe origin names that host.
  def test_a_release_names_its_origins_host_for_ci
    system("git", "init", "-q", @root, exception: true)
    system("git", "-C", @root, "remote", "add", "origin", "git@ghe.example.com:acme/widgets.git", exception: true)
    repos = []
    sources = via
    sources.commit_ci = lambda { |_root, _sha, _policy, _base, repo|
      repos << repo
      "passed"
    }
    ReadyBar.check(@root, type: "release", tag: "skills/v1.0.0", sha: HEAD, via: sources)
    assert_equal [ "ghe.example.com/acme/widgets" ], repos
  end

  def test_a_carve_out_at_the_bar_has_no_unmet_item
    assert_empty carve_out
  end

  def test_a_closed_pr_is_unmet
    assert_equal [ "PR is MERGED, not OPEN" ], carve_out(pr: { state: "MERGED" })
  end

  def test_a_head_other_than_the_signed_sha_is_unmet
    assert_equal [ "PR head aaaaaaa is not the signed sha bbbbbbb" ], carve_out(sha: "b" * 40)
  end

  def test_a_nil_sha_means_the_pr_head
    seen = []
    assert_empty ReadyBar.check(@root, type: "carve-out", pr_url: PR, sha: nil, via: via(seen: seen))
    assert_equal HEAD, seen.first.first
  end

  def test_red_github_ci_is_unmet
    assert_equal [ "GitHub CI is failed at aaaaaaa (a ci_local PASS does not count)" ], carve_out(commit_ci: "failed")
  end

  def test_a_merge_state_other_than_clean_is_unmet
    assert_equal [ "merge state is not CLEAN" ], carve_out(pr: { clean: false })
  end

  def test_unresolved_threads_are_unmet
    assert_equal [ "2 unresolved review thread(s)" ], carve_out(pr: { unresolved_threads: 2 })
  end

  def test_a_missing_cf_change_pass_is_unmet
    assert_equal [ "no cf:change pass recorded at aaaaaaa" ], carve_out(change_pass: false)
  end

  def test_unreadable_github_facts_are_one_unmet_item
    broken = ReadyBar::Sources.new(pr: ->(_url) { raise Triage::GhLive::Unavailable, "gh: timed out" })
    assert_equal [ "GitHub facts for the PR are unreadable (gh: timed out)" ], ReadyBar.check(@root, type: "carve-out", pr_url: PR, sha: HEAD, via: broken)
  end

  def test_a_release_at_the_bar_has_no_unmet_item
    write_policy("{ require_trunk_ancestor: main, profile: release }")
    seen = []
    assert_empty ReadyBar.check(@root, type: "release", tag: "skills/v1.0.0", sha: HEAD, via: via(seen: seen))
    assert_equal [ [ HEAD, "release", nil ] ], seen
  end

  def test_a_release_commit_off_the_trunk_is_unmet
    write_policy("{ require_trunk_ancestor: main }")
    assert_equal [ "commit aaaaaaa is not an ancestor of main" ], release(ancestor: false)
  end

  def test_a_release_trunk_that_cannot_be_resolved_is_unmet
    write_policy("{ require_trunk_ancestor: main }")
    assert_equal [ "trunk main cannot be resolved to check that aaaaaaa is on it" ], release(ancestor: nil)
  end

  def test_a_release_without_green_github_ci_is_unmet
    assert_equal [ "GitHub CI is pending at aaaaaaa (a ci_local PASS does not count)" ], release(commit_ci: "pending")
  end

  def test_a_release_without_a_cf_change_pass_is_unmet
    assert_equal [ "no cf:change pass recorded at aaaaaaa" ], release(change_pass: false)
  end

  def test_a_release_with_an_oversized_change_md_is_unmet_not_ungoverned
    File.write(File.join(@root, "CHANGE.md"), "x" * (ChangeFrontmatter::MAX_BYTES + 1))
    assert_match(/CHANGE.md is too large/, release.join)
  end

  def broken_pr(error) = ReadyBar.check(@root, type: "carve-out", pr_url: PR, sha: HEAD, via: ReadyBar::Sources.new(pr: ->(_url) { raise error }))

  def test_a_github_query_error_is_one_unmet_item
    assert_equal [ "GitHub facts for the PR are unreadable (graphql: bad)" ], broken_pr(Triage::GhLive::QueryError.new("graphql: bad"))
  end

  def test_an_unreadable_pr_head_is_one_unmet_item
    assert_equal [ "GitHub facts for the PR are unreadable (no head)" ], broken_pr(ChangePrFacts::Unreadable.new("no head"))
  end

  def test_an_unknown_thread_count_is_unmet
    assert_equal [ "unresolved review thread count is unknown" ], carve_out(pr: { unresolved_threads: nil })
  end

  def test_an_unknown_merge_state_is_unmet
    assert_equal [ "merge state is not CLEAN" ], carve_out(pr: { clean: nil })
  end

  # --- trunk_ancestor? against a real repository ---

  def git(*args) = system("git", "-C", @root, "-c", "user.email=t@t.test", "-c", "user.name=t", *args, exception: true, out: File::NULL, err: File::NULL)

  def commit(message)
    git("commit", "-q", "--allow-empty", "-m", message)
    `git -C #{@root} rev-parse HEAD`.strip
  end

  def init_repo
    git("init", "-q", "-b", "main")
    commit("root")
  end

  def test_an_ancestor_commit_is_on_the_trunk
    first = init_repo
    commit("next")
    assert_equal true, ReadyBar.trunk_ancestor?(@root, first, "main")
  end

  def test_a_divergent_commit_is_not_on_the_trunk
    init_repo
    git("checkout", "-q", "-b", "side")
    side = commit("side")
    git("checkout", "-q", "main")
    commit("main only")
    assert_equal false, ReadyBar.trunk_ancestor?(@root, side, "main")
  end

  def test_a_missing_trunk_ref_is_unresolvable
    first = init_repo
    assert_nil ReadyBar.trunk_ancestor?(@root, first, "trunk")
  end

  def test_origin_trunk_is_preferred_over_the_local_branch
    init_repo
    pushed = commit("on origin")
    git("update-ref", "refs/remotes/origin/main", pushed)
    git("reset", "-q", "--hard", "HEAD~1")
    local_only = commit("local only")
    assert_equal false, ReadyBar.trunk_ancestor?(@root, local_only, "main")
    assert_equal true, ReadyBar.trunk_ancestor?(@root, pushed, "main")
  end

  # --- live_commit_ci over a stub gh ---

  # --- the governing policy is the base branch's ---

  def policy_text(profile) = "---\nchange_policy:\n  promotion:\n    main: { profile: #{profile} }\n---\n\nbody\n"

  def test_a_carve_out_is_judged_under_the_base_branch_profile_not_its_own
    File.write(File.join(@root, "CHANGE.md"), policy_text("loose"))
    asked = []
    base = lambda do |url, branch, head|
      asked << [ url, branch, head ]
      ChangePolicy.parse_ref_policy(policy_text("strict"), "main:CHANGE.md")
    end
    seen = []
    assert_empty ReadyBar.check(@root, type: "carve-out", pr_url: PR, sha: HEAD, via: via(seen: seen, base_policy: base))
    assert_equal [ [ PR, "main", HEAD ] ], asked
    assert_equal [ [ HEAD, "strict", nil ] ], seen
  end

  def test_an_unreadable_base_policy_is_one_unmet_item
    broken = ->(_url, _base, _head) { raise ChangePolicy::Unreadable, "no such ref" }
    assert_equal [ "the governing CHANGE.md on main is unreadable (no such ref)" ],
                 ReadyBar.check(@root, type: "carve-out", pr_url: PR, sha: HEAD, via: via(base_policy: broken))
  end

  # --- live_commit_ci over a stub gh: every check-run page plus commit statuses ---

  Status = Struct.new(:success?)
  RUNS_ARGV = [ "gh", "api", "--hostname", "github.com", "--paginate", "--slurp", "repos/acme/widgets/commits/#{HEAD}/check-runs?per_page=100" ].freeze
  STATUS_ARGV = [ "gh", "api", "--hostname", "github.com", "repos/acme/widgets/commits/#{HEAD}/status" ].freeze

  # `pages` is a list of check-run lists, one per page; `status` the combined
  # status body (`combined`). A nil makes that gh call fail.
  def commit_ci(pages: [ [] ], status: combined("pending", 0), seen: [])
    runner = lambda do |argv, dir|
      seen << [ argv, dir ]
      body = argv == RUNS_ARGV ? pages&.map { |runs| { "check_runs" => runs } } : status
      [ JSON.generate(body), Status.new(!body.nil?) ]
    end
    ReadyBar.live_commit_ci(@root, HEAD, nil, nil, "acme/widgets", runner: runner)
  end

  # GitHub's combined status: the top-level state over every context, the
  # context count, and only the first page (30) of the contexts themselves.
  def combined(state, total, first_page = Array.new([ total, 30 ].min) { "success" })
    { "state" => state, "total_count" => total, "statuses" => first_page.map { |context| { "state" => context } } }
  end

  def run_of(status, conclusion = nil) = { "status" => status, "conclusion" => conclusion }

  PASSED = { "status" => "completed", "conclusion" => "success" }.freeze

  def test_commit_ci_passes_when_every_run_passed
    seen = []
    assert_equal "passed", commit_ci(pages: [ [ PASSED, PASSED ] ], seen: seen)
    assert_equal [ [ RUNS_ARGV, @root ], [ STATUS_ARGV, @root ] ], seen
  end

  def test_commit_ci_fails_when_one_run_failed
    assert_equal "failed", commit_ci(pages: [ [ PASSED, run_of("completed", "failure") ] ])
  end

  def test_commit_ci_is_pending_when_one_run_is_in_progress
    assert_equal "pending", commit_ci(pages: [ [ PASSED, run_of("in_progress") ] ])
  end

  def test_commit_ci_is_unknown_when_the_check_runs_cannot_be_read
    assert_equal "unknown", commit_ci(pages: nil)
  end

  def test_commit_ci_is_unknown_when_the_statuses_cannot_be_read
    assert_equal "unknown", commit_ci(pages: [ [ PASSED ] ], status: nil)
  end

  def test_a_failed_run_on_a_later_page_fails_the_commit
    assert_equal "failed", commit_ci(pages: [ Array.new(100) { PASSED }, [ run_of("completed", "failure") ] ])
  end

  def test_a_failed_status_beside_green_runs_fails_the_commit
    assert_equal "failed", commit_ci(pages: [ [ PASSED ] ], status: combined("failure", 2, %w[success failure]))
  end

  def test_a_pending_status_beside_green_runs_is_pending
    assert_equal "pending", commit_ci(pages: [ [ PASSED ] ], status: combined("pending", 1, %w[pending]))
  end

  def test_a_repo_with_only_passing_statuses_passes
    assert_equal "passed", commit_ci(pages: [ [] ], status: combined("success", 1))
  end

  def test_a_commit_with_no_runs_and_no_statuses_is_not_passed
    assert_equal "none", commit_ci
  end

  def test_a_failed_status_past_the_first_page_of_contexts_fails_the_commit
    assert_equal "failed", commit_ci(pages: [ [ PASSED ] ], status: combined("failure", 31))
  end

  def test_a_pending_status_past_the_first_page_of_contexts_is_pending
    assert_equal "pending", commit_ci(pages: [ [ PASSED ] ], status: combined("pending", 31))
  end

  def test_an_errored_combined_status_fails_the_commit
    assert_equal "failed", commit_ci(pages: [ [ PASSED ] ], status: combined("error", 1, %w[error]))
  end

  def test_a_combined_status_without_a_context_count_is_unknown
    assert_equal "unknown", commit_ci(pages: [ [ PASSED ] ], status: { "state" => "success" })
  end
end

# The live cf:change check of the ready bar verifies proofs against the repo's
# approval_pins, as the merge guard does, never the machine's default console.
class ReadyBarRepoPinTest < Minitest::Test
  include PhoneConsole

  OTHER = "other999.lambda-url.us-west-2.on.aws"
  SHA = "d" * 40
  REASON = "a reason of twenty-plus characters"

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    @root = Dir.mktmpdir
    start_phone_console
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
    FileUtils.remove_entry(@root)
  end

  def test_a_repo_console_override_passes_while_the_machine_default_is_another_console
    proof = phone_proof({ "type" => "override", "repo" => CfProjectIdentity.for(@root).id, "sha" => SHA, "profile" => nil, "reason" => REASON })
    ChangeOverrideStore.new(SHA).record(reason: REASON, recorded_by: "t", proof: proof)
    @store.pin!(base_url: "https://#{OTHER}/", rp_id: OTHER, credentials: { "c1" => "cose" },
                receipt_public_key: OpenSSL::PKey::EC.generate("prime256v1").public_to_pem, receipt_key_id: "arn:aws:kms:test:key/other")
    assert_equal OTHER, @store.default_console
    unpinned = ChangeGateCheck.new(sha: SHA, profile: nil, root: @root)
    assert_equal false, unpinned.satisfied?
    assert_match(/override proof is refused/, unpinned.override_problem)
    policy = ChangePolicy.new({ "approval_pins" => authoritative_pins }, nil)
    assert_equal true, ReadyBar.sources.change_pass.call(@root, SHA, nil, nil, policy)
  end

  # 0.41.0: the ready bar follows the listed approvers.
  def test_an_approvers_policy_is_ready_only_for_a_listed_console
    proof = phone_proof({ "type" => "override", "repo" => CfProjectIdentity.for(@root).id, "sha" => SHA, "profile" => nil, "reason" => REASON })
    ChangeOverrideStore.new(SHA).record(reason: REASON, recorded_by: "t", proof: proof)
    assert_equal true, ReadyBar.sources.change_pass.call(@root, SHA, nil, nil, approvers_policy)
    refute_equal true, ReadyBar.sources.change_pass.call(@root, SHA, nil, nil, unlisted_authority.policy)
  end
end
