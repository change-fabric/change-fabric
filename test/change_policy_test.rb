# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require_relative "../scripts/change_policy"

class ChangePolicyTest < Minitest::Test
  def policy(front)
    Dir.mktmpdir do |root|
      File.write(File.join(root, "CHANGE.md"), "---\n#{front}---\n\nbody\n")
      yield ChangePolicy.for_repo(root)
    end
  end

  FP_A = "sha256:#{'a' * 64}"
  FP_B = "sha256:#{'b' * 64}"

  def approver(id, rp_id, fingerprint) = { "id" => id, "rp_id" => rp_id, "receipt_key_fingerprint" => fingerprint }

  def two_approvers = [ approver("alice", "a.example.com", FP_A), approver("bob", "b.example.com", FP_B) ]

  def test_approvers_normalize_to_approver_values
    policy = ChangePolicy.new({ "approvers" => two_approvers }, nil)
    assert_equal [ ChangePolicy::Approver.new(id: "alice", rp_id: "a.example.com", receipt_key_fingerprint: FP_A),
                   ChangePolicy::Approver.new(id: "bob", rp_id: "b.example.com", receipt_key_fingerprint: FP_B) ], policy.approvers
    assert_empty ChangeSchema.approval_proof_errors({ "require_approval_proof" => "passkey", "approvers" => two_approvers })
  end

  def test_legacy_pins_are_one_default_approver
    policy = ChangePolicy.new({ "approval_pins" => { "rp_id" => "a.example.com", "receipt_key_fingerprint" => FP_A } }, nil)
    assert_equal [ ChangePolicy::Approver.new(id: "default", rp_id: "a.example.com", receipt_key_fingerprint: FP_A) ], policy.approvers
    assert_equal "a.example.com", policy.approval_pins["rp_id"]
  end

  def test_neither_key_means_no_approvers
    policy = ChangePolicy.new({}, nil)
    assert_empty policy.approvers
    assert_nil policy.approval_pins
  end

  def test_an_approvers_only_policy_never_reads_as_unpinned
    policy = ChangePolicy.new({ "approvers" => two_approvers }, nil)
    assert_raises(ChangePolicy::ApproversRequireMultiPin) { policy.approval_pins }
  end

  def test_both_keys_are_a_schema_error_and_every_read_raises
    raw = { "approvers" => two_approvers, "approval_pins" => { "rp_id" => "a.example.com", "receipt_key_fingerprint" => FP_A } }
    assert_includes ChangeSchema.approval_proof_errors(raw), "change_policy: approvers and approval_pins are mutually exclusive"
    policy = ChangePolicy.new(raw, nil)
    assert_includes policy.gate_errors, "change_policy: approvers and approval_pins are mutually exclusive"
    assert_raises(ChangePolicy::InvalidApprovers) { policy.approvers }
    assert_raises(ChangePolicy::InvalidApprovers) { policy.approval_pins }
  end

  def test_approvers_shape_errors_are_distinct
    errors = ->(list) { ChangeSchema.approvers_errors(list) }
    assert_equal [ "change_policy.approvers must be a non-empty list" ], errors.call([])
    assert_equal [ "change_policy.approvers must be a non-empty list" ], errors.call("x")
    assert_equal [ "change_policy.approvers[0] must be a mapping" ], errors.call([ "x" ])
    assert_equal [ "change_policy.approvers[0] must have exactly the keys id, rp_id, receipt_key_fingerprint" ],
                 errors.call([ approver("a", "a.example.com", FP_A).merge("extra" => 1) ])
    assert_equal [ "change_policy.approvers[0] must have exactly the keys id, rp_id, receipt_key_fingerprint" ],
                 errors.call([ approver("a", "a.example.com", FP_A).except("id") ])
    assert_equal [ "change_policy.approvers[0].id must be a lowercase slug of up to 32 characters" ],
                 errors.call([ approver("Alice", "a.example.com", FP_A) ])
    assert_equal [ "change_policy.approvers[0].id must be a lowercase slug of up to 32 characters" ],
                 errors.call([ approver("a" * 33, "a.example.com", FP_A) ])
    [ "A_B", ".", "a..b", ".a", "a." ].each do |rp|
      assert_equal [ "change_policy.approvers[0].rp_id must be a host name" ], errors.call([ approver("a", rp, FP_A) ]), rp
    end
    assert_equal [ "change_policy.approvers[0].receipt_key_fingerprint must be sha256:<64 hex>" ],
                 errors.call([ approver("a", "a.example.com", "md5:x") ])
  end

  def test_the_legacy_id_is_reserved
    list = [ approver("default", "a.example.com", FP_A) ]
    assert_equal [ "change_policy.approvers[0].id must not be default, which names an approval_pins console" ], ChangeSchema.approvers_errors(list)
    assert_raises(ChangePolicy::InvalidApprovers) { ChangePolicy.new({ "approvers" => list }, nil).approvers }
  end

  def test_approvers_fields_are_unique
    errors = ->(list) { ChangeSchema.approvers_errors(list) }
    assert_equal [ "change_policy.approvers[].id must be unique (repeated: a)" ],
                 errors.call([ approver("a", "a.example.com", FP_A), approver("a", "b.example.com", FP_B) ])
    assert_equal [ "change_policy.approvers[].rp_id must be unique (repeated: a.example.com)" ],
                 errors.call([ approver("a", "a.example.com", FP_A), approver("b", "a.example.com", FP_B) ])
    assert_equal [ "change_policy.approvers[].receipt_key_fingerprint must be unique (repeated: #{FP_A})" ],
                 errors.call([ approver("a", "a.example.com", FP_A), approver("b", "b.example.com", FP_A) ])
  end

  def test_approvers_require_passkey
    message = "change_policy.approvers requires require_approval_proof: passkey"
    [ {}, { "require_approval_proof" => "local" }, { "require_approval_proof" => "remote" } ].each do |level|
      assert_equal [ message ], ChangeSchema.approval_proof_errors(level.merge("approvers" => two_approvers))
    end
  end

  def test_a_malformed_approvers_list_raises_rather_than_reading_as_empty
    policy = ChangePolicy.new({ "approvers" => [] }, nil)
    assert_raises(ChangePolicy::InvalidApprovers) { policy.approvers }
    assert_includes policy.gate_errors, "change_policy.approvers must be a non-empty list"
  end

  def test_approvers_load_from_change_md
    front = <<~YAML
      change_policy:
        require_approval_proof: passkey
        approvers:
          - { id: alice, rp_id: a.example.com, receipt_key_fingerprint: "#{FP_A}" }
    YAML
    policy(front) do |p|
      assert_equal [ "alice" ], p.approvers.map(&:id)
      assert_empty p.gate_errors
    end
  end

  def test_absent_change_md_is_ungoverned
    Dir.mktmpdir { |root| assert_nil ChangePolicy.for_repo(root) }
  end

  def test_promotion_branches_are_protected
    front = <<~YAML
      change_policy:
        promotion:
          staging: { require_change_pass: true }
          production: { require_change_pass: false }
    YAML
    policy(front) do |p|
      assert p.protects?("staging")
      assert p.protects?("production")
      refute p.protects?("development")
      assert p.require_change_pass?("staging")
      refute p.require_change_pass?("production")
    end
  end

  def test_admin_bypass_defaults_to_forbidden
    policy("change_policy:\n  protected_branches: [production]\n") do |p|
      refute p.admin_bypass_allowed?
    end
  end

  def test_admin_bypass_allowed_still_requires_change_pass_by_default
    front = <<~YAML
      change_policy:
        admin_bypass:
          allowed: true
    YAML
    policy(front) do |p|
      assert p.admin_bypass_allowed?
      assert p.admin_bypass_requires_change_pass?
    end
  end

  def test_profile_for_reads_the_promotion_rules_profile
    front = <<~YAML
      change_policy:
        promotion:
          staging: { require_change_pass: true, profile: staging }
          production: { require_change_pass: true }
    YAML
    policy(front) do |p|
      assert_equal "staging", p.profile_for("staging")
      assert_nil p.profile_for("production")
      assert_nil p.profile_for("development")
    end
  end

  def test_malformed_frontmatter_falls_back_to_default_protection
    Dir.mktmpdir do |root|
      File.write(File.join(root, "CHANGE.md"), "no frontmatter here\n")
      p = ChangePolicy.for_repo(root)
      assert p.protects?("staging")
      assert p.protects?("production")
      refute p.admin_bypass_allowed?
    end
  end

  def test_apps_for_defaults_to_nil
    front = <<~YAML
      change_policy:
        promotion:
          production: { require_change_pass: true }
    YAML
    policy(front) { |p| assert_nil p.apps_for("production") }
  end

  def test_apps_for_returns_the_explicit_list
    front = <<~YAML
      change_policy:
        promotion:
          production: { require_change_pass: true, apps: [portal] }
    YAML
    policy(front) { |p| assert_equal %w[portal], p.apps_for("production") }
  end

  def test_apps_for_treats_an_empty_list_as_every_app
    front = <<~YAML
      change_policy:
        promotion:
          production: { require_change_pass: true, apps: [] }
    YAML
    policy(front) { |p| assert_nil p.apps_for("production") }
  end

  # --- trunk + tag releases (0.9.0): prefix splitting -------------

  def test_tag_prefixed_promotion_keys_split_into_tag_promotion
    front = <<~YAML
      change_policy:
        promotion:
          main: { require_change_pass: true }
          tag:staging/v*: { require_change_pass: true, profile: staging }
    YAML
    policy(front) do |p|
      assert_equal %w[main], p.branch_promotion.keys
      assert_equal %w[staging/v*], p.tag_promotion.keys
      assert_equal "staging", p.profile_for_rule(p.tag_promotion["staging/v*"])
    end
  end

  def test_branch_prefix_is_a_synonym_for_an_unprefixed_key
    front = <<~YAML
      change_policy:
        promotion:
          branch:main: { require_change_pass: true }
    YAML
    policy(front) do |p|
      assert p.protects?("main")
      assert_equal %w[main], p.branch_promotion.keys
    end
  end

  def test_a_tag_key_never_protects_a_branch_of_the_same_shaped_name
    front = <<~YAML
      change_policy:
        promotion:
          main: { require_change_pass: true }
          tag:staging/v*: { require_change_pass: true }
    YAML
    policy(front) do |p|
      refute p.protects?("staging/v*")
      refute p.protects?("staging")
      assert p.protects_tag?("staging/v1.4.0")
    end
  end

  def test_protected_tag_patterns_from_promotion_and_protected_refs
    front = <<~YAML
      change_policy:
        protected_refs:
          - main
          - "tag:production/v*"
        promotion:
          tag:staging/v*: { require_change_pass: true }
    YAML
    policy(front) do |p|
      assert_equal %w[staging/v* production/v*], p.protected_tag_patterns
      assert p.protects?("main")
    end
  end

  def test_tag_rules_for_matches_fnmatch_semantics
    front = <<~YAML
      change_policy:
        promotion:
          tag:staging/v*: { environment: staging }
          tag:v*-staging: { environment: legacy-staging }
          tag:release/staging/*: { environment: release-staging }
          tag:**/*: { environment: catch-all }
    YAML
    policy(front) do |p|
      assert_equal %w[staging/v* **/*], p.tag_rules_for("staging/v1.4.0").map(&:first)
      assert_equal %w[v*-staging **/*], p.tag_rules_for("v1.4.0-staging").map(&:first)
      assert_equal %w[release/staging/* **/*], p.tag_rules_for("release/staging/v1").map(&:first)
      refute_includes p.tag_rules_for("staging/hotfix/v1.4.0").map(&:first), "staging/v*"
    end
  end

  def test_overlapping_tag_rules_are_all_returned_and_all_required
    front = <<~YAML
      change_policy:
        promotion:
          tag:staging/v*: { profile: staging }
          tag:staging/v1.*: { review_required: true }
    YAML
    policy(front) do |p|
      matched = p.tag_rules_for("staging/v1.4.0").map(&:first)
      assert_equal %w[staging/v* staging/v1.*], matched
    end
  end

  def test_no_tag_rules_means_no_tag_gating
    front = <<~YAML
      change_policy:
        promotion:
          staging: { require_change_pass: true }
    YAML
    policy(front) do |p|
      assert_empty p.protected_tag_patterns
      refute p.protects_tag?("staging/v1.4.0")
    end
  end

  def test_default_protected_applies_only_to_the_branch_set
    front = <<~YAML
      change_policy:
        promotion:
          main: { require_change_pass: true }
          tag:staging/v*: { require_change_pass: true }
          tag:production/v*: { require_change_pass: true }
    YAML
    policy(front) do |p|
      assert_equal %w[main], p.protected_branches
      refute p.protects?("staging")
      refute p.protects?("production")
    end
  end

  def test_default_protected_still_falls_back_when_the_branch_set_is_truly_empty
    front = <<~YAML
      change_policy:
        promotion:
          tag:staging/v*: { require_change_pass: true }
    YAML
    policy(front) do |p|
      assert_equal ChangePolicy::DEFAULT_PROTECTED, p.protected_branches
    end
  end

  def test_gate_require_on_defaults_to_every_merge
    policy("change_policy:\n  protected_branches: [main]\n") do |p|
      assert_equal "every_merge", p.gate_require_on
      assert_equal "main", p.trunk_branch
      assert p.gate_required_for_pr_merge?("main")
      assert_empty p.gate_errors
    end
  end

  def test_promotion_scope_exempts_only_trunk
    front = "change_policy:\n  gate:\n    require_on: promotion\n    trunk: develop\n"
    policy(front) do |p|
      refute p.gate_required_for_pr_merge?("develop")
      assert p.gate_required_for_pr_merge?("main")
      assert p.gate_required_for_pr_merge?("production")
    end
  end

  def test_bad_gate_scope_is_a_named_error_and_falls_back
    policy("change_policy:\n  gate:\n    require_on: sometimes\n") do |p|
      assert_equal "every_merge", p.gate_require_on
      assert_match(/change_policy\.gate\.require_on must be one of every_merge, promotion/, p.gate_errors.join)
    end
  end

  def test_malformed_gate_block_falls_back_to_conservative_defaults
    [ "promotion", "[promotion]" ].each do |gate|
      policy("change_policy:\n  gate: #{gate}\n  promotion:\n    production: { require_change_pass: true }\n") do |p|
        assert_equal "every_merge", p.gate_require_on, gate
        assert_equal "main", p.trunk_branch, gate
        assert p.gate_required_for_pr_merge?("production"), gate
        assert p.require_change_pass?("production"), gate
      end
    end
  end

  # --- for_ref (#553: every gating decision must read CHANGE.md from a base
  # ref, never the working tree) -------------------------------------------

  def git(repo, *args)
    out, status = Open3.capture2e("git", "-C", repo, *args)
    raise "git #{args.join(' ')} failed: #{out}" unless status.success?

    out
  end

  def ref_repo
    Dir.mktmpdir do |root|
      git(root, "init", "-q")
      git(root, "config", "user.email", "t@t.test")
      git(root, "config", "user.name", "t")
      yield root
    end
  end

  def commit_change_md(root, front)
    File.write(File.join(root, "CHANGE.md"), "---\n#{front}---\n\nbody\n")
    git(root, "add", "CHANGE.md")
    git(root, "commit", "-q", "-m", "change.md")
  end

  def test_for_ref_reads_the_policy_as_it_stood_at_that_ref
    ref_repo do |root|
      commit_change_md(root, "change_policy:\n  promotion:\n    staging: { require_change_pass: true }\n")
      base_sha = git(root, "rev-parse", "HEAD").strip

      # The working tree then "weakens" its own policy, same file, uncommitted.
      File.write(File.join(root, "CHANGE.md"), "---\nchange_policy:\n  promotion: {}\n---\n\nbody\n")

      policy = ChangePolicy.for_ref(root, base_sha)
      refute_nil policy
      assert policy.protects?("staging")
      assert policy.require_change_pass?("staging")
    end
  end

  def test_for_ref_returns_nil_when_the_ref_has_no_change_md_at_all
    ref_repo do |root|
      File.write(File.join(root, "README.md"), "hi\n")
      git(root, "add", "README.md")
      git(root, "commit", "-q", "-m", "no change.md")
      sha = git(root, "rev-parse", "HEAD").strip

      assert_nil ChangePolicy.for_ref(root, sha)
    end
  end

  def test_for_ref_raises_unreadable_for_an_unresolvable_ref
    ref_repo do |root|
      commit_change_md(root, "change_policy:\n  promotion:\n    staging: { require_change_pass: true }\n")

      assert_raises(ChangePolicy::Unreadable) { ChangePolicy.for_ref(root, "origin/no-such-branch") }
    end
  end

  def test_for_ref_raises_unreadable_when_git_cannot_run_at_all
    Dir.mktmpdir do |not_a_repo|
      assert_raises(ChangePolicy::Unreadable) { ChangePolicy.for_ref(not_a_repo, "HEAD") }
    end
  end

  def test_for_ref_raises_unreadable_when_safe_load_rejects_the_yaml
    ref_repo do |root|
      commit_change_md(root, "date: 2026-11-19\nchange_policy:\n  promotion:\n    staging: { require_change_pass: true }\n")

      assert_raises(ChangePolicy::Unreadable) { ChangePolicy.for_ref(root, "HEAD") }
    end
  end
  def test_for_ref_returns_nil_when_change_md_exists_only_in_the_working_tree
    ref_repo do |root|
      File.write(File.join(root, "README.md"), "hi\n")
      git(root, "add", "README.md")
      git(root, "commit", "-q", "-m", "ungoverned base")
      # An adoption PR: CHANGE.md on disk, absent from the base commit.
      File.write(File.join(root, "CHANGE.md"), "---\nchange_policy: {}\n---\n")

      assert_nil ChangePolicy.for_ref(root, "HEAD")
    end
  end

  def test_source_fetch_reads_a_branch_a_single_branch_clone_does_not_track
    ref_repo do |upstream|
      commit_change_md(upstream, "change_policy: {}\n")
      git(upstream, "branch", "-M", "main")
      git(upstream, "checkout", "-q", "-b", "staging")
      commit_change_md(upstream, "change_policy:\n  promotion:\n    staging: { require_change_pass: true }\n")
      git(upstream, "checkout", "-q", "main")
      Dir.mktmpdir do |dir|
        clone = File.join(dir, "clone")
        git(dir, "clone", "-q", "--single-branch", "--branch", "main", upstream, clone)

        source = ChangePolicy::Source.for_destination(clone, "origin")
        refute_nil source.fetch("staging")
        assert source.policy("staging").require_change_pass?("staging")
      end
    end
  end
end
