# frozen_string_literal: true

require_relative "test_helpers"
require "json"
require "yaml"
require_relative "#{SKILL_SCRIPTS}/change_tag_guard"
require_relative "#{SKILL_SCRIPTS}/change_gate_store"
require_relative "#{SKILL_SCRIPTS}/change_override_store"
require_relative "#{SKILL_SCRIPTS}/change_release_store"
require_relative "support/phone_console"
require_relative "support/autopilot_stub"

# A guard with only repo_root stubbed, so the decision logic (ChangeTagRefs
# resolution, the CHANGE.md policy read, the gate store read, the git-backed
# ancestor/prior-tag checks) all run for real against the fixture repo built
# in setup, exactly as they would in a live hook.
class StubTagGuard < ChangeTagGuard
  # base_policy: :same_as_root (default) reads the trunk's policy for real
  # (origin/<trunk>, fetched from the fixture's bare @origin), exercising the
  # production base-read path. Pass an explicit ChangePolicy, nil, or
  # :unreadable to force the #553 fail-closed/fail-open branches directly.
  def initialize(event, root:, base_policy: :same_as_root, repo: nil, proof_store: nil)
    super(event)
    @root = root
    @stub_base_policy = base_policy
    @stub_repo = repo
    @stub_proof_store = proof_store
  end

  private

  def release_repo = @stub_repo
  def proof_store = @stub_proof_store || super

  def repo_root = @root
  # In process, so a test can watch what the check calls; ForkedTagGuard keeps
  # the real child process.
  def within_budget = yield

  def default_branch(_source)
    "main"
  end

  def base_policy(source, trunk)
    return super if @stub_base_policy == :same_as_root

    @stub_base_policy
  end
end

class ForkedTagGuard < StubTagGuard
  def initialize(event, seconds: ChangePrFacts::DEADLINE, check: nil, **)
    super(event, **)
    @seconds = seconds
    @check = check
  end

  private

  def budget = ChangePrFacts::Budget.new(@seconds)
  def within_budget(&) = ChangePrFacts.within(budget, &)
  def violation = @check ? @check.call : super
end

class ChangeTagGuardTest < Minitest::Test
  include PhoneConsole
  include AutopilotStub

  def setup
    @home = Dir.mktmpdir
    @prev_home = Dir.home
    ENV["HOME"] = @home
    ENV.delete("CF_ALLOW_UNGATED_MERGE")

    @origin = Dir.mktmpdir
    @repo = Dir.mktmpdir
    GitFixture.git_init(@origin, "--bare", "-b", "main")
    GitFixture.git_init(@repo, "-b", "main")
    git("config", "user.email", "test@example.com")
    git("config", "user.name", "Test")
    git("remote", "add", "origin", @origin)
    write_file("app.txt", "one")
    git("add", "app.txt")
    git("commit", "-q", "-m", "initial")
    git("push", "-q", "origin", "main")
  end

  def teardown
    ENV["HOME"] = @prev_home
    FileUtils.remove_entry(@home)
    FileUtils.remove_entry(@origin)
    FileUtils.remove_entry(@repo)
  end

  def git(*args) = GitFixture.git(@repo, *args)
  def write_file(name, contents) = File.write(File.join(@repo, name), contents)
  def head_sha = git("rev-parse", "HEAD").strip

  # Commits and pushes CHANGE.md to origin/main, the real base the guard now
  # reads (#553), so the existing suite below continues to exercise genuine
  # base-branch policy, not a working-tree copy the guard no longer trusts.
  def write_change_md(policy_yaml)
    front = "change_config:\n  project: app\n  lanes:\n    k6: { enabled: true }\n#{policy_yaml}"
    File.write(File.join(@repo, "CHANGE.md"), "---\n#{front}---\n\nbody\n")
    git("add", "CHANGE.md")
    git("commit", "-q", "-m", "change.md")
    git("push", "-q", "origin", "HEAD:main")
  end

  def record_pass(sha: head_sha, profile: nil)
    ChangeGateStore.new(sha, profile: profile).record(
      scope: "all", status: "pass", project: "app", lanes: {}, report: "r.md"
    )
  end

  def decision(command)
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    io = StringIO.new
    StubTagGuard.new(event, root: @repo).emit(io)
    return nil if io.string.empty?

    parsed = JSON.parse(io.string).dig("hookSpecificOutput")
    [ parsed["permissionDecision"], parsed["permissionDecisionReason"] ]
  end

  RELEASE_REPO = "repo:github.com/acme/widgets"

  def passkey_policy
    <<~YAML
      change_policy:
        require_approval_proof: passkey
        approval_pins:
          receipt_key_fingerprint: "#{authoritative_pins["receipt_key_fingerprint"]}"
          rp_id: #{HOST}
        promotion:
          tag:skills/v*: { require_change_pass: true }
    YAML
  end

  # A tagged commit with a passing run and the passkey policy on origin/main.
  def release_fixture(now: Time.now.utc)
    start_phone_console(now: now)
    write_change_md(passkey_policy)
    git("tag", "skills/v1.0.0")
    record_pass
  end

  def release_attrs(tag: "skills/v1.0.0", sha: head_sha, repo: RELEASE_REPO)
    { "type" => "release", "repo" => repo, "sha" => sha, "profile" => nil, "tag" => tag, "commit" => sha }
  end

  def approve_release(tag: "skills/v1.0.0", sha: head_sha, proof: nil)
    ChangeReleaseStore.new.record(repo: RELEASE_REPO, tag: tag, sha: sha, proof: proof || phone_proof(release_attrs(tag: tag, sha: sha)),
                                  policy_sha: POLICY_SHA, recorded_by: "t")
  end

  def release_verdict(command = "git push origin skills/v1.0.0", repo: RELEASE_REPO)
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    io = StringIO.new
    StubTagGuard.new(event, root: @repo, repo: repo, proof_store: @store).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  def test_a_protected_tag_without_a_release_record_is_denied
    release_fixture
    assert_match(/needs a phone release approval: no phone-approved release is recorded for skills\/v1.0.0 at commit #{head_sha[0, 12]}/, release_verdict)
  end

  def test_a_phone_approved_release_is_allowed
    release_fixture
    approve_release
    assert_nil release_verdict
    assert_nil release_verdict("git push origin refs/tags/skills/v1.0.0")
  end

  # 0.41.0: a listed approver's release tap passes; an unlisted console's does not.
  def test_an_approvers_policy_accepts_only_a_listed_console
    start_phone_console
    { "evil.example.com" => false, HOST => true }.each do |rp, allowed|
      write_change_md(passkey_policy.sub("approval_pins:\n", "approvers:\n    - id: a\n").gsub("    receipt_key", "      receipt_key")
                                    .gsub("    rp_id", "      rp_id").sub("rp_id: #{HOST}", "rp_id: #{rp}"))
      git("tag", "-f", "skills/v1.0.0")
      record_pass
      approve_release
      verdict = release_verdict
      assert_equal allowed, verdict.nil?, rp
      assert_match(/not a listed approver/, verdict) unless allowed
    end
  end

  def test_broken_approvers_refuse_protected_tags_only
    start_phone_console
    write_change_md(passkey_policy.sub("  promotion:", "  approvers: []\n  promotion:"))
    git("tag", "skills/v1.0.0")
    git("tag", "notes-1")
    assert_match(/approvals cannot be checked/, release_verdict)
    assert_nil release_verdict("git push origin notes-1")
  end

  # The rules parse the tagged commit's own files, so an unapproved commit is
  # refused before any of them is read.
  def test_an_unapproved_tag_is_denied_before_its_files_are_read
    release_fixture
    reads = 0
    real = ChangeTrust.method(:with_snapshot)
    ChangeTrust.define_singleton_method(:with_snapshot) do |*args, &block|
      reads += 1
      real.call(*args, &block)
    end
    assert_match(/no phone-approved release is recorded/, release_verdict)
    assert_equal 0, reads
    approve_release
    release_verdict
    assert_operator reads, :>, 0
  ensure
    ChangeTrust.define_singleton_method(:with_snapshot, real)
  end

  def test_the_release_approval_binds_the_exact_commit
    release_fixture
    approve_release
    write_file("app.txt", "two")
    git("commit", "-q", "-am", "later")
    git("push", "-q", "origin", "HEAD:main")
    record_pass
    git("tag", "-f", "skills/v1.0.0")
    assert_match(/no phone-approved release is recorded/, release_verdict)
  end

  def test_the_release_approval_binds_the_exact_tag
    release_fixture
    git("tag", "skills/v1.0.1")
    approve_release
    assert_match(/no phone-approved release is recorded for skills\/v1.0.1/, release_verdict("git push origin skills/v1.0.1"))
  end

  def test_a_receipt_for_another_commit_or_tag_stored_under_this_key_is_refused
    release_fixture
    approve_release(proof: phone_proof(release_attrs(tag: "skills/v9.9.9")))
    assert_match(/release receipt is refused/, release_verdict)
  end

  def test_a_receipt_for_another_repo_is_refused
    release_fixture
    approve_release(proof: phone_proof(release_attrs(repo: "repo:github.com/acme/other")))
    assert_match(/release receipt is refused/, release_verdict)
  end

  def test_a_stale_release_receipt_is_denied
    release_fixture(now: Time.now.utc - 25 * 3600)
    approve_release
    assert_match(/24h old or older/, release_verdict)
  end

  def test_a_proofless_release_record_is_denied
    release_fixture
    ChangeReleaseStore.new.record(repo: RELEASE_REPO, tag: "skills/v1.0.0", sha: head_sha, proof: nil, policy_sha: POLICY_SHA, recorded_by: "t")
    assert_match(/release receipt is refused/, release_verdict)
  end

  def with_repo_identity(id = RELEASE_REPO)
    original = CfProjectIdentity.method(:for)
    CfProjectIdentity.define_singleton_method(:for) { |_dir| CfProjectIdentity::Identity.new(id: id, slug: "s", root: "/r") }
    yield
  ensure
    CfProjectIdentity.define_singleton_method(:for, original)
  end

  def test_an_autopilot_with_release_allows_a_tag_push_with_no_receipt_and_logs_it
    release_fixture
    with_repo_identity do
      with_autopilot do |calls|
        assert_nil release_verdict
        assert_equal "release", calls.first.first
        assert_equal "change_tag_guard", calls.first.last[:guard]
        assert_match(%r{tag skills/v1.0.0 at #{head_sha}}, calls.first.last[:detail])
      end
    end
  end

  # An autopilot signed for these families (nil for none), judged the way the
  # real reader judges a match; records the matches it is asked about.
  def with_family_autopilot(families)
    asked = []
    original = ChangeAutopilot.method(:waive!)
    ChangeAutopilot.define_singleton_method(:waive!) do |_gate, match: {}, **_row|
      asked << match
      families.nil? || (match[:release_tag] && families.include?(match[:release_tag])) ? "a" * 64 : nil
    end
    yield asked
  ensure
    ChangeAutopilot.define_singleton_method(:waive!, original)
  end

  def test_a_family_narrowed_autopilot_waives_a_listed_family_and_denies_another
    start_phone_console(now: Time.now.utc)
    write_change_md(passkey_policy.sub("tag:skills/v*: { require_change_pass: true }",
                                       "tag:skills/v*: { require_change_pass: true }\n    tag:spec/v*: { require_change_pass: true }"))
    git("tag", "skills/v1.0.0")
    git("tag", "spec/v1.0.0")
    record_pass
    with_repo_identity do
      with_family_autopilot(%w[skills]) do |asked|
        assert_nil release_verdict("git push origin skills/v1.0.0")
        assert_match(/needs a phone release approval/, release_verdict("git push origin spec/v1.0.0"))
        assert_equal [ { release_tag: "skills" }, { release_tag: "spec" } ], asked
      end
    end
  end

  def test_a_tag_with_no_family_prefix_is_asked_with_no_family_and_a_narrowed_window_denies_it
    start_phone_console(now: Time.now.utc)
    write_change_md(passkey_policy.sub("tag:skills/v*:", "tag:v*:"))
    git("tag", "v1.0.0")
    record_pass
    with_repo_identity do
      with_family_autopilot(%w[skills]) do |asked|
        assert_match(/needs a phone release approval/, release_verdict("git push origin v1.0.0"))
        assert_equal [ { release_tag: nil } ], asked
      end
      with_family_autopilot(nil) { assert_nil release_verdict("git push origin v1.0.0") }
    end
  end

  def test_an_image_tag_is_denied_before_any_family_is_asked
    start_phone_console(now: Time.now.utc)
    write_change_md(passkey_policy.sub("tag:skills/v*:", "tag:image/v*:"))
    git("tag", "image/v1.0.0")
    record_pass
    with_repo_identity do
      with_family_autopilot(nil) do |asked|
        assert_match(/needs a phone release approval/, release_verdict("git push origin image/v1.0.0"))
        assert_empty asked
      end
    end
  end

  def test_without_an_active_release_scope_the_tag_push_is_denied
    release_fixture
    with_repo_identity do
      assert_match(/needs a phone release approval/, release_verdict)
    end
  end

  def test_an_autopilot_for_another_repo_does_not_waive_the_tag_tap
    release_fixture
    with_repo_identity("repo:github.com/acme/other") do
      with_autopilot do |calls|
        assert_match(/needs a phone release approval/, release_verdict)
        assert_empty calls
      end
    end
  end

  def test_an_autopilot_never_waives_an_image_tag
    start_phone_console(now: Time.now.utc)
    write_change_md(passkey_policy.sub("tag:skills/v*:", "tag:image/v*:"))
    git("tag", "image/v1.0.0")
    record_pass
    with_repo_identity do
      with_autopilot do |calls|
        assert_match(/needs a phone release approval/, release_verdict("git push origin image/v1.0.0"))
        assert_empty calls
      end
    end
  end

  def test_an_autopilot_with_release_still_needs_the_cf_change_pass
    release_fixture
    ChangeGateStore.new(head_sha, profile: nil).record(scope: "all", status: "fail", project: "app", lanes: {}, report: "r.md")
    with_repo_identity do
      with_autopilot do
        assert_match(/gated: no passing/, release_verdict)
      end
    end
  end

  def test_a_standing_override_does_not_waive_the_release_approval
    release_fixture
    ChangeOverrideStore.new(head_sha, profile: nil).record(reason: "urgent release please", recorded_by: "cf")
    assert_match(/needs a phone release approval/, release_verdict)
  end

  def test_a_destination_without_an_identity_fails_closed
    release_fixture
    approve_release
    assert_match(/no host\/owner\/repo identity/, release_verdict(repo: nil))
  end

  def test_gh_release_create_needs_the_approval_too
    release_fixture
    assert_match(/needs a phone release approval/, release_verdict("gh release create skills/v1.0.0"))
    approve_release
    assert_nil release_verdict("gh release create skills/v1.0.0")
  end

  def test_the_escape_hatch_still_allows
    release_fixture
    ENV["CF_ALLOW_UNGATED_MERGE"] = "1"
    assert_nil release_verdict
  ensure
    ENV.delete("CF_ALLOW_UNGATED_MERGE")
  end

  def test_a_policy_without_the_passkey_level_does_not_ask_for_a_release_record
    start_phone_console
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")
    record_pass(profile: "staging")
    assert_nil release_verdict("git push origin staging/v1.0.0")
  end

  BASIC_POLICY = <<~YAML
    change_policy:
      promotion:
        tag:staging/v*: { require_change_pass: true, profile: staging }
  YAML

  def test_denies_a_protected_tag_push_with_no_recorded_pass
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")

    decision, = decision("git push origin staging/v1.0.0")
    assert_equal "deny", decision
  end

  def test_allows_once_a_passing_record_exists_under_the_right_profile
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")
    record_pass(profile: "staging")

    assert_nil decision("git push origin staging/v1.0.0")&.first
  end

  def test_denies_when_the_recorded_pass_is_under_the_wrong_profile
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")
    record_pass(profile: "production")

    decision, reason = decision("git push origin staging/v1.0.0")
    assert_equal "deny", decision
    assert_match(/'staging' profile/, reason)
  end

  def test_recorded_override_suppresses_the_denial
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")
    ChangeOverrideStore.new(head_sha, profile: "staging").record(reason: "urgent", recorded_by: "cf")

    assert_nil decision("git push origin staging/v1.0.0")&.first
  end

  def test_fails_open_when_repo_root_cannot_be_resolved
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")
    event = { "tool_name" => "Bash", "tool_input" => { "command" => "git push origin staging/v1.0.0" } }
    io = StringIO.new
    StubTagGuard.new(event, root: nil).emit(io)
    assert_empty io.string
  end

  def test_fails_open_when_there_is_no_change_md
    git("tag", "staging/v1.0.0")
    assert_nil decision("git push origin staging/v1.0.0")&.first
  end

  def test_fails_open_when_the_pushed_ref_does_not_resolve_as_a_tag
    write_change_md(BASIC_POLICY)
    assert_nil decision("git push origin main")&.first
  end

  def test_unprotected_tag_pushes_freely
    write_change_md(BASIC_POLICY)
    git("tag", "production/v1.0.0")

    assert_nil decision("git push origin production/v1.0.0")&.first
  end

  def test_gh_release_create_is_gated_the_same_way
    write_change_md(BASIC_POLICY)
    decision, = decision("gh release create staging/v1.0.0")
    assert_equal "deny", decision
  end

  def test_a_push_beside_a_release_is_checked_too
    write_change_md(BASIC_POLICY)
    git("branch", "feat")
    git("tag", "staging/v1.0.0")
    verdict, reason = decision("git push origin staging/v1.0.0 && gh release create nightly")
    assert_equal "deny", verdict
    assert_match(%r{publishing tag 'staging/v1.0.0'}, reason)
    assert_nil decision("git push origin feat && gh release create nightly")
  end

  ANCESTOR_POLICY = <<~YAML
    change_policy:
      promotion:
        tag:production/v*: { require_change_pass: true, require_trunk_ancestor: main }
  YAML

  def test_denies_a_tag_on_a_commit_not_descended_from_the_required_branch
    write_change_md(ANCESTOR_POLICY)
    git("checkout", "-q", "-b", "feature")
    write_file("app.txt", "two")
    git("commit", "-q", "-am", "unmerged change")
    record_pass(sha: head_sha)
    git("tag", "production/v1.0.0")

    decision, reason = decision("git push origin production/v1.0.0")
    assert_equal "deny", decision
    assert_match(/not an ancestor of 'main'/, reason)
  end

  def test_allows_a_tag_on_a_commit_that_is_a_trunk_ancestor
    write_change_md(ANCESTOR_POLICY)
    record_pass(sha: head_sha)
    git("tag", "production/v1.0.0")

    assert_nil decision("git push origin production/v1.0.0")&.first
  end

  PRIOR_TAG_POLICY = <<~YAML
    change_policy:
      promotion:
        tag:production/v*: { require_change_pass: true, require_prior_tag: "staging/v*" }
  YAML

  def test_denies_a_production_tag_with_no_matching_prior_staging_tag
    write_change_md(PRIOR_TAG_POLICY)
    record_pass(sha: head_sha)
    git("tag", "production/v1.0.0")

    decision, reason = decision("git push origin production/v1.0.0")
    assert_equal "deny", decision
    assert_match(/no tag matching 'staging\/v\*'/, reason)
  end

  def test_allows_a_production_tag_once_a_matching_prior_tag_is_present
    write_change_md(PRIOR_TAG_POLICY)
    record_pass(sha: head_sha)
    git("tag", "staging/v1.0.0")
    git("tag", "production/v1.0.0")

    assert_nil decision("git push origin production/v1.0.0")&.first
  end

  def test_escape_hatch_suppresses_the_guard
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")
    ENV["CF_ALLOW_UNGATED_MERGE"] = "1"

    assert_nil decision("git push origin staging/v1.0.0")&.first
  end

  def test_a_quoted_mention_of_git_push_tags_inside_a_pr_body_does_not_trip_it
    write_change_md(BASIC_POLICY)
    command = 'gh pr edit 5 --body "remember to run git push --tags later"'
    assert_nil decision(command)&.first
  end

  def test_promotion_scope_never_relaxes_a_tag_rule
    write_change_md("change_policy:\n  gate:\n    require_on: promotion\n" \
                    "  promotion:\n    tag:staging/v*: { require_change_pass: true, profile: staging }\n")
    git("tag", "staging/v1.0.0")

    decision, = decision("git push origin staging/v1.0.0")
    assert_equal "deny", decision
  end

  # --- base-branch policy read (#553) --------------------------------------

  def stubbed_decision(command, base_policy:)
    event = { "tool_name" => "Bash", "tool_input" => { "command" => command } }
    io = StringIO.new
    StubTagGuard.new(event, root: @repo, base_policy: base_policy).emit(io)
    return nil if io.string.empty?

    JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecision")
  end

  def test_tag_push_is_gated_by_the_trunk_policy_even_when_the_pr_loosened_its_own
    # Working tree's own CHANGE.md declares nothing (a PR that removed its
    # tag rule entirely); the base/trunk still requires the gate, unsatisfied.
    File.write(File.join(@repo, "CHANGE.md"), "---\nchange_policy: {}\n---\n\nbody\n")
    git("tag", "staging/v1.0.0")
    base = ChangePolicy.new(
      { "promotion" => { "tag:staging/v*" => { "require_change_pass" => true, "profile" => "staging" } } }, "base"
    )

    assert_equal "deny", stubbed_decision("git push origin staging/v1.0.0", base_policy: base)
  end

  def test_unreadable_trunk_policy_denies_when_a_working_tree_change_md_exists
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")

    assert_equal "deny", stubbed_decision("git push origin staging/v1.0.0", base_policy: :unreadable)
  end

  def test_unreadable_trunk_policy_allows_when_the_repo_is_otherwise_ungoverned
    File.write(File.join(@repo, "CHANGE.md"), "---\nchange_policy: {}\n---\n\nbody\n")
    FileUtils.rm_f(File.join(@repo, "CHANGE.md"))
    git("tag", "staging/v1.0.0")

    assert_nil stubbed_decision("git push origin staging/v1.0.0", base_policy: :unreadable)
  end

  # The default branch's own CHANGE.md is too large (or does not parse), and the
  # checkout's copy is deleted: the repo is still governed.
  def test_a_broken_default_branch_change_md_denies_with_the_local_file_deleted
    oversized = "---\nchange_policy: {}\n---\n#{'x' * ChangeFrontmatter::MAX_BYTES}\n"
    unparseable = "---\nchange_policy:\n  since: 2026-01-01\n---\n\nbody\n"
    syntax_error = "---\nchange_policy: [ x\n---\n\nbody\n"
    # The merge path reads the last one as an empty policy: no approver is
    # listed, so the repair cannot be tapped through (RELEASING.md, Recovery).
    assert_empty ChangePolicy.for_pr_base(Struct.new(:change_md).new(syntax_error), "main").approvers
    [ oversized, unparseable, syntax_error ].each_with_index do |text, index|
      File.write(File.join(@repo, "CHANGE.md"), text)
      git("add", "CHANGE.md")
      git("commit", "-q", "-m", "broken #{index}")
      git("push", "-q", "origin", "HEAD:main")
      git("tag", "staging/v1.0.#{index}")
      FileUtils.rm_f(File.join(@repo, "CHANGE.md"))
      verdict, reason = decision("git push origin staging/v1.0.#{index}")
      assert_equal "deny", verdict
      assert_match(/a human merges the PR that repairs it on GitHub.*CF_ALLOW_UNGATED_MERGE=1/, reason)
    end
  end

  def test_a_default_branch_without_change_md_stays_free_with_no_local_file
    FileUtils.rm_f(File.join(@repo, "CHANGE.md"))
    git("rm", "-q", "--cached", "--ignore-unmatch", "CHANGE.md")
    git("commit", "-q", "--allow-empty", "-m", "ungoverned")
    git("push", "-q", "origin", "HEAD:main")
    git("tag", "staging/v1.0.0")
    assert_nil stubbed_decision("git push origin staging/v1.0.0", base_policy: :same_as_root)
  end

  # Unscoped, a pass for one app would satisfy a rule that needs them all.
  def test_an_oversized_working_change_md_denies_instead_of_dropping_the_app_scope
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")
    record_pass(profile: "staging")
    assert_nil stubbed_decision("git push origin staging/v1.0.0", base_policy: :same_as_root)
    File.write(File.join(@repo, "CHANGE.md"), "x" * (ChangeFrontmatter::MAX_BYTES + 1))
    assert_equal "deny", stubbed_decision("git push origin staging/v1.0.0", base_policy: :same_as_root)
  end

  # --- the time budget -------------------------------------------------------

  def forked_reason(command, **)
    io = StringIO.new
    ForkedTagGuard.new({ "tool_name" => "Bash", "tool_input" => { "command" => command } }, root: @repo, **).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  def test_the_budgeted_child_returns_the_same_verdicts
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")
    assert_match(/no passing the 'staging' profile cf:change run/, forked_reason("git push origin staging/v1.0.0"))
    record_pass(profile: "staging")
    assert_nil forked_reason("git push origin staging/v1.0.0")
  end

  def test_a_check_that_outlives_the_budget_is_killed_and_denied
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    reason = forked_reason("git push origin v1", seconds: 0.5, check: -> { system("sleep", "30") && nil })
    assert_match(/did not finish within its time budget.*fails closed/, reason)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 10
  end

  def test_a_check_that_dies_without_an_answer_is_denied
    assert_match(/ended without an answer/, forked_reason("git push origin v1", check: -> { Process.kill("KILL", Process.pid) }))
  end

  def test_a_tag_off_the_trunk_is_denied_before_its_files_are_read
    write_change_md(ANCESTOR_POLICY)
    git("checkout", "-q", "-b", "side")
    git("commit", "-q", "--allow-empty", "-m", "side")
    git("tag", "production/v1.0.0")
    assert_match(/is not an ancestor of 'main'/, decision("git push origin production/v1.0.0").last)
  end

  def test_a_wildcard_push_is_checked_and_one_that_cannot_be_expanded_is_denied
    git("tag", "staging/v1.0.0")
    assert_nil decision("git push origin \"refs/tags/$X*\"")
    assert_nil decision("git tag v9 && git push origin v9")
    write_change_md(BASIC_POLICY)
    assert_match(/Create the tag in a separate command first/, decision("git tag v9 && git push origin v9").last)
    assert_match(/no passing/, decision("git push origin 'refs/tags/*'").last)
    assert_match(/cannot be expanded/, decision("git push origin \"refs/tags/$X*\"").last)
    assert_nil decision("git push")
    git("config", "remote.origin.push", "refs/tags/*")
    assert_equal "deny", decision("git push").first
  end

  def test_trunk_without_a_change_md_at_all_pushes_tags_freely
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")

    assert_nil stubbed_decision("git push origin staging/v1.0.0", base_policy: nil)
  end

  def test_trunk_and_ancestor_rule_come_from_the_base_not_the_working_tree
    write_change_md(ANCESTOR_POLICY)
    git("tag", "production/v1.0.0")
    record_pass
    # Base requires an ancestor of main; the tagged commit is on main, so it
    # allows. A working-tree CHANGE.md redirecting the trunk and dropping the
    # ancestor rule must not change that, and must not make a non-ancestor pass.
    File.write(File.join(@repo, "CHANGE.md"),
               "---\nchange_policy:\n  gate: { trunk: other }\n  promotion: {}\n---\n\nbody\n")
    assert_nil stubbed_decision("git push origin production/v1.0.0", base_policy: :same_as_root)

    git("checkout", "-q", "-b", "feature")
    write_file("f.txt", "x")
    git("add", "f.txt")
    git("commit", "-q", "-m", "off trunk")
    git("tag", "production/v2.0.0")
    record_pass
    assert_equal "deny", stubbed_decision("git push origin production/v2.0.0", base_policy: :same_as_root)
  end

  def test_default_branch_is_asked_of_the_destination_repository
    guard = ChangeTagGuard.new({})
    assert_equal "main", guard.send(:default_branch, ChangePolicy::Source.for_destination(@repo, "origin"))
  end

  def test_unreadable_trunk_policy_still_allows_a_push_that_publishes_no_tag
    write_change_md(BASIC_POLICY)

    assert_nil stubbed_decision("git push origin feature", base_policy: :unreadable)
  end

  def test_a_failed_fetch_reads_as_unreadable_even_with_a_cached_trunk
    git("fetch", "-q", "origin")
    git("remote", "set-url", "origin", File.join(@repo, "no-such-remote"))
    guard = ChangeTagGuard.new({})
    source = ChangePolicy::Source.for_destination(@repo, "origin")
    assert_equal :unreadable, guard.send(:base_policy, source, "main")
  end
  def test_a_remote_with_a_separate_pushurl_resolves_to_the_push_repository
    push = Dir.mktmpdir
    GitFixture.git_init(push, "--bare", "-b", "main")
    git("remote", "set-url", "--push", "origin", push)
    source = ChangePolicy::Source.for_destination(@repo, "origin")
    assert_equal push, source.remote
  ensure
    FileUtils.remove_entry(push)
  end

  def test_release_without_repo_is_denied_when_gh_default_differs_from_push_remote
    write_change_md(BASIC_POLICY)
    git("remote", "add", "upstream", @origin)
    git("config", "remote.upstream.gh-resolved", "base")

    assert_equal "deny", stubbed_decision("gh release create staging/v1.0.0", base_policy: nil)
  end

  def test_release_without_repo_follows_the_push_remote_when_gh_default_matches
    write_change_md(BASIC_POLICY)
    git("config", "remote.origin.gh-resolved", "base")

    assert_nil stubbed_decision("gh release create staging/v1.0.0", base_policy: nil)
  end
  def test_release_without_repo_is_denied_when_the_push_remote_has_a_separate_pushurl
    write_change_md(BASIC_POLICY)
    push = Dir.mktmpdir
    git("remote", "set-url", "--push", "origin", push)

    assert_equal "deny", stubbed_decision("gh release create staging/v1.0.0", base_policy: nil)
  ensure
    FileUtils.remove_entry(push)
  end

  def test_a_remote_with_several_push_urls_fails_closed
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")
    a = Dir.mktmpdir
    b = Dir.mktmpdir
    git("remote", "set-url", "--add", "--push", "origin", a)
    git("remote", "set-url", "--add", "--push", "origin", b)

    assert_nil ChangePolicy::Source.for_destination(@repo, "origin")
    assert_equal "deny", decision("git push origin staging/v1.0.0")&.first
  ensure
    [ a, b ].compact.each { |d| FileUtils.remove_entry(d) }
  end
  PUSH_DESTINATIONS = {
    "git push -o x upstream staging/v1" => "upstream",
    "git push -o origin upstream staging/v1" => "upstream",
    "git push --push-option=x upstream staging/v1" => "upstream",
    "git push --repo upstream --tags" => "upstream",
    "git push --repo=upstream --tags" => "upstream",
    "git push --force-with-lease=main:abc upstream staging/v1" => "upstream",
    "git push --frobnicate origin staging/v1" => :ambiguous,
    "git push upstream staging/v1" => "upstream",
    "git push upstream -o x staging/v1" => "upstream",
    "git push --tags" => nil
  }.freeze

  def test_push_destination_table
    PUSH_DESTINATIONS.each do |cmd, expected|
      guard = ChangeTagGuard.new({ "tool_name" => "Bash", "tool_input" => { "command" => cmd } })
      actual = guard.send(:push_destination)
      expected.nil? ? assert_nil(actual, cmd) : assert_equal(expected, actual, cmd)
    end
  end

  def test_unknown_push_option_before_the_remote_is_denied_when_governed
    write_change_md(BASIC_POLICY)
    git("tag", "staging/v1.0.0")
    event = { "tool_name" => "Bash", "tool_input" => { "command" => "git push --frobnicate origin staging/v1.0.0" } }
    io = StringIO.new
    StubTagGuard.new(event, root: @repo, base_policy: nil).emit(io)
    out = JSON.parse(io.string)
    assert_equal "deny", out.dig("hookSpecificOutput", "permissionDecision")
    assert_match(/Put the remote first/, out.dig("hookSpecificOutput", "permissionDecisionReason"))
  end
end
