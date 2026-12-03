# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "yaml"
require_relative "../scripts/change_config"

class ChangeConfigTest < Minitest::Test
  # Writes a CHANGE.md whose frontmatter carries the given change_config hash
  # (dumped as YAML) plus a prose body, then loads it. YAML.dump emits the
  # leading `---`, so appending the closing fence yields valid frontmatter.
  def with_config(config, profile = nil, overrides = {})
    Dir.mktmpdir do |root|
      path = File.join(root, "CHANGE.md")
      File.write(path, "#{YAML.dump("change_config" => config)}---\n\nbody\n")
      yield ChangeConfig.load(path, profile: profile, overrides: overrides), root
    end
  end

  def with_frontmatter(front)
    Dir.mktmpdir do |root|
      path = File.join(root, "CHANGE.md")
      File.write(path, "#{YAML.dump(front)}---\n\nbody\n")
      yield ChangeConfig.load(path), root
    end
  end

  # Temporarily overrides ChangeSchema::VERSION, so a test can exercise a
  # specific stable/pre-release combination regardless of what the toolkit's
  # own installed version currently is.
  def with_schema_version(version)
    original = ChangeSchema::VERSION
    ChangeSchema.send(:remove_const, :VERSION)
    ChangeSchema.const_set(:VERSION, version)
    yield
  ensure
    ChangeSchema.send(:remove_const, :VERSION)
    ChangeSchema.const_set(:VERSION, original)
  end

  # --- the resolved-config digest -----------------------------------------------

  # The digest is what the run manifest records, so it has to depend on the
  # values a run resolved and nothing else. Re-ordering CHANGE.md's keys is not
  # a config change.
  def test_the_digest_ignores_key_order
    a = { "project" => "app", "lanes" => { "k6" => { "enabled" => true }, "zap" => { "enabled" => false } } }
    b = { "lanes" => { "zap" => { "enabled" => false }, "k6" => { "enabled" => true } }, "project" => "app" }
    with_config(a) do |first, _root|
      with_config(b) { |second, _root2| assert_equal first.digest, second.digest }
    end
  end

  def test_the_digest_moves_when_a_value_moves
    a = { "project" => "app", "lanes" => { "k6" => { "enabled" => true } } }
    b = { "project" => "app", "lanes" => { "k6" => { "enabled" => true, "retries" => 1 } } }
    with_config(a) do |first, _root|
      with_config(b) { |second, _root2| refute_equal first.digest, second.digest }
    end
  end

  # A profile is part of what a run resolved, so two profiles of one file must
  # not hash alike: that is exactly the silent mismatch the manifest exists to
  # make visible.
  def test_the_digest_reflects_the_resolved_profile
    config = {
      "project" => "app", "lanes" => { "k6" => { "enabled" => true } },
      "profiles" => {
        "staging" => { "boot" => { "target_url" => "https://staging.example" } },
        "production" => { "boot" => { "target_url" => "https://prod.example" } }
      }
    }
    with_config(config, "staging") do |staging, _root|
      with_config(config, "production") { |production, _root2| refute_equal staging.digest, production.digest }
    end
  end

  def test_enabled_lanes_in_fixed_order_and_skips_disabled
    config = { "project" => "app", "lanes" => {
      "browserless" => { "enabled" => true },
      "k6" => { "enabled" => true },
      "zap" => { "enabled" => false }
    } }
    with_config(config) do |loaded, _root|
      assert_equal %w[k6 browserless], loaded.enabled_lanes
    end
  end

  def test_unknown_lane_is_rejected
    error = assert_raises(ChangeConfig::ConfigError) do
      with_config("lanes" => { "bogus" => { "enabled" => true } }) { |_c| }
    end
    assert_match(/unknown lane/, error.message)
  end

  def test_no_enabled_lanes_is_rejected
    assert_raises(ChangeConfig::ConfigError) do
      with_config("lanes" => { "k6" => { "enabled" => false } }) { |_c| }
    end
  end

  def test_repo_root_is_the_change_md_directory
    with_config("lanes" => { "k6" => {} }) do |config, root|
      assert_equal root, config.repo_root
    end
  end

  def test_boot_env_file_resolves_against_repo_root
    with_config("boot" => { "env_file" => ".env.local" }, "lanes" => { "k6" => {} }) do |config, root|
      assert_equal [ File.join(root, ".env.local") ], config.boot.env_files
    end
  end

  def test_boot_env_file_accepts_a_list_in_order
    with_config("boot" => { "env_file" => [ ".env", ".env.local" ] }, "lanes" => { "k6" => {} }) do |config, root|
      assert_equal [ File.join(root, ".env"), File.join(root, ".env.local") ], config.boot.env_files
    end
  end

  def test_boot_env_file_defaults_to_empty
    with_config("lanes" => { "k6" => {} }) { |config, _root| assert_empty config.boot.env_files }
  end

  def test_boot_env_and_timeout_are_read
    boot = { "env" => %w[DATABASE_URL APP_SECRET], "timeout_seconds" => 900 }
    with_config("boot" => boot, "lanes" => { "k6" => {} }) do |config, _root|
      assert_equal %w[DATABASE_URL APP_SECRET], config.boot.env_names
      assert_equal 900, config.boot.timeout_seconds
    end
  end

  def test_boot_env_rejects_a_bad_name
    error = assert_raises(ChangeConfig::ConfigError) do
      with_config("boot" => { "env" => [ "lower" ] }, "lanes" => { "k6" => {} }) { |_config, _root| nil }
    end
    assert_match(/boot\.env must be a list of variable names/, error.message)
  end

  def test_boot_env_rejects_a_reserved_name
    error = assert_raises(ChangeConfig::ConfigError) do
      with_config("boot" => { "env" => %w[PATH CF_CHANGE_RUN_ID] }, "lanes" => { "k6" => {} }) { |_config, _root| nil }
    end
    assert_match(/boot\.env may not declare PATH, CF_CHANGE_RUN_ID/, error.message)
  end

  def test_boot_timeout_must_be_a_positive_bounded_integer
    [ 0, 21_601, "60" ].each do |value|
      error = assert_raises(ChangeConfig::ConfigError) do
        with_config("boot" => { "timeout_seconds" => value }, "lanes" => { "k6" => {} }) { |_config, _root| nil }
      end
      assert_match(/boot\.timeout_seconds must be an integer from 1 to 21600/, error.message)
    end
  end

  def test_boot_step_starting_a_host_daemon_is_refused
    prev = ENV.delete("CF_ALLOW_HOSTDAEMON")
    error = assert_raises(ChangeConfig::ConfigError) do
      with_config("boot" => { "up" => "redis-server --daemonize yes" }, "lanes" => { "k6" => {} }) { |_config, _root| nil }
    end
    assert_match(/boot\.up starts a host daemon \(redis-server\); run it in a container/, error.message)
  ensure
    ENV["CF_ALLOW_HOSTDAEMON"] = prev if prev
  end

  def test_host_daemon_escape_hatch_allows_the_boot_step
    ENV["CF_ALLOW_HOSTDAEMON"] = "1"
    with_config("boot" => { "down" => "redis-server" }, "lanes" => { "k6" => {} }) do |config, _root|
      assert_equal "redis-server", config.boot.down
    end
  ensure
    ENV.delete("CF_ALLOW_HOSTDAEMON")
  end

  def test_lane_paths_resolve_against_repo_root
    with_config("lanes" => { "k6" => { "script" => "apps/load/smoke.js" } }) do |config, root|
      assert_equal File.join(root, "apps", "load", "smoke.js"), config.lane("k6").path("script")
    end
  end

  def test_missing_change_config_block_raises
    Dir.mktmpdir do |root|
      path = File.join(root, "CHANGE.md")
      File.write(path, "---\nchange_policy:\n  protected_branches: [production]\n---\n\nbody\n")
      error = assert_raises(ChangeConfig::ConfigError) { ChangeConfig.load(path) }
      assert_match(/no change_config/, error.message)
    end
  end

  # The dogfooding fix: an author who lands on a bare ConfigError has nowhere to
  # go. The message must name the template and spec so it is actionable.
  def test_missing_change_config_block_names_the_template_and_spec
    Dir.mktmpdir do |root|
      path = File.join(root, "CHANGE.md")
      File.write(path, "---\nchange_policy: {}\n---\n\nbody\n")
      error = assert_raises(ChangeConfig::ConfigError) { ChangeConfig.load(path) }
      assert_match(%r{CHANGE\.template\.md}, error.message)
      assert_match(%r{CHANGE-frontmatter-spec\.md}, error.message)
    end
  end

  # A pre-1.0 placeholder-era file (a separate .cf config, since consolidated
  # into CHANGE.md's own frontmatter) gets a migration hint, not a bare error.
  def test_placeholder_era_sibling_config_gets_a_migration_hint
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, ".cf"))
      File.write(File.join(root, ".cf", "change-fabric.yml"), "placeholder: true\n")
      path = File.join(root, "CHANGE.md")
      File.write(path, "---\nchange_policy: {}\n---\n\nbody\n")
      error = assert_raises(ChangeConfig::ConfigError) { ChangeConfig.load(path) }
      assert_match(/pre-1\.0 placeholder layout/, error.message)
    end
  end

  def test_placeholder_era_prose_reference_gets_a_migration_hint
    Dir.mktmpdir do |root|
      path = File.join(root, "CHANGE.md")
      File.write(path, "---\nchange_policy: {}\n---\n\nSee .cf/change-fabric.yml for config.\n")
      error = assert_raises(ChangeConfig::ConfigError) { ChangeConfig.load(path) }
      assert_match(/pre-1\.0 placeholder layout/, error.message)
    end
  end

  def test_missing_file_raises
    assert_raises(ChangeConfig::ConfigError) { ChangeConfig.load("/no/such/CHANGE.md") }
  end

  def test_doctor_summarizes_a_valid_config
    with_config("project" => "app", "lanes" => { "k6" => { "enabled" => true } }) do |_config, root|
      summary = ChangeConfig.doctor(File.join(root, "CHANGE.md"))
      assert_match(/project: app/, summary)
      assert_match(/enabled lanes: k6/, summary)
      assert_match(/no boot\.health\.url set/, summary)
    end
  end

  def test_doctor_raises_the_same_config_error_on_a_bad_file
    assert_raises(ChangeConfig::ConfigError) { ChangeConfig.doctor("/no/such/CHANGE.md") }
  end

  def test_profile_overrides_project_and_boot_and_lane_base_url
    config = {
      "project" => "app", "boot" => { "up" => "docker compose up -d", "target_url" => "http://app:3000" },
      "lanes" => { "k6" => { "enabled" => true, "base_url" => "http://app:3000" } },
      "profiles" => {
        "staging" => {
          "project" => "app-staging",
          "boot" => { "up" => "true", "down" => "true", "target_url" => "https://staging.app" },
          "lanes" => { "k6" => { "base_url" => "https://staging.app" } }
        }
      }
    }
    with_config(config, "staging") do |loaded, _root|
      assert_equal "app-staging", loaded.project
      assert_equal "true", loaded.boot.up
      assert_equal "https://staging.app", loaded.boot.target_url
      assert_equal "https://staging.app", loaded.lane("k6").base_url("fallback")
    end
  end

  def test_unselected_fields_inherit_from_the_base_config
    config = {
      "project" => "app",
      "lanes" => { "a11y" => { "enabled" => true, "routes" => [ "/login" ], "threshold" => "serious" } },
      "profiles" => { "staging" => { "project" => "app-staging" } }
    }
    with_config(config, "staging") do |loaded, _root|
      assert_equal [ "/login" ], loaded.lane("a11y")["routes"]
      assert_equal "serious", loaded.lane("a11y")["threshold"]
    end
  end

  def test_default_profile_is_used_when_none_is_passed
    config = {
      "project" => "app", "default_profile" => "staging",
      "lanes" => { "k6" => { "enabled" => true } },
      "profiles" => { "staging" => { "project" => "app-staging" } }
    }
    with_config(config) do |loaded, _root|
      assert_equal "app-staging", loaded.project
    end
  end

  def test_profiles_present_with_no_selection_and_no_default_raises
    config = {
      "project" => "app", "lanes" => { "k6" => { "enabled" => true } },
      "profiles" => { "staging" => { "project" => "app-staging" } }
    }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(config) { |_c| } }
    assert_match(/no profile was selected/, error.message)
  end

  def test_unknown_profile_name_raises
    config = {
      "project" => "app", "lanes" => { "k6" => { "enabled" => true } },
      "profiles" => { "staging" => { "project" => "app-staging" } }
    }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(config, "prod") { |_c| } }
    assert_match(/unknown profile 'prod'/, error.message)
  end

  def test_profile_lane_key_outside_the_allowed_set_is_rejected
    config = {
      "project" => "app", "lanes" => { "a11y" => { "enabled" => true, "routes" => [ "/" ] } },
      "profiles" => { "staging" => { "lanes" => { "a11y" => { "routes" => [ "/staging" ] } } } }
    }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(config, "staging") { |_c| } }
    assert_match(/profile 'staging'.*a11y.*routes/, error.message)
  end

  def test_profile_lanes_that_is_not_a_mapping_raises_config_error
    config = {
      "project" => "app", "lanes" => { "k6" => { "enabled" => true } },
      "profiles" => { "staging" => { "lanes" => "bogus" } }
    }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(config, "staging") { |_c| } }
    assert_match(/profile 'staging'.*lanes.*mapping/, error.message)
  end

  def test_profile_lane_override_that_is_not_a_mapping_is_rejected
    config = {
      "project" => "app", "lanes" => { "a11y" => { "enabled" => true, "routes" => [ "/" ] } },
      "profiles" => { "staging" => { "lanes" => { "a11y" => "bogus" } } }
    }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(config, "staging") { |_c| } }
    assert_match(/profile 'staging' lane 'a11y'.*mapping/, error.message)
  end

  def test_a_repo_with_no_profiles_block_ignores_a_nil_profile_request
    with_config("project" => "app", "lanes" => { "k6" => { "enabled" => true } }) do |loaded, _root|
      assert_equal "app", loaded.project
    end
  end

  def test_basic_auth_is_permitted_on_a_browser_lane
    config = {
      "project" => "app",
      "lanes" => { "a11y" => { "enabled" => true, "basic_auth" => { "username_env" => "SVC_USER", "password_env" => "SVC_PASS" } } }
    }
    with_config(config) do |loaded, _root|
      assert_equal({ "username_env" => "SVC_USER", "password_env" => "SVC_PASS" }, loaded.lane("a11y")["basic_auth"])
    end
  end

  def test_basic_auth_is_rejected_on_k6
    config = {
      "project" => "app",
      "lanes" => { "k6" => { "enabled" => true, "basic_auth" => { "username_env" => "SVC_USER", "password_env" => "SVC_PASS" } } }
    }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(config) { |_c| } }
    assert_match(/basic_auth.*k6/, error.message)
  end

  def test_basic_auth_is_rejected_on_zap
    config = {
      "project" => "app",
      "lanes" => { "zap" => { "enabled" => true, "basic_auth" => { "username_env" => "SVC_USER", "password_env" => "SVC_PASS" } } }
    }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(config) { |_c| } }
    assert_match(/basic_auth.*zap/, error.message)
  end

  def test_profile_basic_auth_override_is_permitted_on_a_browser_lane
    config = {
      "project" => "app", "lanes" => { "a11y" => { "enabled" => true } },
      "profiles" => { "staging" => { "lanes" => { "a11y" => { "basic_auth" => { "username_env" => "SVC_USER", "password_env" => "SVC_PASS" } } } } }
    }
    with_config(config, "staging") do |loaded, _root|
      assert_equal({ "username_env" => "SVC_USER", "password_env" => "SVC_PASS" }, loaded.lane("a11y")["basic_auth"])
    end
  end

  def test_profile_basic_auth_override_is_rejected_on_k6
    config = {
      "project" => "app", "lanes" => { "k6" => { "enabled" => true } },
      "profiles" => { "staging" => { "lanes" => { "k6" => { "basic_auth" => { "username_env" => "SVC_USER", "password_env" => "SVC_PASS" } } } } }
    }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(config, "staging") { |_c| } }
    assert_match(/basic_auth.*k6/, error.message)
  end

  def test_profile_auth_override_is_permitted_on_browserless
    config = {
      "project" => "app", "lanes" => { "browserless" => { "enabled" => true, "auth" => { "login_url" => "/login", "email_env" => "E", "password_env" => "P" } } },
      "profiles" => { "staging" => { "lanes" => { "browserless" => { "auth" => { "login_url" => "/staging-login" } } } } }
    }
    with_config(config, "staging") do |loaded, _root|
      assert_equal "/staging-login", loaded.lane("browserless")["auth"]["login_url"]
    end
  end

  # 0.11.0: a11y drives the same login flow, so it takes the same block, and a
  # profile may point it at that profile's own environment.
  def test_auth_is_permitted_on_a11y
    config = {
      "project" => "app",
      "lanes" => { "a11y" => { "enabled" => true, "routes" => [ "/dashboard" ],
                               "auth" => { "login_url" => "/login", "email_env" => "E", "password_env" => "P" } } }
    }
    with_config(config) do |loaded, _root|
      assert_equal "/login", loaded.lane("a11y")["auth"]["login_url"]
    end
  end

  def test_profile_auth_override_is_permitted_on_a11y
    config = {
      "project" => "app",
      "lanes" => { "a11y" => { "enabled" => true, "routes" => [ "/dashboard" ],
                               "auth" => { "login_url" => "/login", "email_env" => "E", "password_env" => "P" } } },
      "profiles" => { "staging" => { "lanes" => { "a11y" => { "auth" => { "login_url" => "/staging-login" } } } } }
    }
    with_config(config, "staging") do |loaded, _root|
      assert_equal "/staging-login", loaded.lane("a11y")["auth"]["login_url"]
      assert_equal "E", loaded.lane("a11y")["auth"]["email_env"]
    end
  end

  # The lanes that never drive a login are still rejected, and the message
  # still names the lanes that do.
  def test_profile_auth_override_is_rejected_on_k6
    config = {
      "project" => "app", "lanes" => { "k6" => { "enabled" => true } },
      "profiles" => { "staging" => { "lanes" => { "k6" => { "auth" => { "login_url" => "/login" } } } } }
    }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(config, "staging") { |_c| } }
    assert_match(/profile 'staging' lane 'k6'.*auth.*only applies to a login-driving lane/, error.message)
    assert_includes error.message, "a11y"
  end

  def test_profile_auth_override_is_rejected_on_zap
    config = {
      "project" => "app", "lanes" => { "zap" => { "enabled" => true } },
      "profiles" => { "staging" => { "lanes" => { "zap" => { "auth" => { "login_url" => "/login" } } } } }
    }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(config, "staging") { |_c| } }
    assert_match(/profile 'staging' lane 'zap'.*auth.*only applies to a login-driving lane/, error.message)
  end

  # A partial profile override (just timeout_ms) deep-merges over the base
  # auth block rather than replacing it wholesale, exactly like every other
  # nested-hash lane override this config already supports.
  def test_profile_auth_override_deep_merges_a_partial_field_over_the_base
    config = {
      "project" => "app",
      "lanes" => { "browserless" => { "enabled" => true, "auth" => {
        "login_url" => "/login", "email_env" => "BASE_EMAIL", "password_env" => "BASE_PASS", "timeout_ms" => 15_000
      } } },
      "profiles" => { "staging" => { "lanes" => { "browserless" => { "auth" => { "timeout_ms" => 30_000 } } } } }
    }
    with_config(config, "staging") do |loaded, _root|
      auth = loaded.lane("browserless")["auth"]
      assert_equal 30_000, auth["timeout_ms"]
      assert_equal "/login", auth["login_url"]
      assert_equal "BASE_EMAIL", auth["email_env"]
      assert_equal "BASE_PASS", auth["password_env"]
    end
  end

  def test_spec_version_matching_the_toolkit_has_no_mismatch
    front = { "spec_version" => ChangeSchema::VERSION, "change_config" => { "project" => "app", "lanes" => { "k6" => { "enabled" => true } } } }
    with_frontmatter(front) { |loaded, _root| assert_nil loaded.spec_version_mismatch }
  end

  def test_spec_version_absent_has_no_mismatch
    front = { "change_config" => { "project" => "app", "lanes" => { "k6" => { "enabled" => true } } } }
    with_frontmatter(front) { |loaded, _root| assert_nil loaded.spec_version_mismatch }
  end

  def test_spec_version_older_than_the_toolkit_warns
    front = { "spec_version" => "0.1.0", "change_config" => { "project" => "app", "lanes" => { "k6" => { "enabled" => true } } } }
    with_frontmatter(front) do |loaded, _root|
      warning = loaded.spec_version_mismatch
      refute_nil warning
      assert_match(/0\.1\.0/, warning)
      assert_match(/#{Regexp.escape(ChangeSchema::VERSION)}/, warning)
    end
  end

  def test_spec_version_mismatch_notes_a_prerelease_on_the_file_side
    front = { "spec_version" => "0.4.0-alpha.1", "change_config" => { "project" => "app", "lanes" => { "k6" => { "enabled" => true } } } }
    with_frontmatter(front) do |loaded, _root|
      warning = loaded.spec_version_mismatch
      refute_nil warning
      assert_match(/pre-release/, warning)
    end
  end

  def test_spec_version_mismatch_between_two_stable_versions_has_no_prerelease_note
    # Stubs the installed ChangeSchema::VERSION to a stable value regardless of
    # the toolkit's own current (possibly pre-release, e.g. mid-alpha) version,
    # so this test exercises the two-stable-versions case on purpose rather
    # than incidentally, whatever VERSION happens to be right now.
    front = { "spec_version" => "0.1.0", "change_config" => { "project" => "app", "lanes" => { "k6" => { "enabled" => true } } } }
    with_schema_version("0.2.0") do
      with_frontmatter(front) do |loaded, _root|
        refute_match(/pre-release/, loaded.spec_version_mismatch)
      end
    end
  end

  def test_doctor_surfaces_the_spec_version_mismatch
    front = { "spec_version" => "0.1.0", "change_config" => { "project" => "app", "lanes" => { "k6" => { "enabled" => true } } } }
    Dir.mktmpdir do |root|
      path = File.join(root, "CHANGE.md")
      File.write(path, "#{YAML.dump(front)}---\n\nbody\n")
      summary = ChangeConfig.doctor(path)
      assert_match(/spec_version 0\.1\.0/, summary)
    end
  end

  def test_doctor_reports_the_resolved_profile
    config = {
      "project" => "app", "lanes" => { "k6" => { "enabled" => true } },
      "profiles" => { "staging" => { "project" => "app-staging" } }
    }
    with_config(config, "staging") do |_loaded, root|
      summary = ChangeConfig.doctor(File.join(root, "CHANGE.md"), profile: "staging")
      assert_match(/profile: staging/, summary)
      assert_match(/project: app-staging/, summary)
    end
  end

  def test_zap_targets_default_to_the_lane_base_url
    config = { "project" => "app", "boot" => { "target_url" => "http://app:3000" }, "lanes" => { "zap" => { "enabled" => true } } }
    with_config(config) do |loaded, _root|
      assert_equal [ "http://app:3000" ], loaded.lane("zap").targets("http://app:3000")
    end
  end

  def test_relative_zap_targets_resolve_against_the_lane_base_url
    config = {
      "project" => "app", "boot" => { "target_url" => "http://app:3000" },
      "lanes" => { "zap" => { "enabled" => true, "targets" => [ "/", "/admin" ] } }
    }
    with_config(config) do |loaded, _root|
      assert_equal %w[http://app:3000/ http://app:3000/admin], loaded.lane("zap").targets("http://app:3000")
    end
  end

  def test_absolute_zap_targets_pass_through_unchanged
    config = {
      "project" => "app", "boot" => { "target_url" => "http://app:3000" },
      "lanes" => { "zap" => { "enabled" => true, "targets" => [ "http://other-host:4000" ] } }
    }
    with_config(config) do |loaded, _root|
      assert_equal [ "http://other-host:4000" ], loaded.lane("zap").targets("http://app:3000")
    end
  end

  def test_a_profile_may_override_zap_targets
    config = {
      "project" => "app", "boot" => { "target_url" => "http://app:3000" },
      "lanes" => { "zap" => { "enabled" => true, "targets" => [ "/" ] } },
      "profiles" => { "staging" => { "boot" => { "target_url" => "https://staging.app" }, "lanes" => { "zap" => { "targets" => [ "/admin" ] } } } }
    }
    with_config(config, "staging") do |loaded, _root|
      assert_equal [ "https://staging.app/admin" ], loaded.lane("zap").targets("https://staging.app")
    end
  end

  def test_a_profile_setting_targets_on_a_non_zap_lane_is_rejected
    config = {
      "project" => "app", "lanes" => { "a11y" => { "enabled" => true, "routes" => [ "/" ] } },
      "profiles" => { "staging" => { "lanes" => { "a11y" => { "targets" => [ "/" ] } } } }
    }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(config, "staging") { |_c| } }
    assert_match(/profile 'staging' lane 'a11y'.*targets.*only applies to the zap lane/, error.message)
  end

  def test_lane_targets_reports_every_enabled_lane
    config = {
      "project" => "app", "boot" => { "target_url" => "http://app:3000" },
      "lanes" => {
        "k6" => { "enabled" => true },
        "zap" => { "enabled" => true, "targets" => [ "/admin" ] },
        "a11y" => { "enabled" => false }
      }
    }
    with_config(config) do |loaded, _root|
      assert_equal({ "k6" => [ "http://app:3000" ], "zap" => [ "http://app:3000/admin" ] }, loaded.lane_targets)
    end
  end

  def test_target_url_override_wins_over_the_resolved_profile
    config = {
      "project" => "app", "boot" => { "target_url" => "http://app:3000" },
      "lanes" => { "k6" => { "enabled" => true } },
      "profiles" => { "staging" => { "boot" => { "target_url" => "https://staging.app" } } }
    }
    with_config(config, "staging", { target_url: "https://preview-123.app" }) do |loaded, _root|
      assert_equal "https://preview-123.app", loaded.boot.target_url
    end
  end

  def test_health_url_override_wins_over_the_resolved_profile
    config = {
      "project" => "app", "boot" => { "target_url" => "http://app:3000", "health" => { "url" => "http://app:3000/health", "expect_status" => 204 } },
      "lanes" => { "k6" => { "enabled" => true } }
    }
    with_config(config, nil, { health_url: "https://preview-123.app/health" }) do |loaded, _root|
      assert_equal "https://preview-123.app/health", loaded.boot.health_url
      assert_equal 204, loaded.boot.health_status
    end
  end

  def test_load_app_resolves_repo_relative_paths_against_the_repo_root
    Dir.mktmpdir do |root|
      app_dir = File.join(root, "apps", "portal")
      FileUtils.mkdir_p(app_dir)
      script_path = File.join(root, "apps", "load", "smoke.js")
      FileUtils.mkdir_p(File.dirname(script_path))
      File.write(script_path, "// smoke")
      app_config_path = File.join(app_dir, "CHANGE.app.yml")
      File.write(app_config_path, YAML.dump(
        "change_config" => { "project" => "portal", "lanes" => { "k6" => { "enabled" => true, "script" => "apps/load/smoke.js" } } }
      ))

      loaded = ChangeConfig.load_app(app_config_path, root: root)
      assert_equal script_path, loaded.lane("k6").path("script")
    end
  end

  def test_load_app_rejects_a_change_policy_block
    Dir.mktmpdir do |root|
      path = File.join(root, "CHANGE.app.yml")
      File.write(path, YAML.dump(
        "change_config" => { "project" => "portal", "lanes" => { "k6" => { "enabled" => true } } },
        "change_policy" => { "protected_branches" => [ "production" ] }
      ))
      error = assert_raises(ChangeConfig::ConfigError) { ChangeConfig.load_app(path, root: root) }
      assert_match(/change_policy.*repo-wide/, error.message)
    end
  end

  def test_load_app_rejects_an_unknown_top_level_key
    Dir.mktmpdir do |root|
      path = File.join(root, "CHANGE.app.yml")
      File.write(path, YAML.dump(
        "change_config" => { "project" => "portal", "lanes" => { "k6" => { "enabled" => true } } },
        "spec_version" => "0.4.0"
      ))
      error = assert_raises(ChangeConfig::ConfigError) { ChangeConfig.load_app(path, root: root) }
      assert_match(/unknown top-level key\(s\): spec_version/, error.message)
    end
  end

  def test_load_app_rejects_a_nested_apps_registry
    Dir.mktmpdir do |root|
      path = File.join(root, "CHANGE.app.yml")
      File.write(path, YAML.dump(
        "change_config" => { "project" => "portal", "apps" => {}, "lanes" => { "k6" => { "enabled" => true } } }
      ))
      error = assert_raises(ChangeConfig::ConfigError) { ChangeConfig.load_app(path, root: root) }
      assert_match(/may not itself declare change_config.apps/, error.message)
    end
  end

  def test_load_app_missing_file_names_the_path
    Dir.mktmpdir do |root|
      path = File.join(root, "apps", "missing", "CHANGE.app.yml")
      error = assert_raises(ChangeConfig::ConfigError) { ChangeConfig.load_app(path, root: root) }
      assert_match(/app config not found: #{Regexp.escape(path)}/, error.message)
    end
  end

  def test_doctor_prints_resolved_lane_targets
    config = {
      "project" => "app", "boot" => { "target_url" => "http://app:3000" },
      "lanes" => { "k6" => { "enabled" => true }, "zap" => { "enabled" => true, "targets" => [ "/admin" ] } }
    }
    with_config(config) do |_loaded, root|
      summary = ChangeConfig.doctor(File.join(root, "CHANGE.md"))
      assert_match(/lane targets:/, summary)
      assert_match(%r{k6: http://app:3000}, summary)
      assert_match(%r{zap: http://app:3000/admin}, summary)
    end
  end

  def test_doctor_warns_on_a_lane_target_host_that_differs_from_the_profile_target
    config = {
      "project" => "app", "boot" => { "target_url" => "http://app:3000" },
      "lanes" => { "zap" => { "enabled" => true, "targets" => [ "http://host.docker.internal:3000" ] } },
      "profiles" => { "production" => { "boot" => { "target_url" => "https://example.com" } } }
    }
    with_config(config, "production") do |_loaded, root|
      summary = ChangeConfig.doctor(File.join(root, "CHANGE.md"), profile: "production")
      assert_match(/warning: lane 'zap' target 'http:\/\/host\.docker\.internal:3000' does not match profile 'production'/, summary)
    end
  end

  def test_doctor_does_not_warn_when_there_is_no_profiles_block
    config = {
      "project" => "app", "boot" => { "target_url" => "http://app:3000" },
      "lanes" => { "zap" => { "enabled" => true, "targets" => [ "http://other-host:9000" ] } }
    }
    with_config(config) do |_loaded, root|
      summary = ChangeConfig.doctor(File.join(root, "CHANGE.md"))
      refute_match(/not profile-scoped/, summary)
    end
  end

  # --- change_config.design (0.13.0) -------------------------------------------

  def design_config(design)
    { "lanes" => { "k6" => { "enabled" => true } }, "design" => design }
  end

  def assert_design_rejected(design, pattern)
    error = assert_raises(ChangeConfig::ConfigError) { with_config(design_config(design)) { |_c| } }
    assert_match(pattern, error.message)
  end

  def test_a_valid_design_block_loads
    design = {
      "tokens" => "design/tokens.css", "tailwind" => true,
      "figma" => { "url" => "https://www.figma.com/design/AbCdEf123/App?node-id=1-2", "code_connect" => false },
      "parity" => { "default" => "unreviewed", "areas" => [
        { "match" => "/checkout", "status" => "must_match" },
        { "match" => "Marketing*", "status" => "intentional", "reason" => "campaign file" }
      ] },
      "roast" => { "auto" => true, "target" => 8.5, "rounds" => 4, "max_usd" => 2.0, "model" => nil },
      "critic_rounds" => 3
    }
    with_config(design_config(design)) { |config, _root| assert_equal [ "k6" ], config.enabled_lanes }
  end

  def test_a_design_figma_url_that_does_not_parse_is_rejected
    assert_design_rejected({ "figma" => { "url" => "https://example.com/x" } }, /design\.figma\.url/)
  end

  def test_an_intentional_area_without_a_reason_is_rejected
    assert_design_rejected({ "parity" => { "areas" => [ { "match" => "Marketing*", "status" => "intentional" } ] } },
                           /areas\[0\]\.reason/)
  end

  def test_design_ranges_are_enforced
    assert_design_rejected({ "roast" => { "target" => 11 } }, /roast\.target/)
    assert_design_rejected({ "roast" => { "rounds" => 0 } }, /roast\.rounds/)
    assert_design_rejected({ "roast" => { "max_usd" => 0 } }, /roast\.max_usd/)
    assert_design_rejected({ "critic_rounds" => 6 }, /critic_rounds/)
    assert_design_rejected({ "critic_rounds" => 0 }, /critic_rounds/)
  end

  def test_unknown_design_keys_are_rejected
    assert_design_rejected({ "colour" => "red" }, /design sets unknown key\(s\): colour/)
    assert_design_rejected({ "roast" => { "budget" => 1 } }, /roast sets unknown key/)
  end

  # --- test_quality.risky_paths (0.39.0) ----------------------------------------

  def quality_config(block)
    { "lanes" => { "k6" => { "enabled" => true } }, "test_quality" => block }
  end

  def assert_test_quality_rejected(block, pattern)
    error = assert_raises(ChangeConfig::ConfigError) { with_config(quality_config(block)) { |_c| } }
    assert_match(pattern, error.message)
  end

  def test_a_valid_test_quality_block_and_an_absent_one_load
    globs = [ "apps/api/src/auth/**", "**/billing/**", "**/migrations/**" ]
    with_config(quality_config("risky_paths" => globs)) { |config, _root| assert_equal [ "k6" ], config.enabled_lanes }
    with_config(quality_config("risky_paths" => [])) { |config, _root| assert_equal [ "k6" ], config.enabled_lanes }
    with_config({ "lanes" => { "k6" => { "enabled" => true } } }) { |config, _root| assert_equal [ "k6" ], config.enabled_lanes }
  end

  def test_an_unknown_test_quality_key_is_rejected
    assert_test_quality_rejected({ "risky" => [ "a/**" ] }, /test_quality sets unknown key\(s\): risky/)
  end

  def test_risky_paths_must_be_a_list_of_repo_relative_globs
    assert_test_quality_rejected({ "risky_paths" => "auth/**" }, /risky_paths must be a list/)
    assert_test_quality_rejected({ "risky_paths" => [ 1 ] }, /risky_paths\[0\] must be a non-empty string/)
    assert_test_quality_rejected({ "risky_paths" => [ " " ] }, /risky_paths\[0\] must be a non-empty string/)
    assert_test_quality_rejected({ "risky_paths" => [ "ok/**", "/etc/**" ] }, /risky_paths\[1\] must be repo-relative/)
    assert_test_quality_rejected({ "risky_paths" => [ "~/x" ] }, /risky_paths\[0\] must be repo-relative/)
    assert_test_quality_rejected({ "risky_paths" => [ "C:/x/**" ] }, /risky_paths\[0\] must be repo-relative/)
    assert_test_quality_rejected({ "risky_paths" => [ "a/../b/**" ] }, /risky_paths\[0\] must not contain a "\.\." segment/)
    assert_test_quality_rejected({ "risky_paths" => [ "../x" ] }, /\.\./)
    assert_test_quality_rejected({ "risky_paths" => [ "src\\auth\\**" ] }, /risky_paths\[0\] must use \/ separators/)
  end

  def test_test_quality_must_be_a_mapping
    assert_test_quality_rejected([ "a" ], /test_quality must be a mapping/)
  end

  # --- boot.add_hosts / boot.ignore_https_errors (0.15.0) ------------------------

  def local_https_config(boot)
    { "boot" => { "target_url" => "http://web:3000" }, "lanes" => { "a11y" => { "routes" => [ "/" ] } },
      "profiles" => { "local" => { "boot" => boot } } }
  end

  def test_a_profile_sets_add_hosts_and_the_https_bypass
    boot = { "target_url" => "https://app.local.example.com", "add_hosts" => [ "app.local.example.com:host-gateway" ],
             "ignore_https_errors" => true }
    with_config(local_https_config(boot), "local") do |config|
      assert_equal [ "app.local.example.com:host-gateway" ], config.boot.add_hosts
      assert config.boot.ignore_https_errors
      assert_equal %w[app.local.example.com], config.boot.local_tls_hosts
    end
    with_config(local_https_config(boot).except("profiles")) do |config|
      refute config.boot.ignore_https_errors
      assert_nil config.boot.local_tls_hosts
    end
  end

  def test_the_https_bypass_is_rejected_for_a_public_target
    boot = { "target_url" => "https://app.example.com", "ignore_https_errors" => true }
    error = assert_raises(ChangeConfig::ConfigError) { with_config(local_https_config(boot), "local") { nil } }
    assert_match(/ignore_https_errors needs a local boot.target_url/, error.message)
  end

  def test_malformed_add_hosts_and_bypass_values_are_rejected
    assert_raises(ChangeConfig::ConfigError) { with_config(local_https_config("add_hosts" => [ "no-target" ]), "local") { nil } }
    assert_raises(ChangeConfig::ConfigError) { with_config(local_https_config("ignore_https_errors" => "yes"), "local") { nil } }
  end
end
