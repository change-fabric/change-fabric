# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"
require "yaml"
require_relative "../scripts/change_merge_guard"
require_relative "../scripts/change_gate_store"
require_relative "../scripts/change_override_store"
require_relative "support/autopilot_stub"
require_relative "support/unprotected_ci_api"

# A guard with the two shell-backed lookups stubbed, so the decision logic can be
# exercised without a real repo or gh. The CHANGE.md policy read and the gate
# store read stay real (they read files under the stubbed root and HOME).
class StubMergeGuard < ChangeMergeGuard
  include UnprotectedCiApi

  # base_policy: :same_as_root (default) makes the base read behave as if
  # the base branch's CHANGE.md were identical to the working tree's, so the
  # large existing suite below keeps exercising the policy-interpretation
  # logic unchanged. Pass an explicit ChangePolicy, nil, or :unreadable to
  # exercise the #553 base-vs-working-tree read itself.
  def initialize(event, root:, pr:, base_policy: :same_as_root)
    super(event)
    @root = root
    @pr = pr
    @stub_base_policy = base_policy
  end

  private

  def repo_root = @root
  def pr_facts = @pr
  # The PR touches no policy file unless a test says otherwise.
  def changed_files(_url, _base = nil, _head = nil) = []
  # The policy tests below are not about the exact-head flag; the carve-out and
  # head-bound classes test it with the real check.
  def match_head_violation(_sha) = nil

  def base_policy(root, _base, _repo = nil, _sha = nil)
    @stub_base_policy == :same_as_root ? ChangePolicy.for_repo(root) : @stub_base_policy
  end
end

class ChangeMergeGuardTest < Minitest::Test
  SHA = "deadbeefcafe0000"

  # Unscoped, a pass for one app would satisfy a rule that needs them all.
  def test_an_oversized_checkout_change_md_denies_even_with_a_recorded_pass
    write_change_md(admin_allowed: true)
    base = ChangePolicy.for_repo(@root)
    ChangeGateStore.new(SHA).record(scope: "all", status: "pass", project: "x", lanes: {}, report: "r")
    File.write(File.join(@root, "CHANGE.md"), "x" * (ChangeFrontmatter::MAX_BYTES + 1))
    event = { "tool_name" => "Bash", "tool_input" => { "command" => "gh pr merge 5 --squash" } }
    io = StringIO.new
    StubMergeGuard.new(event, root: @root, pr: [ "staging", SHA, "https://github.com/acme/widgets/pull/5" ], base_policy: base).emit(io)
    assert_match(/ChangeFrontmatter::TooLarge.*fails closed/, io.string)
  end

  def setup
    @home = Dir.mktmpdir
    @prev = Dir.home
    ENV["HOME"] = @home
    ENV.delete("CF_ALLOW_UNGATED_MERGE")
    @root = Dir.mktmpdir
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
    FileUtils.remove_entry(@root)
  end

  def write_change_md(admin_allowed:, staging_profile: nil)
    profile_line = staging_profile ? ", profile: #{staging_profile}" : ""
    front = <<~YAML
      change_policy:
        promotion:
          staging: { require_change_pass: true#{profile_line} }
          production: { require_change_pass: true }
        admin_bypass:
          allowed: #{admin_allowed}
          require_change_pass: true
    YAML
    File.write(File.join(@root, "CHANGE.md"), "---\n#{front}---\n\nbody\n")
  end

  def record_pass(profile: nil)
    ChangeGateStore.new(SHA, profile: profile).record(
      scope: "all", status: "pass", project: "app", lanes: {}, report: "r.md"
    )
  end

  def decision(command, base:, admin_allowed: false, staging_profile: nil)
    write_change_md(admin_allowed: admin_allowed, staging_profile: staging_profile)
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    io = StringIO.new
    StubMergeGuard.new(event, root: @root, pr: [ base, SHA ]).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecision")
  end

  def test_escape_hatch_suppresses_the_guard
    ENV["CF_ALLOW_UNGATED_MERGE"] = "1"
    assert_nil decision("gh pr merge 12 --squash", base: "production")
  end

  def test_non_merge_command_ignored
    assert_nil decision("gh pr view 12", base: "production")
  end

  def test_ignores_merge_phrase_inside_quoted_pr_body
    command = 'gh pr edit 5 --body "mentions gh pr merge in prose"'
    assert_nil decision(command, base: "production")
  end

  def test_unprotected_base_merges_freely
    assert_nil decision("gh pr merge 12 --squash", base: "development")
  end

  def test_protected_merge_without_gate_is_denied
    assert_equal "deny", decision("gh pr merge 12 --squash", base: "staging")
  end

  def test_protected_merge_with_comprehensive_pass_allowed
    record_pass
    assert_nil decision("gh pr merge 12 --squash", base: "staging")
  end

  def test_admin_bypass_denied_when_repo_forbids_it
    record_pass
    assert_equal "deny", decision("gh pr merge 12 --squash --admin", base: "production", admin_allowed: false)
  end

  def test_admin_bypass_allowed_still_needs_the_gate
    assert_equal "deny", decision("gh pr merge 12 --admin", base: "production", admin_allowed: true)
  end

  def test_admin_bypass_allowed_with_gate_passes
    record_pass
    assert_nil decision("gh pr merge 12 --admin", base: "production", admin_allowed: true)
  end

  def test_profile_scoped_promotion_checks_that_profiles_gate_not_the_default
    record_pass
    assert_equal "deny", decision("gh pr merge 12 --squash", base: "staging", staging_profile: "staging")
  end

  def test_profile_scoped_promotion_passes_once_that_profile_recorded
    record_pass(profile: "staging")
    assert_nil decision("gh pr merge 12 --squash", base: "staging", staging_profile: "staging")
  end

  # --- base-branch policy read (#553) --------------------------------------

  def base_decision(command, base_policy:)
    write_change_md(admin_allowed: false)
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    io = StringIO.new
    StubMergeGuard.new(event, root: @root, pr: [ "staging", SHA ], base_policy: base_policy).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecision")
  end

  def test_pr_weakening_its_own_change_md_is_still_gated_by_the_base_policy
    # Working tree declares no promotion rules at all (a PR that removed its
    # own gate). Base still requires the gate for staging, and no pass is
    # recorded, so this must deny: the base, not the PR's own copy, decides.
    base = ChangePolicy.new({ "promotion" => { "staging" => { "require_change_pass" => true } } }, "base")
    assert_equal "deny", base_decision("gh pr merge 12 --squash", base_policy: base)
  end

  def test_pr_weakening_its_own_change_md_still_allows_once_the_base_gate_is_satisfied
    base = ChangePolicy.new({ "promotion" => { "staging" => { "require_change_pass" => true } } }, "base")
    record_pass
    assert_nil base_decision("gh pr merge 12 --squash", base_policy: base)
  end

  def test_unreadable_base_denies_when_a_working_tree_change_md_exists
    assert_equal "deny", base_decision("gh pr merge 12 --squash", base_policy: :unreadable)
  end

  def test_unreadable_base_denies_even_when_no_change_md_exists_in_the_checkout
    FileUtils.rm_f(File.join(@root, "CHANGE.md"))
    event = { "tool_name" => "Bash", "tool_input" => { "command" => "gh pr merge 12 --squash" } }
    io = StringIO.new
    StubMergeGuard.new(event, root: @root, pr: [ "staging", SHA ], base_policy: :unreadable).emit(io)
    assert_match(/base branch's CHANGE.md could not be read/, io.string)
  end

  def test_base_without_a_change_md_at_all_merges_freely
    write_change_md(admin_allowed: false)
    assert_nil base_decision("gh pr merge 12 --squash", base_policy: nil)
  end

  # The reachable substitute for CF_ALLOW_UNGATED_MERGE=1 (unreachable from
  # inside an agent session, since the guard reads that var from its own
  # process, fixed at harness launch): a human-recorded file the guard checks
  # instead, scoped to this exact (sha, profile).
  def test_recorded_override_suppresses_a_normal_gate_denial
    ChangeOverrideStore.new(SHA).record(reason: "urgent", recorded_by: "cf")
    assert_nil decision("gh pr merge 12 --squash", base: "staging")
  end

  def test_recorded_override_suppresses_an_admin_bypass_denial
    ChangeOverrideStore.new(SHA).record(reason: "urgent", recorded_by: "cf")
    assert_nil decision("gh pr merge 12 --squash --admin", base: "production", admin_allowed: false)
  end

  def test_override_scoped_to_a_different_profile_does_not_suppress
    ChangeOverrideStore.new(SHA, profile: "production").record(reason: "urgent", recorded_by: "cf")
    assert_equal "deny", decision("gh pr merge 12 --squash", base: "staging", staging_profile: "staging")
  end

  def test_override_scoped_to_the_right_profile_suppresses
    ChangeOverrideStore.new(SHA, profile: "staging").record(reason: "urgent", recorded_by: "cf")
    assert_nil decision("gh pr merge 12 --squash", base: "staging", staging_profile: "staging")
  end

  def write_multi_app_change_md(promotion_apps: nil)
    FileUtils.mkdir_p(File.join(@root, "apps/portal"))
    FileUtils.mkdir_p(File.join(@root, "apps/scattergram"))
    File.write(File.join(@root, "apps/portal/CHANGE.app.yml"),
               YAML.dump("change_config" => { "project" => "portal", "lanes" => { "k6" => { "enabled" => true } } }))
    File.write(File.join(@root, "apps/scattergram/CHANGE.app.yml"),
               YAML.dump("change_config" => { "project" => "scattergram", "lanes" => { "k6" => { "enabled" => true } } }))

    apps_clause = promotion_apps ? ", apps: [#{promotion_apps.join(', ')}]" : ""
    front = <<~YAML
      change_config:
        project: my-repo
        apps:
          portal: { config: apps/portal/CHANGE.app.yml }
          scattergram: { config: apps/scattergram/CHANGE.app.yml }
      change_policy:
        promotion:
          production: { require_change_pass: true#{apps_clause} }
    YAML
    File.write(File.join(@root, "CHANGE.md"), "---\n#{front}---\n\nbody\n")
  end

  def multi_app_decision(command, base: "production")
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    io = StringIO.new
    StubMergeGuard.new(event, root: @root, pr: [ base, SHA ]).emit(io)
    return nil if io.string.empty?

    parsed = JSON.parse(io.string).dig("hookSpecificOutput")
    [ parsed["permissionDecision"], parsed["permissionDecisionReason"] ]
  end

  def record_app_pass(app)
    ChangeGateStore.new(SHA).record(scope: "all", status: "pass", project: "my-repo", lanes: {}, report: "r.md", app: app)
  end

  def test_denies_when_one_of_two_required_apps_has_no_pass
    write_multi_app_change_md
    record_app_pass("portal")
    decision, = multi_app_decision("gh pr merge 12 --squash")
    assert_equal "deny", decision
  end

  def test_allows_when_every_required_app_passed
    write_multi_app_change_md
    record_app_pass("portal")
    record_app_pass("scattergram")
    assert_nil multi_app_decision("gh pr merge 12 --squash")
  end

  def test_allows_when_the_policy_apps_list_excludes_the_unpassed_app
    write_multi_app_change_md(promotion_apps: [ "portal" ])
    record_app_pass("portal")
    assert_nil multi_app_decision("gh pr merge 12 --squash")
  end

  def test_deny_reason_names_the_missing_app_and_the_rerun_command
    write_multi_app_change_md
    record_app_pass("portal")
    _decision, reason = multi_app_decision("gh pr merge 12 --squash")
    assert_match(/app\(s\): scattergram/, reason)
    assert_match(/--app scattergram/, reason)
  end

  def test_fails_open_when_the_registry_cannot_be_read
    front = <<~YAML
      change_config:
        project: my-repo
        apps:
          portal: { config: apps/portal/CHANGE.app.yml }
      change_policy:
        promotion:
          production: { require_change_pass: true }
    YAML
    File.write(File.join(@root, "CHANGE.md"), "---\n#{front}---\n\nbody\n")

    record_pass
    assert_nil multi_app_decision("gh pr merge 12 --squash")
  end

  # --- trunk + tag releases (0.9.0) regression -----------------

  def test_a_change_md_carrying_only_tag_rules_does_not_change_any_merge_decision
    # "main" is deliberately not in DEFAULT_PROTECTED, so this exercises the
    # tag-only-rules path without also exercising the (correct, separately
    # tested) DEFAULT_PROTECTED fallback for staging/production.
    front = <<~YAML
      change_policy:
        promotion:
          tag:staging/v*: { require_change_pass: true, profile: staging }
          tag:production/v*: { require_change_pass: true }
        admin_bypass:
          allowed: false
          require_change_pass: true
    YAML
    File.write(File.join(@root, "CHANGE.md"), "---\n#{front}---\n\nbody\n")

    event = { "tool_name" => "Bash", "tool_input" => { "command" => "gh pr merge 12 --squash" } }
    io = StringIO.new
    StubMergeGuard.new(event, root: @root, pr: [ "main", SHA ]).emit(io)
    assert_empty io.string
  end

  def scoped_decision(command, base:, require_on: nil)
    gate = require_on ? "  gate: { require_on: #{require_on} }\n" : ""
    front = "change_policy:\n#{gate}  protected_branches: [main, staging, production]\n" \
            "  admin_bypass: { allowed: true, require_change_pass: true }\n"
    File.write(File.join(@root, "CHANGE.md"), "---\n#{front}---\n\nbody\n")
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    io = StringIO.new
    StubMergeGuard.new(event, root: @root, pr: [ base, SHA ]).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput")
  end

  def test_absent_gate_scope_gates_a_trunk_merge_as_before
    assert_equal "deny", scoped_decision("gh pr merge 12 --admin", base: "main")&.dig("permissionDecision")
  end

  def test_promotion_scope_lets_an_admin_bypass_into_trunk_through
    assert_nil scoped_decision("gh pr merge 12 --admin", base: "main", require_on: "promotion")
    assert_nil scoped_decision("gh pr merge 12 --squash", base: "main", require_on: "promotion")
  end

  def test_promotion_scope_still_gates_a_branch_promotion
    out = scoped_decision("gh pr merge 12 --squash", base: "production", require_on: "promotion")
    assert_equal "deny", out["permissionDecision"]
    assert_match(/gate\.require_on: promotion/, out["permissionDecisionReason"])
  end
  # --- owning repo of the PR, not origin (fork checkouts) ---------------------

  # The base policy is fetched from the PR's canonical repository into a
  # scratch repository (never through the checkout or its git configuration).
  class PolicyGuard < ChangeMergeGuard
    include UnprotectedCiApi

    def initialize(event, tip:, **opts)
      super(event, **opts)
      @tip = tip
    end

    private

    def api_runner = ->(*) { "#{@tip}\n" }
  end

  def test_base_policy_is_the_fetched_base_not_the_checkout_or_its_config
    Dir.mktmpdir do |dir|
      upstream = make_policy_repo(File.join(dir, "up", "proj"), "staging: { require_change_pass: true }")
      fork = make_policy_repo(File.join(dir, "fork", "proj"), "staging: { require_change_pass: false }")
      clone = File.join(dir, "clone")
      git_ok(dir, "clone", "-q", fork, clone)
      # a hostile rewrite and a hook in the checkout and in the global config
      git_ok(clone, "config", "url.#{fork}.insteadOf", upstream)
      File.write(File.join(@home, ".gitconfig"), "[url \"#{fork}\"]\n\tinsteadOf = #{upstream}\n")
      marker = File.join(dir, "hook-ran")
      hook = File.join(clone, ".git", "hooks", "reference-transaction")
      File.write(hook, "#!/bin/sh\ntouch #{marker}\n")
      File.chmod(0o755, hook)
      tip = Open3.capture2e("git", "-C", upstream, "rev-parse", "staging").first.strip

      guard = PolicyGuard.new({}, tip: tip, fetch_url: upstream)
      policy = guard.send(:base_policy, clone, "staging", "https://github.com/up/proj/pull/1")
      assert policy.require_change_pass?("staging")
      refute File.exist?(marker), "no hook of the checkout runs"
      assert_equal :unreadable, PolicyGuard.new({}, tip: "9" * 40, fetch_url: upstream).send(:base_policy, clone, "staging", "https://github.com/up/proj/pull/1"),
                   "a base tip the API does not confirm is unreadable"
      assert_equal :unreadable, PolicyGuard.new({}, tip: tip, fetch_url: upstream).send(:base_policy, clone, "staging", nil)
    end
  end

  def git_ok(repo, *args)
    out, status = Open3.capture2e("git", "-C", repo, *args)
    raise out unless status.success?
  end

  def make_policy_repo(path, rule)
    FileUtils.mkdir_p(path)
    git_ok(path, "init", "-q", "-b", "staging")
    File.write(File.join(path, "CHANGE.md"), "---\nchange_policy:\n  promotion:\n    #{rule}\n---\n")
    git_ok(path, "add", "CHANGE.md")
    git_ok(path, "-c", "user.email=t@t.test", "-c", "user.name=t", "commit", "-q", "-m", "p")
    path
  end
end

require_relative "support/phone_console"

# Carve-out classification and the exact-head merge (P4): the real console in
# process mints the passkey receipts; gh is a fake runner.
class ChangeMergeGuardCarveOutTest < Minitest::Test
  include PhoneConsole
  include AutopilotStub

  PR_URL = "https://github.com/acme/widgets/pull/612"
  REPO = "repo:github.com/acme/widgets"
  HEAD = "b" * 40
  CARVE = [ "scripts/x_guard.rb" ].freeze

  # The guard with gh's file list and the proof store supplied.
  class Guard < StubMergeGuard
    # `ci_entries` is the [base, head] tree entries of ci.yml, or an error to raise.
    def initialize(event, files:, proof_store:, ci_entries: %w[same same], **opts)
      super(event, **opts)
      @files = files
      @proof_store = proof_store
      @ci_entries = ci_entries
    end

    private

    # The scratch fetch, reduced to the ci.yml tree read the guard makes.
    def facts(*)
      entries = @ci_entries
      Object.new.tap do |fake|
        fake.define_singleton_method(:tree_entries) { |_path| entries.is_a?(Exception) ? raise(entries) : entries }
        fake.define_singleton_method(:head_change_md) { nil }
        fake.define_singleton_method(:base_moved?) { |_path| false }
      end
    end

    def changed_files(url, _base = nil, _head = nil) = @files.respond_to?(:call) ? @files.call(url) : @files
    # The fingerprint path asks for the whole change; these stubs have no fingerprint.
    def checked_change(url, base = nil, head = nil, patch: false) = ChangePrFacts::Change.new(changed_files(url, base, head), 0, nil)
    def match_head_violation(sha) = ChangeMergeGuard.instance_method(:match_head_violation).bind_call(self, sha)
    def proof_store = @proof_store
  end

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    ENV.delete("CF_ALLOW_UNGATED_MERGE")
    @root = Dir.mktmpdir
    start_phone_console
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
    FileUtils.remove_entry(@root)
  end

  def policy(paths: [ "scripts/*guard*.rb", "CHANGE.md" ])
    ChangePolicy.new({ "approval_pins" => authoritative_pins, "admin_bypass" => { "carve_out_paths" => paths },
                       "promotion" => { "main" => { "require_change_pass" => false } } }, nil)
  end

  def attrs(files: CARVE, base: "main", sha: HEAD)
    { "type" => "carve-out", "repo" => REPO, "sha" => sha, "profile" => nil, "summary" => "merge #612", "pr_url" => PR_URL,
      "pr_title" => "Guard change", "base" => base, "files" => files }
  end

  def approve(files: CARVE, base: "main", sha: HEAD)
    proof = phone_proof(attrs(files: files, base: base, sha: sha))
    ChangeCarveOutStore.new.record(repo: REPO, pr: "612", sha: sha, proof: proof, policy_sha: POLICY_SHA, recorded_by: "t")
  end

  def verdict(command = "gh pr merge 612 --squash --match-head-commit #{HEAD}", files: CARVE, head: HEAD, base: "main")
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    io = StringIO.new
    Guard.new(event, root: @root, pr: [ base, head, PR_URL ], base_policy: policy, files: files, proof_store: @store).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  # A fail-closed denial leads with the phone override an agent can start, and
  # keeps the terminal and session-variable paths as fallbacks after it.
  def test_a_fail_closed_denial_leads_with_the_phone_override
    timed_out = ->(_url) { raise ChangePrFacts::TimedOut, "git did not finish within the merge check's time budget" }
    message = verdict(files: timed_out)
    phone = message.index("change_override.rb <sha> --remote --reason")
    assert phone, message
    assert_match(/run_in_background/, message)
    assert_match(/post the console link/, message)
    terminal = message.index("from their own terminal")
    ungated = message.index("CF_ALLOW_UNGATED_MERGE=1")
    assert terminal && ungated && phone < terminal && phone < ungated, message
  end

  def test_a_carve_out_without_a_record_is_denied
    assert_match(/no phone-approved carve-out is recorded for head #{HEAD[0, 12]}/, verdict)
  end

  def test_a_carve_out_at_the_approved_head_with_match_head_commit_is_allowed
    approve
    assert_nil verdict
    assert_nil verdict("gh pr merge 612 --squash --match-head-commit=#{HEAD}")
  end

  def test_a_new_head_needs_a_new_approval
    approve
    new_head = "d" * 40
    assert_match(/no phone-approved carve-out is recorded for head #{new_head[0, 12]}/,
                 verdict("gh pr merge 612 --squash --match-head-commit #{new_head}", head: new_head))
  end

  def test_a_stale_receipt_is_denied_at_use
    @now -= 90_000
    approve
    assert_match(/24h old or older/, verdict)
  end

  def test_signed_files_must_equal_the_recomputed_list
    approve
    assert_match(/files does not match/, verdict(files: CARVE + [ "README.md" ]))
  end

  def test_signed_base_must_equal_the_prs_base
    approve(base: "release")
    assert_match(/base does not match/, verdict)
  end

  def test_a_merge_without_match_head_commit_is_denied_even_with_a_record
    approve
    assert_match(/must carry --match-head-commit #{HEAD}/, verdict("gh pr merge 612 --squash"))
    assert_match(/must carry --match-head-commit/, verdict("gh pr merge 612 --squash --match-head-commit #{'d' * 40}"))
  end

  def test_a_match_head_commit_inside_a_body_value_does_not_bind_the_merge
    approve
    assert_match(/must carry --match-head-commit #{HEAD}/, verdict("gh pr merge 612 --squash --body '--match-head-commit=#{HEAD}'"))
  end

  def test_a_match_head_commit_after_a_bundled_body_flag_does_not_bind_the_merge
    approve
    assert_match(/must carry --match-head-commit #{HEAD}/, verdict("gh pr merge 612 -sb '--match-head-commit=#{HEAD}'"))
  end

  def test_a_deferred_auto_merge_is_denied_even_with_a_record
    approve
    assert_match(/not with --auto/, verdict("gh pr merge 612 --squash --auto --match-head-commit #{HEAD}"))
  end

  def test_a_gh_failure_while_classifying_is_denied
    failing = ->(_url) { raise ChangePrFacts::Unreadable, "gh api failed" }
    assert_match(/could not be classified \(gh api failed\)/, verdict(files: failing))
  end

  def test_a_pr_outside_the_carve_out_paths_is_unchanged
    assert_nil verdict("gh pr merge 612 --squash --match-head-commit #{HEAD}", files: [ "docs/a.md" ])
  end

  # Plan acceptance: under this repo's own CHANGE.md carve_out_paths, a PR
  # touching only the Rakefile is a carve-out.
  def test_a_rakefile_only_pr_is_a_carve_out_under_this_repos_change_md
    front = File.read(File.expand_path("../CHANGE.md", __dir__)).split(/^---\s*$/)[1]
    paths = YAML.safe_load(front).dig("change_policy", "admin_bypass", "carve_out_paths")
    event = { "tool_name" => "Bash", "tool_input" => { "command" => "gh pr merge 612 --squash --match-head-commit #{HEAD}" } }
    io = StringIO.new
    Guard.new(event, root: @root, pr: [ "main", HEAD, PR_URL ], base_policy: policy(paths: paths), files: [ "Rakefile" ],
                     proof_store: @store).emit(io)
    refute_empty io.string
    assert_match(/carve-out \(Rakefile\): .*no phone-approved carve-out is recorded/,
                 JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason"))
  end

  # 0.41.0: a base policy with both keys denies even an ordinary merge; an
  # approvers-only one leaves it alone.
  def test_a_conflicting_base_policy_denies_and_an_approvers_only_one_reads
    entry = authoritative_pins.merge("id" => "a")
    only = ChangePolicy.new({ "approvers" => [ entry ], "promotion" => { "main" => { "require_change_pass" => false } } }, nil)
    both = ChangePolicy.new({ "approvers" => [ entry ], "approval_pins" => authoritative_pins,
                              "promotion" => { "main" => { "require_change_pass" => false } } }, nil)
    assert_nil unlisted_verdict([ "README.md" ], base_policy: only)
    refute_nil unlisted_verdict([ "README.md" ], base_policy: both)
    refute_nil unlisted_verdict([ "CHANGE.md" ], base_policy: both)
  end

  def test_a_carve_out_receipt_from_an_unlisted_console_is_denied
    approve
    { "evil.example.com" => false, HOST => true }.each do |rp, allowed|
      entry = authoritative_pins.merge("id" => "a", "rp_id" => rp)
      listed = ChangePolicy.new({ "approvers" => [ entry ], "admin_bypass" => { "carve_out_paths" => [ "scripts/*guard*.rb", "CHANGE.md" ] },
                                  "promotion" => { "main" => { "require_change_pass" => false } } }, nil)
      reason = unlisted_verdict(CARVE, base_policy: listed)
      assert_equal allowed, reason.nil?, rp
      assert_match(/not a listed approver/, reason) unless allowed
    end
  end

  # An empty carve-out list still leaves an ordinary file alone; only a pinned
  # never-waived file is a carve-out there (see the pinned tests below).
  def test_a_repo_without_a_carve_out_list_is_unaffected
    event = { "tool_name" => "Bash", "tool_input" => { "command" => "gh pr merge 612 --squash --match-head-commit #{HEAD}" } }
    io = StringIO.new
    Guard.new(event, root: @root, pr: [ "main", HEAD, PR_URL ], base_policy: policy(paths: []), files: CARVE, proof_store: @store).emit(io)
    assert_empty io.string
  end

  # A repo with no admin_bypass block pins nothing, so a Rakefile PR merges.
  def test_a_repo_without_an_admin_bypass_block_pins_nothing
    bare = ChangePolicy.new({ "approval_pins" => authoritative_pins, "promotion" => { "main" => { "require_change_pass" => false } } }, nil)
    assert_nil unlisted_verdict([ "Rakefile", "Gemfile" ], base_policy: bare)
  end

  # 0.36.0: the policy files are carve-outs in every gated repo, listed or not.
  def unlisted_verdict(files, base_policy: policy(paths: []), command: "gh pr merge 612 --squash --match-head-commit #{HEAD}")
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    io = StringIO.new
    Guard.new(event, root: @root, pr: [ "main", HEAD, PR_URL ], base_policy: base_policy, files: files, proof_store: @store).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  def app_policy(paths: [])
    ChangePolicy.new({ "approval_pins" => authoritative_pins, "admin_bypass" => { "carve_out_paths" => paths },
                       "promotion" => { "main" => { "require_change_pass" => false } } }, nil,
                     app_configs: [ "apps/web/CHANGE.app.yml" ])
  end

  def test_an_unlisted_change_md_edit_needs_a_receipt
    assert_match(/carve-out \(CHANGE.md\): .*no phone-approved carve-out is recorded/, unlisted_verdict([ "CHANGE.md" ]))
    approve(files: [ "CHANGE.md" ])
    assert_nil unlisted_verdict([ "CHANGE.md" ])
  end

  def test_an_unlisted_repo_still_merges_other_files_freely
    assert_nil unlisted_verdict([ "README.md", "scripts/x.rb" ], command: "gh pr merge 612 --squash --match-head-commit #{HEAD}")
  end

  def test_a_registered_app_config_edit_is_denied
    assert_match(%r{carve-out \(apps/web/CHANGE.app.yml\)}, unlisted_verdict([ "apps/web/CHANGE.app.yml" ], base_policy: app_policy))
    assert_nil unlisted_verdict([ "apps/other/CHANGE.app.yml" ], base_policy: app_policy, command: "gh pr merge 612 --squash --match-head-commit #{HEAD}")
  end

  def test_an_explicit_list_adds_to_the_policy_files
    both = app_policy(paths: [ "hooks/**" ])
    assert_match(/carve-out \(hooks\/a.rb\)/, unlisted_verdict([ "hooks/a.rb" ], base_policy: both))
    assert_match(/carve-out \(CHANGE.md\)/, unlisted_verdict([ "CHANGE.md" ], base_policy: both))
    assert_match(%r{carve-out \(apps/web/CHANGE.app.yml\)}, unlisted_verdict([ "apps/web/CHANGE.app.yml" ], base_policy: both))
    assert_nil unlisted_verdict([ "docs/a.md" ], base_policy: both, command: "gh pr merge 612 --squash --match-head-commit #{HEAD}")
  end

  def test_an_unlisted_repo_fails_closed_when_files_cannot_be_classified
    failing = ->(_url) { raise ChangePrFacts::Unreadable, "gh api failed" }
    assert_match(/could not be classified \(gh api failed\)/, unlisted_verdict(failing))
  end

  def test_the_policy_reads_registered_app_configs_from_change_config
    assert_equal [ "apps/web/CHANGE.app.yml" ],
                 ChangePolicy.registered_app_configs({ "apps" => { "web" => { "config" => "./apps/web/CHANGE.app.yml" } } })
    assert_empty ChangePolicy.registered_app_configs({ "project" => "x" })
    assert_raises(ArgumentError) { ChangePolicy.registered_app_configs({ "apps" => [ "web" ] }) }
  end

  def test_the_escape_hatch_still_suppresses_the_guard
    ENV["CF_ALLOW_UNGATED_MERGE"] = "1"
    assert_nil verdict("gh pr merge 612 --squash")
  end

  def test_a_bare_merge_with_match_head_commit_resolves_the_current_branch_pr
    event = { "tool_name" => "Bash", "tool_input" => { "command" => "gh pr merge --squash --match-head-commit #{HEAD}" } }
    guard = ChangeMergeGuard.new(event)
    seen = []
    original = ChangePrFacts.method(:capture)
    ChangePrFacts.define_singleton_method(:capture) do |_env, argv, _timeout, **_opts|
      seen << argv
      [ "main\t#{HEAD}\t#{PR_URL}\t3\n", "", true ]
    end
    begin
      assert_equal [ "main", HEAD, PR_URL, "3" ], guard.send(:pr_facts)
    ensure
      ChangePrFacts.define_singleton_method(:capture, original)
    end
    refute_includes seen.first, HEAD
    assert_equal %w[gh pr view --json], seen.first.first(4)
  end

  def test_merge_ref_skips_flag_values_and_still_finds_the_selector
    assert_nil ChangePrFacts.merge_ref("gh pr merge --squash --match-head-commit #{HEAD}")
    assert_equal "612", ChangePrFacts.merge_ref("gh pr merge --match-head-commit #{HEAD} 612 --squash")
    assert_equal "612", ChangePrFacts.merge_ref("gh pr merge 612 --body note --match-head-commit #{HEAD}")
    assert_equal "612", ChangePrFacts.merge_ref("gh pr merge -R acme/widgets 612 --squash")
    assert_equal "612", ChangePrFacts.merge_ref("gh pr -R acme/widgets merge 612 --squash")
  end

  def test_the_denial_hint_carries_the_summary_the_request_needs
    assert_match(/--type carve-out --pr-url #{Regexp.escape(PR_URL)} --summary /, verdict)
  end

  # Autopilot: stands in for the carve-out tap on this repo's own PR, never on
  # a locked path, never for --auto or a missing --match-head-commit, and never
  # for a missing cf:change pass.
  def with_repo_identity
    original = CfProjectIdentity.method(:for)
    CfProjectIdentity.define_singleton_method(:for) { |_dir| CfProjectIdentity::Identity.new(id: REPO, slug: "s", root: "/r") }
    yield
  ensure
    CfProjectIdentity.define_singleton_method(:for, original)
  end

  def test_an_autopilot_merges_a_carve_out_with_no_tap_and_logs_it
    with_repo_identity do
      with_autopilot do |calls|
        assert_nil locked_verdict([ "scripts/pulse_watch.rb" ])
        assert_equal "carve_out", calls.first.first
        assert_equal "change_merge_guard", calls.first.last[:guard]
      end
    end
  end

  def locked_policy = policy(paths: [ "scripts/**", "CHANGE.md" ])

  def locked_verdict(files, command = "gh pr merge 612 --squash --match-head-commit #{HEAD}")
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    io = StringIO.new
    Guard.new(event, root: @root, pr: [ "main", HEAD, PR_URL ], base_policy: locked_policy, files: files, proof_store: @store).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  # D1a: the owner's autopilot covers locked paths too (the guards, the trust
  # files), but not the pinned never-waived ones. This reproduces the denial an active carve_out
  # grant used to return for a guard-script PR, and checks the waiver is logged.
  def test_an_autopilot_covers_a_locked_path_and_logs_it
    with_repo_identity do
      with_autopilot do |calls|
        assert_nil locked_verdict([ "scripts/x_guard.rb" ])
        assert_nil locked_verdict([ "scripts/cf_host_hook.rb" ])
        assert_nil locked_verdict([ "scripts/cf_host_hook.rb", "scripts/x.rb" ])
        assert_equal 3, calls.size
        assert(calls.all? { |gate, kw| gate == "carve_out" && kw[:guard] == "change_merge_guard" })
        assert_match(/PR #{Regexp.escape(PR_URL)} at #{HEAD}/, calls.first.last[:detail])
      end
    end
  end

  def test_an_autopilot_waives_neither_change_md_nor_a_registered_app_config
    assert ChangeAutopilot.locked_path?("CHANGE.md")
    with_repo_identity do
      with_autopilot do |calls|
        assert_match(/never waives a PR that changes CI proof \(CHANGE\.md\)/, unlisted_verdict([ "CHANGE.md" ]))
        assert_match(/no phone-approved carve-out/, unlisted_verdict([ "apps/web/CHANGE.app.yml" ], base_policy: app_policy))
        assert_empty calls
      end
    end
  end

  # The two-step bypass: under a window, PR 1 strips an entry from CHANGE.md's
  # carve_out_paths, then PR 2 changes the file it no longer lists. Neither
  # step is waived: CHANGE.md, the Rakefile and the gems are pinned.
  def test_an_autopilot_never_waives_stripping_the_carve_out_list
    with_repo_identity do
      with_autopilot do |calls|
        reason = unlisted_verdict([ "CHANGE.md" ], base_policy: policy(paths: [ "CHANGE.md", "Rakefile" ]))
        assert_match(/never waives a PR that changes CI proof \(CHANGE\.md\); a phone-tapped carve-out is required/, reason)
        assert_match(/no phone-approved carve-out is recorded/, reason)
        reason = unlisted_verdict([ "Rakefile" ], base_policy: policy(paths: [ "CHANGE.md" ]))
        assert_match(/carve-out \(Rakefile\): an autopilot window never waives a PR that changes CI proof \(Rakefile\)/, reason)
        assert_empty calls
      end
    end
  end

  def test_an_autopilot_never_waives_a_gemfile_change
    with_repo_identity do
      with_autopilot do |calls|
        reason = unlisted_verdict([ "Gemfile", "Gemfile.lock" ], base_policy: policy(paths: [ "**/*" ]))
        assert_match(/never waives a PR that changes CI proof \(Gemfile, Gemfile\.lock\)/, reason)
        assert_empty calls
      end
    end
  end

  # Decision 23's last round: the test helpers and the npm manifests feed the CI verdict.
  def test_an_autopilot_never_waives_the_shared_test_helpers_or_package_json
    with_repo_identity do
      with_autopilot do |calls|
        reason = unlisted_verdict([ "test/test_helpers.rb" ], base_policy: policy(paths: [ "**/*" ]))
        assert_match(/never waives a PR that changes CI proof \(test\/test_helpers\.rb\)/, reason)
        reason = unlisted_verdict([ "package.json" ], base_policy: policy(paths: [ "**/*" ]))
        assert_match(/never waives a PR that changes CI proof \(package\.json\)/, reason)
        assert_empty calls
      end
    end
  end

  def test_a_phone_receipt_merges_a_pinned_file_the_list_does_not_name
    approve(files: [ "Rakefile" ])
    with_repo_identity do
      with_autopilot do |calls|
        assert_nil unlisted_verdict([ "Rakefile" ], base_policy: policy(paths: []))
        assert_empty calls
      end
    end
  end

  def test_without_an_autopilot_a_locked_path_still_needs_the_tap
    with_repo_identity do
      assert_match(/no phone-approved carve-out/, locked_verdict([ "scripts/change_merge_guard.rb" ]))
    end
  end

  # Decision 19: CI proof is never waived by a window. The guard names the
  # files and asks for the phone, and the waiver is never even logged.
  CI_POLICY_PATHS = [ "scripts/**", "CHANGE.md", "Rakefile", ".github/workflows/ci.yml" ].freeze

  def ci_verdict(files, ci_entries: %w[same same])
    event = { "tool_name" => "Bash", "tool_input" => { "command" => "gh pr merge 612 --squash --match-head-commit #{HEAD}" } }
    io = StringIO.new
    Guard.new(event, root: @root, pr: [ "main", HEAD, PR_URL ], base_policy: policy(paths: CI_POLICY_PATHS), files: files,
                     proof_store: @store, ci_entries: ci_entries).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  def test_an_autopilot_never_waives_a_never_waived_file
    with_repo_identity do
      with_autopilot do |calls|
        reason = ci_verdict([ "scripts/x.rb", "Rakefile" ])
        assert_match(/never waives a PR that changes CI proof \(Rakefile\); a phone-tapped carve-out is required/, reason)
        assert_match(/no phone-approved carve-out is recorded/, reason)
        assert_empty calls
      end
    end
  end

  def test_a_changed_ci_yml_is_denied_under_an_autopilot_even_if_the_file_list_misses_it
    with_repo_identity do
      with_autopilot do |calls|
        reason = ci_verdict([ "scripts/pulse.rb" ], ci_entries: [ "100644 blob #{'1' * 40}", "100644 blob #{'2' * 40}" ])
        assert_match(%r{never waives a PR that changes CI proof \(\.github/workflows/ci\.yml\); a phone-tapped carve-out is required}, reason)
        assert_empty calls
        assert_match(/ci\.yml/, ci_verdict([], ci_entries: [ "100644 blob #{'1' * 40}", nil ]), "a deleted ci.yml differs")
      end
    end
  end

  def test_an_unchanged_ci_yml_keeps_the_autopilot_waiver
    with_repo_identity do
      with_autopilot do |calls|
        assert_nil ci_verdict([ "scripts/pulse.rb" ], ci_entries: [ "100644 blob #{'1' * 40}" ] * 2)
        assert_equal 1, calls.size
      end
    end
  end

  def test_an_unreadable_ci_yml_fails_closed
    with_repo_identity do
      with_autopilot do |calls|
        assert_match(/could not be classified \(no tree\).*fails closed/, ci_verdict([ "scripts/pulse.rb" ], ci_entries: ChangePrFacts::Unreadable.new("no tree")))
        assert_match(/could not be classified .*fails closed/, ci_verdict([ "scripts/pulse.rb" ], ci_entries: nil))
        assert_empty calls
      end
    end
  end

  def test_a_phone_receipt_still_merges_a_changed_ci_yml
    approve(files: [ ".github/workflows/ci.yml" ])
    with_repo_identity do
      with_autopilot do |calls|
        assert_nil ci_verdict([ ".github/workflows/ci.yml" ], ci_entries: [ "100644 blob #{'1' * 40}", "100644 blob #{'2' * 40}" ])
        assert_empty calls
      end
    end
  end

  def test_the_repo_root_follows_a_cd_before_the_merge
    Dir.mktmpdir do |dir|
      system("git", "init", "-q", dir, exception: true)
      real = File.realpath(dir)
      guard = ChangeMergeGuard.new({ "cwd" => "/", "tool_input" => { "command" => "cd #{dir} && gh pr merge 612 --squash" } })
      assert_equal real, File.realpath(guard.send(:repo_root))
      FileUtils.mkdir_p(File.join(dir, "sub"))
      [ "cd sub && cd .. && gh pr merge 612", "cd -P . && gh pr merge 612", "cd -- . && gh pr merge 612", "cd sub && cd - && gh pr merge 612", "gh pr merge 612 && cd /" ].each do |cmd|
        guard = ChangeMergeGuard.new({ "cwd" => dir, "tool_input" => { "command" => cmd } })
        assert_equal real, File.realpath(guard.send(:repo_root)), cmd
      end
    end
  end

  def test_a_merge_outside_any_checkout_fails_closed
    Dir.mktmpdir do |dir|
      event = { "tool_name" => "Bash", "cwd" => dir, "tool_input" => { "command" => "gh pr merge 612 --squash" } }
      io = StringIO.new
      ChangeMergeGuard.new(event).emit(io)
      reason = JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
      assert_match(/could not resolve the repository/, reason)
    end
  end

  def test_an_autopilot_still_refuses_auto_and_a_missing_head_match
    with_repo_identity do
      with_autopilot do
        assert_match(/not with --auto/, locked_verdict([ "scripts/pulse.rb" ], "gh pr merge 612 --squash --auto --match-head-commit #{HEAD}"))
        assert_match(/must carry --match-head-commit/, locked_verdict([ "scripts/pulse.rb" ], "gh pr merge 612 --squash"))
      end
    end
  end

  def test_an_autopilot_for_another_repo_does_not_apply
    with_autopilot do |calls|
      assert_match(/no phone-approved carve-out/, locked_verdict([ "scripts/pulse.rb" ]))
      assert_empty calls
    end
  end

  def test_an_autopilot_still_needs_the_cf_change_pass
    gated = ChangePolicy.new({ "approval_pins" => authoritative_pins, "admin_bypass" => { "allowed" => true, "carve_out_paths" => [ "scripts/**" ] },
                               "protected_branches" => [ "main" ], "promotion" => { "main" => { "require_change_pass" => true } },
                               "gate" => { "require_on" => "every_merge" } }, nil)
    event = { "tool_name" => "Bash", "tool_input" => { "command" => "gh pr merge 612 --squash --admin --match-head-commit #{HEAD}" } }
    with_repo_identity do
      with_autopilot do
        io = StringIO.new
        Guard.new(event, root: @root, pr: [ "main", HEAD, PR_URL ], base_policy: gated, files: [ "scripts/pulse.rb" ], proof_store: @store).emit(io)
        assert_match(/no passing .*cf:change run/, io.string)
      end
    end
  end
end

require_relative "support/pr_git_fixture"

# The file list the guard classifies from is computed locally for the exact
# head it read from the PR (P2): a real fixture repo stands in for the PR's
# repository (through the constructor's fetch_url seam, never git config), gh's
# reads are scripted, and nothing comes from an API list.
class ChangeMergeGuardHeadBoundTest < Minitest::Test
  include PhoneConsole
  include PrGitFixture

  REPO = "repo:github.com/acme/widgets"
  GUARD_FILE = "scripts/change_merge_guard.rb"

  # `reads` are what gh would answer to successive `pr view` calls, the last
  # one repeating. `api` answers the API's base ref.
  class LocalGuard < ChangeMergeGuard
    include UnprotectedCiApi

    def initialize(event, root:, reads:, base_policy:, proof_store:, api:, fetch_url:)
      super(event, fetch_url: fetch_url)
      @root = root
      @reads = reads.dup
      @base_policy = base_policy
      @proof_store = proof_store
      @api = api
    end

    private

    def repo_root = @root
    def pr_facts = @reads.size > 1 ? @reads.shift : (raise @reads.first if @reads.first.is_a?(Exception); @reads.first)
    def base_policy(*) = @base_policy
    def proof_store = @proof_store
    def api_runner = @api
  end

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    ENV.delete("CF_ALLOW_UNGATED_MERGE")
    start_phone_console
    @fx = build_pr_fixture(File.join(@home, "fx").tap { |d| FileUtils.mkdir_p(d) }, pr_files: { "docs/a.md" => "x\n" })
    File.write(File.join(@fx[:checkout], "CHANGE.md"), "---\nchange_policy: {}\n---\n")
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
  end

  def policy
    ChangePolicy.new({ "approval_pins" => authoritative_pins, "admin_bypass" => { "carve_out_paths" => [ "scripts/*guard*.rb", "CHANGE.md" ] },
                       "promotion" => { "main" => { "require_change_pass" => false } } }, nil)
  end

  # Pushes a PR head that also touches the guard; returns its sha.
  def head_touching_the_guard
    git!(@fx[:origin], "checkout", "-q", "pr")
    write_files!(@fx[:origin], GUARD_FILE => "# changed\n")
    git!(@fx[:origin], "add", "-A")
    git!(@fx[:origin], "commit", "-q", "-m", "guard")
    sha = git!(@fx[:origin], "rev-parse", "HEAD")
    git!(@fx[:origin], "checkout", "-q", "main")
    sha
  end

  def read(head, count: 1, base: "main") = [ base, head, PrGitFixture::PR_URL, count.to_s ]

  def guard(head, reads: nil, command: nil, fetch_url: @fx[:origin], root: @fx[:checkout])
    command ||= "gh pr merge 612 --squash --match-head-commit #{head}"
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    LocalGuard.new(event, root: root, reads: reads || [ read(head) ], base_policy: policy, proof_store: @store,
                          api: fake_api(@fx), fetch_url: fetch_url)
  end

  def verdict(head, **opts)
    io = StringIO.new
    guard(head, **opts).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  def approve(head, files)
    attrs = { "type" => "carve-out", "repo" => REPO, "sha" => head, "profile" => nil, "summary" => "merge", "pr_url" => PrGitFixture::PR_URL,
              "pr_title" => "Guard change", "base" => "main", "files" => files }
    ChangeCarveOutStore.new.record(repo: REPO, pr: "612", sha: head, proof: phone_proof(attrs), policy_sha: POLICY_SHA, recorded_by: "t")
  end

  # The guard reads the base CHANGE.md and the changed files from one scratch
  # fetch, and the fetch is blobless.
  class RealPolicyGuard < LocalGuard
    def base_policy(*args) = ChangeMergeGuard.instance_method(:base_policy).bind_call(self, *args)
  end

  def test_one_guard_run_fetches_once_and_blobless
    git!(@fx[:origin], "config", "uploadpack.allowFilter", "true")
    git!(@fx[:origin], "config", "uploadpack.allowAnySHA1InWant", "true")
    File.write(File.join(@fx[:origin], "CHANGE.md"), "---\nchange_policy:\n  promotion:\n    main:\n      require_change_pass: false\n---\n")
    git!(@fx[:origin], "add", "-A")
    git!(@fx[:origin], "commit", "-q", "-m", "policy")
    fetches = []
    real = ChangePrFacts.method(:run_git)
    spy = lambda do |dir, *args, **kw|
      fetches << args if args.include?("fetch")
      real.call(dir, *args, **kw)
    end
    command = "gh pr merge 612 --squash --match-head-commit #{@fx[:head_sha]}"
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    guard = RealPolicyGuard.new(event, root: @fx[:checkout], reads: [ read(@fx[:head_sha]) ], base_policy: nil, proof_store: @store,
                                       api: fake_api(@fx), fetch_url: "file://#{@fx[:origin]}")
    begin
      ChangePrFacts.define_singleton_method(:run_git, &spy)
      guard.emit(StringIO.new)
    ensure
      ChangePrFacts.define_singleton_method(:run_git, real)
    end
    assert_equal 1, fetches.size
    assert_includes fetches.first, "--filter=blob:none"
  end

  # ----- classification from the real head ---------------------------------

  def test_a_guardrail_file_present_only_in_the_real_head_is_classified_locked_and_a_carve_out
    head = head_touching_the_guard
    files = guard(head, reads: [ read(head, count: 2) ]).send(:changed_files, PrGitFixture::PR_URL, "main", head)
    assert_includes files, GUARD_FILE
    assert ChangeAutopilot.locked_path?(GUARD_FILE)
    assert_match(/carve-out \(#{Regexp.escape(GUARD_FILE)}\): .*no phone-approved carve-out is recorded/, verdict(head, reads: [ read(head, count: 2) ]))
  end

  def test_the_same_guard_edit_is_not_a_carve_out_at_the_earlier_head
    head_touching_the_guard
    assert_nil verdict(@fx[:head_sha])
  end

  def test_an_existing_receipt_over_the_same_list_still_verifies
    head = head_touching_the_guard
    approve(head, [ "docs/a.md", GUARD_FILE ])
    assert_nil verdict(head, reads: [ read(head, count: 2) ])
  end

  def test_a_receipt_over_a_different_list_is_refused
    head = head_touching_the_guard
    approve(head, [ GUARD_FILE ])
    assert_match(/files does not match/, verdict(head, reads: [ read(head, count: 2) ]))
  end

  # A PR head whose CHANGE.md holds `change_policy`, phone-approved.
  def approved_policy_head(change_policy)
    git!(@fx[:origin], "checkout", "-q", "pr")
    write_files!(@fx[:origin], "CHANGE.md" => "---\n#{change_policy}\n---\n")
    git!(@fx[:origin], "add", "-A")
    git!(@fx[:origin], "commit", "-q", "-m", "policy")
    head = git!(@fx[:origin], "rev-parse", "HEAD")
    git!(@fx[:origin], "checkout", "-q", "main")
    approve(head, [ "CHANGE.md", "docs/a.md" ])
    head
  end

  def policy_front(change_policy) = YAML.dump("change_policy" => change_policy).delete_prefix("---\n")
  def policy_verdict(head) = verdict(head, reads: [ read(head, count: 2) ])

  # Merged, each of these would refuse every later approval, so even an
  # approved carve-out is denied.
  def test_an_approved_pr_whose_own_change_md_breaks_the_approvers_is_denied
    entry = authoritative_pins.merge("id" => "a")
    passkey = { "require_approval_proof" => "passkey" }
    { policy_front(passkey.merge("approvers" => [ entry ], "approval_pins" => authoritative_pins)) => /mutually exclusive/,
      policy_front(passkey.merge("approvers" => [])) => /non-empty list/,
      policy_front(passkey.merge("approvers" => [ entry.merge("id" => "default") ])) => /must not be default/,
      policy_front("approvers" => [ entry ]) => /requires require_approval_proof: passkey/,
      policy_front(passkey.merge("approval_pins" => authoritative_pins.merge("rp_id" => 3))) => /rp_id must be a host name/,
      policy_front(passkey) => /approval_pins is required/,
      "change_policy: [ unclosed" => /cannot be parsed/ }.each do |front, reason|
      denied = policy_verdict(approved_policy_head(front))
      assert_match(/unable to approve anything/, denied, front)
      assert_match(reason, denied)
    end
  end

  # The base policy still judges the PR: a sound list in the head neither
  # helps nor hurts, and the tap is still required.
  def test_an_approved_pr_that_lists_approvers_soundly_merges_and_an_unapproved_one_does_not
    sound = policy_front("require_approval_proof" => "passkey", "approvers" => [ authoritative_pins.merge("id" => "a") ])
    head = approved_policy_head(sound)
    assert_nil policy_verdict(head)
    FileUtils.rm_rf(File.join(@home, ".claude", "cf", "change", ChangeCarveOutStore::DIR))
    assert_match(/no phone-approved carve-out is recorded/, policy_verdict(head))
  end

  # Counts what would hand PR content to the YAML parser: `git show` of a
  # CHANGE.md, and the parser itself on anything the marker is in.
  def watching_the_parser
    seen = { shown: 0, parsed: 0 }
    git = ChangePrFacts.method(:run_git)
    yaml = YAML.method(:safe_load)
    ChangePrFacts.define_singleton_method(:run_git) do |dir, *args, **kw|
      seen[:shown] += 1 if args.include?("show") && args.any? { |arg| arg.to_s.end_with?(":CHANGE.md") }
      git.call(dir, *args, **kw)
    end
    YAML.define_singleton_method(:safe_load) do |text, **kw|
      seen[:parsed] += 1 if text.to_s.include?("head-marker")
      yaml.call(text, **kw)
    end
    [ yield, seen ]
  ensure
    ChangePrFacts.define_singleton_method(:run_git, git)
    YAML.define_singleton_method(:safe_load, yaml)
  end

  def test_an_oversized_change_md_is_denied_without_being_shown_or_parsed
    padding = "# head-marker #{'x' * 100}\n" * 3000
    head = approved_policy_head("#{padding}#{policy_front({})}")
    denied, seen = watching_the_parser { policy_verdict(head) }
    assert_match(/CHANGE\.md is \d+ bytes, over the 262144 byte limit/, denied)
    assert_equal({ shown: 0, parsed: 0 }, seen)
  end

  def test_an_unapproved_pr_never_reaches_the_parser_and_an_approved_one_does
    head = approved_policy_head("# head-marker\n#{policy_front({})}")
    allowed, seen = watching_the_parser { policy_verdict(head) }
    assert_nil allowed
    assert_equal({ shown: 1, parsed: 1 }, seen)

    FileUtils.rm_rf(File.join(@home, ".claude", "cf", "change", ChangeCarveOutStore::DIR))
    denied, seen = watching_the_parser { policy_verdict(head) }
    assert_match(/no phone-approved carve-out is recorded/, denied)
    # The diff fingerprint may compare its raw text; nothing parses it.
    assert_equal 0, seen[:parsed]
  end

  def test_a_change_md_whose_size_cannot_be_read_is_denied
    head = approved_policy_head(policy_front({}))
    git = ChangePrFacts.method(:run_git)
    ChangePrFacts.define_singleton_method(:run_git) { |dir, *args, **kw| args.include?("cat-file") ? [ "", false ] : git.call(dir, *args, **kw) }
    assert_match(/cat-file.* failed|could not be read|fails closed/, policy_verdict(head))
  ensure
    ChangePrFacts.define_singleton_method(:run_git, git)
  end

  # Two sound edits git would merge into one file with both keys.
  def test_a_change_md_edited_on_both_sides_needs_a_rebase
    pad = (1..12).map { |i| "  # pad #{i}\n" }.join
    front = ->(top, bottom) { "change_policy:\n  require_approval_proof: passkey\n#{top}#{pad}#{bottom}  z: 1" }
    pins = "  approval_pins: #{JSON.generate(authoritative_pins)}\n"
    list = "  approvers: #{JSON.generate([ authoritative_pins.merge('id' => 'a') ])}\n"
    head = approved_policy_head(front.call("", list))
    write_files!(@fx[:origin], "CHANGE.md" => "---\n#{front.call(pins, '')}\n---\n")
    git!(@fx[:origin], "add", "-A")
    git!(@fx[:origin], "commit", "-q", "-m", "base policy")
    denied, seen = watching_the_parser { policy_verdict(head) }
    assert_match(/Rebase the PR on 'main'/, denied)
    assert_equal 0, seen[:shown]

    git!(@fx[:origin], "checkout", "-q", "pr")
    git!(@fx[:origin], "reset", "-q", "--hard", "main")
    write_files!(@fx[:origin], "docs/a.md" => "x\n")
    git!(@fx[:origin], "checkout", "-q", "main")
    assert_nil policy_verdict(approved_policy_head(front.call("", list)))
  end

  def test_a_pr_touching_no_carve_out_path_merges_with_no_carve_out_question
    assert_nil verdict(@fx[:head_sha])
  end

  # ----- P0-1: the classified commit is the head read, never the flag ------

  def test_the_flag_may_not_name_another_commit_than_the_head_the_guard_read
    head = head_touching_the_guard
    # the flag names the harmless earlier head while the PR head touches the guard
    assert_match(/must carry --match-head-commit #{head} exactly once/,
                 verdict(head, command: "gh pr merge 612 --squash --match-head-commit #{@fx[:head_sha]}"))
  end

  def test_two_flags_are_refused_whichever_comes_first_and_in_every_spelling
    head = head_touching_the_guard
    other = @fx[:head_sha]
    [ "--match-head-commit #{other} --match-head-commit #{head}", "--match-head-commit #{head} --match-head-commit #{other}",
      "--match-head-commit=#{other} --match-head-commit=#{head}", "--match-head-commit #{other} --match-head-commit=#{head}",
      "--match-head-commit #{head} --match-head-commit #{head}" ].each do |flags|
      assert_match(/exactly once/, verdict(head, command: "gh pr merge 612 --squash #{flags}"), flags)
    end
  end

  def test_a_short_sha_and_shell_syntax_in_the_flag_are_refused
    head = head_touching_the_guard
    [ head[0, 12], head.upcase, "$HEAD_SHA", "$(git rev-parse HEAD)", "`echo #{head}`", "#{head}$X", "${H:-#{head}}", "" ].each do |value|
      assert_match(/exactly once|chained/, verdict(head, command: "gh pr merge 612 --squash --match-head-commit=#{value}"), value.inspect)
    end
    assert_match(/exactly once/, verdict(head, command: 'gh pr merge 612 --squash --match-head-commit "$SHA"'))
  end

  def test_the_flag_in_either_spelling_with_the_head_read_is_accepted
    assert_nil verdict(@fx[:head_sha], command: "gh pr merge 612 --squash --match-head-commit=#{@fx[:head_sha]}")
    assert_nil verdict(@fx[:head_sha], command: "gh pr merge 612 --squash --match-head-commit #{@fx[:head_sha]}")
  end

  # ----- P1-2: every governed merge is bound to the classified head --------

  def test_a_merge_without_the_flag_is_refused_even_when_no_carve_out_path_is_touched
    assert_match(/must carry --match-head-commit #{@fx[:head_sha]} exactly once/, verdict(@fx[:head_sha], command: "gh pr merge 612 --squash"))
    assert_match(/exactly once/, verdict(@fx[:head_sha], command: "gh pr merge 612 --squash --auto"))
  end

  # ----- reads and the remote ----------------------------------------------

  def test_a_head_that_changes_between_reads_is_refused
    head = head_touching_the_guard
    reads = [ read(head, count: 2), read(@fx[:head_sha]) ]
    assert_match(/could not be classified \(the PR head changed while it was being checked\)/, verdict(head, reads: reads))
  end

  def test_a_base_retargeted_between_reads_is_refused
    reads = [ read(@fx[:head_sha]), read(@fx[:head_sha], base: "release") ]
    assert_match(/could not be classified \(the PR base changed while it was being checked\)/, verdict(@fx[:head_sha], reads: reads))
  end

  def test_a_second_read_that_fails_is_refused
    assert_match(/could not be read again/, verdict(@fx[:head_sha], reads: [ read(@fx[:head_sha]), nil ]))
  end

  def test_an_unreachable_remote_denies_the_merge
    assert_match(/could not be classified \(fetch of main/, verdict(@fx[:head_sha], fetch_url: File.join(@home, "gone")))
  end

  def test_an_unfetchable_head_denies_the_merge
    unknown = "e" * 40
    assert_match(/could not be classified/, verdict(unknown, reads: [ read(unknown) ]))
  end

  def test_the_callers_checkout_is_not_consulted_for_the_change
    FileUtils.rm_rf(File.join(@fx[:checkout], ".git"))
    assert_nil verdict(@fx[:head_sha])
  end

  # ----- tripwire: the API's count must agree ------------------------------

  def test_an_empty_local_list_for_a_pr_the_api_says_changes_files_is_refused
    git!(@fx[:origin], "checkout", "-q", "main")
    same_as_base = git!(@fx[:origin], "rev-parse", "main")
    assert_match(/API but none were found locally/, verdict(same_as_base, reads: [ read(same_as_base, count: 3) ]))
  end

  def test_a_differing_count_is_refused
    assert_match(/the API counts 5 changed files, the local diff 1/, verdict(@fx[:head_sha], reads: [ read(@fx[:head_sha], count: 5) ]))
    assert_match(/count could not be read/, verdict(@fx[:head_sha], reads: [ [ "main", @fx[:head_sha], PrGitFixture::PR_URL, nil ] ]))
  end

  # ----- P1-1: a failure of the guard itself fails closed ------------------

  def test_a_crash_denies_wherever_the_merge_runs
    reads = [ RuntimeError.new("boom") ]
    assert_match(/the merge guard failed \(RuntimeError\)/, verdict(@fx[:head_sha], reads: reads))
    FileUtils.rm(File.join(@fx[:checkout], "CHANGE.md"))
    assert_match(/the merge guard failed \(RuntimeError\)/, verdict(@fx[:head_sha], reads: reads))
  end

  # ----- phase 6: the patch fingerprint path --------------------------------

  LONG = (1..20).map { |n| "line #{n}\n" }.join

  def fingerprint_of(head)
    ChangePrFacts.patch_sha256(ChangePrFacts.local_change(url: PrGitFixture::PR_URL, head_sha: head, base_branch: "main", remote_url: @fx[:origin],
                                                          gh: fake_api(@fx), patch: true))
  end

  # Records what the recorder writes for a console-approved carve-out that
  # carries the fingerprint: the exact key and the second key.
  def approve_with_patch(head, files, patch: fingerprint_of(head), pr: "612")
    attrs = { "type" => "carve-out", "repo" => REPO, "sha" => head, "profile" => nil, "summary" => "merge", "pr_url" => PrGitFixture::PR_URL,
              "pr_title" => "Guard change", "base" => "main", "files" => files, "patch_sha256" => patch }
    proof = phone_proof(attrs)
    store = ChangeCarveOutStore.new
    store.record(repo: REPO, pr: pr, sha: head, proof: proof, policy_sha: POLICY_SHA, recorded_by: "t")
    store.record_patch(repo: REPO, pr: pr, patch_sha256: patch, proof: proof, policy_sha: POLICY_SHA, recorded_by: "t")
  end

  def commit_on(branch, files, message: "change")
    git!(@fx[:origin], "checkout", "-q", branch)
    write_files!(@fx[:origin], files)
    git!(@fx[:origin], "add", "-A")
    git!(@fx[:origin], "commit", "-q", "-m", message)
    git!(@fx[:origin], "rev-parse", "HEAD").tap { git!(@fx[:origin], "checkout", "-q", "main") }
  end

  def rebase_pr!
    git!(@fx[:origin], "checkout", "-q", "pr")
    git!(@fx[:origin], "rebase", "-q", "main")
    git!(@fx[:origin], "rev-parse", "HEAD").tap { git!(@fx[:origin], "checkout", "-q", "main") }
  end

  # Approves head A (touching the guard), then rebases the PR onto a moved main: head B.
  def approved_then_rebased
    approved = head_touching_the_guard
    approve_with_patch(approved, [ "docs/a.md", GUARD_FILE ])
    commit_on("main", { "unrelated.md" => "u\n" }, message: "main moves")
    [ approved, rebase_pr! ]
  end

  def run_guard(head, **opts)
    io = StringIO.new
    guard(head, **opts).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  def test_a_receipt_for_head_a_lets_a_rebased_head_b_with_the_same_diff_land
    approved, head = approved_then_rebased
    refute_equal approved, head
    assert_nil verdict(head, reads: [ read(head, count: 2) ])
  end

  def test_the_exact_head_still_lands_with_only_the_exact_key
    head = head_touching_the_guard
    approve(head, [ "docs/a.md", GUARD_FILE ])
    assert_nil verdict(head, reads: [ read(head, count: 2) ])
  end

  def test_a_changed_diff_at_the_new_head_needs_a_new_approval
    approve_with_patch(head_touching_the_guard, [ "docs/a.md", GUARD_FILE ])
    head = commit_on("pr", { GUARD_FILE => "# changed differently\n" })
    assert_match(/no approval matches this diff \(the diff changed since the approved head\)/, verdict(head, reads: [ read(head, count: 2) ]))
  end

  def test_a_signed_file_list_that_differs_from_the_recomputed_one_is_refused
    approved = head_touching_the_guard
    approve_with_patch(approved, [ GUARD_FILE ], patch: fingerprint_of(approved))
    commit_on("main", { "unrelated.md" => "u\n" }, message: "main moves")
    head = rebase_pr!
    assert_match(/files does not match/, verdict(head, reads: [ read(head, count: 2) ]))
  end

  def test_a_base_that_changed_one_of_the_prs_own_files_needs_a_new_approval
    commit_on("main", { GUARD_FILE => LONG }, message: "guard on main")
    rebase_pr!
    approved = commit_on("pr", { GUARD_FILE => LONG.sub("line 5\n", "line five\n") })
    approve_with_patch(approved, [ "docs/a.md", GUARD_FILE ])
    commit_on("main", { GUARD_FILE => LONG.sub("line 18\n", "line eighteen\n") }, message: "base edits the same file")
    head = rebase_pr!
    refute_equal fingerprint_of(approved), fingerprint_of(head)
    assert_match(/no approval matches this diff/, verdict(head, reads: [ read(head, count: 2) ]))
  end

  def test_an_ambiguous_hunk_has_no_fingerprint_so_only_the_exact_head_applies
    block = (1..7).map { |n| "dup #{n}\n" }.join
    commit_on("main", { GUARD_FILE => "#{block}--\n#{block}" }, message: "dups on main")
    rebase_pr!
    head = commit_on("pr", { GUARD_FILE => "#{block.sub("dup 4\n", "dup four\n")}--\n#{block}" })
    assert_nil fingerprint_of(head)
    assert_match(/no fingerprint \(empty, binary or ambiguous\)/, verdict(head, reads: [ read(head, count: 2) ]))
  end

  def test_the_head_moving_between_the_fingerprint_reads_is_refused_and_nothing_is_reused
    _approved, head = approved_then_rebased
    reads = [ read(head, count: 2), read(head, count: 2), read(@fx[:head_sha], count: 2) ]
    assert_match(/could not be classified \(the PR head changed while it was being checked\)/, verdict(head, reads: reads))
  end

  def test_a_base_retargeted_between_the_fingerprint_reads_is_refused
    _approved, head = approved_then_rebased
    reads = [ read(head, count: 2), read(head, count: 2), read(head, count: 2, base: "release") ]
    assert_match(/could not be classified \(the PR base changed while it was being checked\)/, verdict(head, reads: reads))
  end

  def test_a_receipt_signed_for_main_does_not_pass_for_the_pr_retargeted
    _approved, head = approved_then_rebased
    git!(@fx[:origin], "branch", "release", "main")
    command = "gh pr merge 612 --squash --match-head-commit #{head}"
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    retargeted = LocalGuard.new(event, root: @fx[:checkout], reads: [ read(head, base: "release", count: 2) ], base_policy: policy, proof_store: @store,
                                       api: fake_api(@fx, branch: "release"), fetch_url: @fx[:origin])
    io = StringIO.new
    retargeted.emit(io)
    assert_match(/base does not match the expected context/, JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason"))
  end

  def test_a_receipt_for_another_pr_number_does_not_pass
    approve_with_patch(head_touching_the_guard, [ "docs/a.md", GUARD_FILE ], pr: "613")
    commit_on("main", { "unrelated.md" => "u\n" }, message: "main moves")
    head = rebase_pr!
    assert_match(/no approval matches this diff/, verdict(head, reads: [ read(head, count: 2) ]))
  end

  def test_a_receipt_a_day_old_does_not_pass_on_the_fingerprint_path
    @now -= 90_000
    approve_with_patch(head_touching_the_guard, [ "docs/a.md", GUARD_FILE ])
    commit_on("main", { "unrelated.md" => "u\n" }, message: "main moves")
    head = rebase_pr!
    assert_match(/24h old or older/, verdict(head, reads: [ read(head, count: 2) ]))
  end

  def test_auto_and_a_wrong_head_flag_are_refused_before_the_fingerprint_path
    _approved, head = approved_then_rebased
    reads = [ read(head, count: 2) ]
    assert_match(/exactly once/, verdict(head, command: "gh pr merge 612 --squash --auto", reads: reads))
    assert_match(/exactly once/, verdict(head, command: "gh pr merge 612 --squash --match-head-commit #{@fx[:head_sha]}", reads: reads))
    assert_match(/not with --auto/, verdict(head, command: "gh pr merge 612 --squash --auto --match-head-commit #{head}", reads: reads))
  end
end

# The shapes of command the guard must read or refuse (P0-1, P0-2, P1-2): -R,
# --repo and GH_REPO, chaining, a PR it cannot read, a spent budget.
class ChangeMergeGuardShapeTest < Minitest::Test
  SHA = "c" * 40
  URL = "https://github.com/acme/widgets/pull/714"
  GATED = ChangePolicy.new({ "promotion" => { "main" => { "require_change_pass" => true } } }, "base")

  class ShapeGuard < ChangeMergeGuard
    include UnprotectedCiApi

    def initialize(event, root:, pr: :real, policy: GATED, spent: false)
      super(event)
      @root = root
      @pr = pr
      @policy = policy
      @spent = spent
    end

    private

    def repo_root = @root
    def base_policy(*) = @policy
    def changed_files(*) = []
    def pr_facts = @pr == :real ? super : @pr
    def budget = @spent ? ChangePrFacts::Budget.new(0) : super
  end

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    ENV.delete("CF_ALLOW_UNGATED_MERGE")
    @governed = File.join(@home, "governed")
    @plain = File.join(@home, "plain")
    [ @governed, @plain ].each { |dir| FileUtils.mkdir_p(dir) }
    File.write(File.join(@governed, "CHANGE.md"), "---\nchange_policy: {}\n---\n")
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
  end

  def verdict(command, root: @plain, **opts)
    io = StringIO.new
    ShapeGuard.new({ "tool_name" => "Bash", "tool_input" => { "command" => command } }, root: root, **opts).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  def pr = [ "main", SHA, URL, "0" ]

  # ----- P0-1: -R, --repo and GH_REPO no longer skip the guard --------------

  def test_every_spelling_of_the_target_repo_is_judged_from_a_checkout_with_no_change_md
    [ "gh pr merge -R acme/widgets 714 --squash --admin", "gh pr merge 714 --repo acme/widgets --admin", "gh pr merge 714 --repo=acme/widgets --admin",
      "gh pr -R acme/widgets merge 714 --admin", "GH_REPO=acme/widgets gh pr merge 714 --admin" ].each do |command|
      assert_match(/admin-bypass merge into 'main' is not permitted/, verdict("#{command} --match-head-commit #{SHA}", pr: pr), command)
    end
  end

  def test_the_pr_view_names_the_target_repo
    seen = []
    original = ChangePrFacts.method(:capture)
    ChangePrFacts.define_singleton_method(:capture) do |_env, argv, _timeout, **_opts|
      seen << argv
      [ "", "no such pr", false ]
    end
    begin
      assert_match(/could not be read/, verdict("gh pr merge -R acme/widgets 714 --admin --match-head-commit #{SHA}"))
      assert_match(/could not be read/, verdict("GH_REPO=acme/widgets gh pr merge 714 --admin --match-head-commit #{SHA}"))
    ensure
      ChangePrFacts.define_singleton_method(:capture, original)
    end
    assert(seen.all? { |argv| argv.first(3) == %w[gh pr view] && argv.each_cons(2).include?(%w[-R acme/widgets]) && argv.include?("714") })
  end

  def test_a_pr_that_cannot_be_read_denies_everywhere_and_says_so
    assert_match(/could not be read/, verdict("gh pr merge 5 --squash", root: @governed, pr: nil))
    assert_match(/could not be read/, verdict("gh pr merge 5 -R acme/widgets", pr: nil))
    assert_match(/could not be read/, verdict("gh pr merge #{URL}", pr: nil))
    assert_match(/the PR could not be read/, verdict("gh pr merge 5 --squash", pr: nil), "a plain checkout too: the merge would fail anyway")
  end

  def test_a_merge_the_guard_cannot_parse_is_denied_even_from_a_plain_checkout
    [ "bash -c 'gh pr merge 5 --admin'", "(gh pr merge 5 --admin)", "eval 'gh pr merge 5'" ].each do |command|
      assert_match(/cannot read/, verdict(command, pr: pr), command)
    end
  end

  # ----- P0-2 and P1-1: nothing runs between the check and the merge --------

  def test_a_chained_merge_is_denied_and_the_text_names_the_single_command_form
    chained = [ "echo --match-head-commit #{SHA}; git push origin evil:branch && gh pr merge 714 --squash --admin", "gh pr edit 714 --base x && gh pr merge 714 --admin --match-head-commit #{SHA}",
                "gh pr merge 714 --admin --match-head-commit #{SHA} && git push", "gh pr merge 714 --admin --match-head-commit #{SHA} | cat",
                "gh pr merge 714 --admin --match-head-commit #{SHA} & git push", "gh pr merge 714 --admin --match-head-commit #{SHA} --body \"$(git push)\"" ]
    chained.each do |command|
      reason = verdict(command, root: @governed, pr: pr)
      assert_match(/chained with other commands/, reason, command)
      assert_includes reason, "gh pr merge <n> --squash --admin --match-head-commit <the full 40-character sha of the PR head>"
    end
  end

  def test_a_leading_cd_still_merges
    assert_match(/admin-bypass merge into 'main' is not permitted/, verdict("cd #{@governed} && gh pr merge 714 --admin --match-head-commit #{SHA}", root: @governed, pr: pr))
  end

  def test_the_flag_is_read_only_from_the_merges_own_argv
    reason = verdict("echo --match-head-commit #{SHA}; gh pr merge 714 --admin", root: @governed, pr: pr)
    assert_match(/chained/, reason)
  end

  # ----- the API and aliases -----------------------------------------------

  def test_a_merge_through_the_api_or_an_alias_is_denied_for_a_governed_checkout
    [ "gh api -X PUT repos/acme/widgets/pulls/714/merge", "gh alias set m 'pr merge'", "gh alias set -s m 'gh pr merge $1 --admin'" ].each do |command|
      assert_match(/skips the merge guard/, verdict(command, root: @governed, pr: pr), command)
      assert_nil verdict(command, root: @plain, pr: pr), "an ungoverned checkout is untouched: #{command}"
    end
  end

  # ----- P1-2: one budget for everything -----------------------------------

  def test_a_spent_budget_denies_wherever_the_merge_runs
    assert_match(/the merge guard failed \(ChangePrFacts::TimedOut\)/, verdict("gh pr merge 714 --admin --match-head-commit #{SHA}", root: @governed, spent: true))
    assert_match(/the merge guard failed/, verdict("gh pr merge -R acme/widgets 714 --admin --match-head-commit #{SHA}", spent: true))
    assert_match(/the merge guard failed/, verdict("gh pr merge 714 --admin --match-head-commit #{SHA}", root: @plain, spent: true))
  end

  def test_an_unreadable_base_policy_denies_an_explicit_target_even_without_a_change_md
    assert_equal "deny", JSON.parse(begin
      io = StringIO.new
      ShapeGuard.new({ "tool_name" => "Bash", "tool_input" => { "command" => "gh pr merge -R acme/widgets 714 --admin --match-head-commit #{SHA}" } },
                     root: @plain, pr: pr, policy: :unreadable).emit(io)
      io.string
    end).dig("hookSpecificOutput", "permissionDecision")
  end

  # ----- the third review: spellings, comments, the API, redirections -------

  def test_a_merge_spelled_with_quotes_or_an_escape_is_judged_like_any_other
    [ "g\\h pr merge 714 --admin", "g''h pr merge 714 --admin", '"gh" pr merge 714 --admin', "/opt/homebrew/bin/gh pr merge 714 --admin",
      "command gh pr merge 714 --admin", "env gh pr merge 714 --admin", "env GH_REPO=acme/widgets gh pr merge 714 --admin" ].each do |command|
      assert_match(/admin-bypass merge into 'main' is not permitted/, verdict("#{command} --match-head-commit #{SHA}", pr: pr), command)
    end
  end

  def test_the_flag_in_a_comment_does_not_count
    reason = verdict("gh pr merge 714 --admin # --match-head-commit #{SHA}", root: @governed, pr: pr)
    assert_match(/must carry --match-head-commit #{SHA} exactly once/, reason)
  end

  def test_an_opaque_graphql_query_is_denied_for_a_governed_checkout_only
    command = "gh api graphql -F query=@merge.gql"
    assert_match(/reads its query from a file/, verdict(command, root: @governed, pr: pr))
    assert_nil verdict(command, root: @plain, pr: pr)
  end

  def test_the_api_merge_endpoint_with_a_query_string_is_denied_for_a_governed_checkout
    assert_match(/skips the merge guard/, verdict("gh api -X PUT repos/acme/widgets/pulls/714/merge?merge_method=squash", root: @governed, pr: pr))
  end

  def test_a_command_word_built_at_run_time_is_denied_even_from_a_plain_checkout
    [ "x=gh; $x pr merge 714 --admin", "gh pr $'merge' 714 --admin", "$GH pr merge 714" ].each do |command|
      assert_match(/cannot read/, verdict(command, pr: pr), command)
    end
  end

  def test_a_pipe_or_a_redirection_is_denied_and_the_text_says_so
    [ "--match-head-commit #{SHA} | tee out", "--match-head-commit #{SHA} 2>&1", "--match-head-commit #{SHA} > out" ].each do |tail|
      reason = verdict("gh pr merge 714 --admin #{tail}", root: @governed, pr: pr)
      assert_includes reason, "Run the merge as its own command with no pipe or redirection", tail
    end
  end

  def test_a_quoted_cd_path_with_a_space_still_merges
    path = File.join(@home, "my repo")
    FileUtils.mkdir_p(path)
    assert_match(/admin-bypass merge into 'main' is not permitted/, verdict(%(cd "#{path}" && gh pr merge 714 --admin --match-head-commit #{SHA}), root: @governed, pr: pr))
  end
end
