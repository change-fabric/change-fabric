# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"
require "yaml"
require_relative "git_fixture"
require_relative "../scripts/skill_registry"
require_relative "../scripts/test_signals"

# Trees under test/fixtures/test_signals/ become throwaway repos, so no
# fixture carries a .git directory. The walker needs the repo's own
# `typescript`, which the throwaway repo borrows through a symlink.
class TestSignalsTest < Minitest::Test
  FIXTURES = File.expand_path("fixtures/test_signals", __dir__)
  ROOT = File.expand_path("..", __dir__)
  SCRIPT = File.join(ROOT, "scripts", "test_signals.rb")
  SKILL = File.join(ROOT, "skills", "test-quality", "SKILL.md")

  def setup
    @dirs = []
  end

  def teardown
    @dirs.each { |dir| FileUtils.remove_entry(dir) }
  end

  def typescript?
    File.exist?(File.join(ROOT, "node_modules", "typescript", "package.json")) && system("node", "--version", out: File::NULL, err: File::NULL)
  end

  def needs_walker
    skip "typescript or node is not installed here" unless typescript?
  end

  def new_repo
    dir = Dir.mktmpdir
    @dirs << dir
    GitFixture.git_init(dir, "-b", "main")
    GitFixture.git(dir, "config", "user.email", "fixture@example.com")
    GitFixture.git(dir, "config", "user.name", "Fixture")
    File.symlink(File.join(ROOT, "node_modules"), File.join(dir, "node_modules")) if typescript?
    File.write(File.join(dir, ".gitignore"), "node_modules\n")
    dir
  end

  def commit_tree(dir, source)
    Dir.children(dir).reject { |e| [ ".git", ".gitignore", "node_modules" ].include?(e) }.each { |e| FileUtils.rm_rf(File.join(dir, e)) }
    FileUtils.cp_r("#{source}/.", dir)
    GitFixture.git(dir, "add", "-A")
    GitFixture.git(dir, "commit", "-q", "--allow-empty", "-m", "c")
  end

  def audit_report(name = "audit")
    dir = new_repo
    commit_tree(dir, File.join(FIXTURES, name))
    TestSignals.audit(repo: dir)
  end

  def diff_report(name)
    dir = new_repo
    commit_tree(dir, File.join(FIXTURES, name, "base"))
    commit_tree(dir, File.join(FIXTURES, name, "head"))
    TestSignals.signals(repo: dir, base: "HEAD~1", head: "HEAD")
  end

  def rules(report, path = nil, rule: nil)
    report["signals"].select { |s| (path.nil? || s["path"] == path) && (rule.nil? || s["rule"] == rule) }
  end

  def titles(report, path, rule)
    rules(report, path, rule: rule).map { |s| s["test"] }
  end

  def test_the_globs_equal_the_skill_auto_paths
    front = YAML.safe_load(SkillRegistry::Frontmatter.split(File.read(SKILL)).first)

    assert_equal front.dig("auto", "paths"), TestSignals::TEST_GLOBS
  end

  def test_test_file_matches_the_globs
    assert TestSignals.test_file?("src/a.test.ts")
    assert TestSignals.test_file?("a.spec.tsx")
    assert TestSignals.test_file?("e2e/login.ts")
    assert TestSignals.test_file?("test/user_test.rb")
    refute TestSignals.test_file?("src/a.ts")
  end

  # ---- exact markers ---------------------------------------------------

  def test_focus_and_skip_markers_are_exact_and_negatives_stay_quiet
    needs_walker
    report = audit_report
    path = "src/markers.test.ts"

    assert_equal [ "focused suite", "focused test", "f focused" ], titles(report, path, "focused_test")
    assert_equal [ "skipped test", "todo test", "x skipped" ], titles(report, path, "skipped_test")
    assert(rules(report, path, rule: "focused_test").all? { |s| s["exact"] && s["scope"] == "present" })
    refute_includes titles(report, path, "focused_test") + titles(report, path, "skipped_test"), "a plain test is not a marker"
  end

  def test_an_in_body_conditional_skip_is_a_hint_never_exact
    needs_walker
    skips = rules(audit_report, "src/markers.test.ts", rule: "conditional_skip")

    assert_equal 1, skips.size
    refute skips.first["exact"]
  end

  # ---- assertion states --------------------------------------------------

  def test_an_imported_helper_that_asserts_counts
    needs_walker
    report = audit_report

    refute_includes titles(report, "src/helper_states.test.ts", "no_assertion"), "imported helper that asserts is an assertion"
    refute_includes titles(report, "src/helper_states.test.ts", "assertion_unknown"), "imported helper that asserts is an assertion"
  end

  def test_misleadingly_named_helpers_that_assert_nothing_are_no_assertion
    needs_walker
    hit = rules(audit_report, "src/helper_states.test.ts", rule: "no_assertion").find { |s| s["test"].include?("misleadingly") }

    assert hit
    assert hit["exact"]
    assert_equal "no_assertion", hit["assertion_state"]
  end

  def test_a_helper_from_an_outside_package_is_unknown_and_not_exact
    needs_walker
    hit = rules(audit_report, "src/helper_states.test.ts", rule: "assertion_unknown").find { |s| s["test"].include?("outside package") }

    assert hit
    refute hit["exact"]
    assert_match(/some-outside-lib/, hit["detail"])
  end

  def test_a_chain_deeper_than_three_is_unknown_and_a_chain_of_three_counts
    needs_walker
    report = audit_report
    unknown = titles(report, "src/helper_states.test.ts", "assertion_unknown")

    assert_includes unknown, "chain deeper than three is unknown"
    refute_includes unknown, "chain of exactly three still counts"
  end

  def test_expect_without_a_matcher_and_an_empty_body_are_not_assertions
    needs_walker
    none = titles(audit_report, "src/helper_states.test.ts", "no_assertion")

    assert_includes none, "bare expect without a matcher is not an assertion"
    assert_includes none, "empty body has no assertion"
  end

  def test_a_local_function_named_expect_is_not_the_runner_expect
    needs_walker
    report = audit_report
    states = rules(report, "src/local_expect.test.ts").map { |s| s["assertion_state"] }

    refute_empty states
    refute_includes states, "has_assertion"
  end

  def test_each_runner_shape_is_has_assertion
    needs_walker
    report = audit_report
    %w[src/vitest_assertions.test.ts src/jest_assertions.test.ts src/jest_imported.test.ts src/node_assert.test.ts
       e2e/shared.spec.ts].each do |path|
      assert_empty rules(report, path, rule: "no_assertion") + rules(report, path, rule: "assertion_unknown"), path
    end
    login = titles(report, "e2e/login.spec.ts", "assertion_unknown")

    assert_equal [ "playwright with no expect is unknown" ], login
  end

  def test_no_test_with_an_unresolved_call_reaches_no_assertion
    needs_walker
    report = audit_report
    unknown = rules(report, rule: "assertion_unknown").map { |s| [ s["path"], s["test"] ] }
    none = rules(report, rule: "no_assertion").map { |s| [ s["path"], s["test"] ] }

    assert_empty unknown & none
    assert_equal({ "has_assertion" => 31, "no_assertion" => 5, "unknown" => 5 }, report["assertion_states"])
  end

  def test_a_named_callback_is_a_test_and_resolves_or_is_unknown
    needs_walker
    report = audit_report
    path = "src/named_callbacks.test.ts"

    assert_equal [ "named empty body" ], titles(report, path, "no_assertion")
    assert_equal [ "named body from an outside package" ], titles(report, path, "assertion_unknown")
    assert_equal [ "named skipped body" ], titles(report, path, "skipped_test")
    assert_empty titles(report, path, "conditional_skip")
  end

  def test_helpers_declared_but_never_called_are_not_counted
    needs_walker
    report = audit_report
    path = "src/unused_helper.test.ts"

    assert_equal [ "declared but never called helpers do not count" ], titles(report, path, "no_assertion")
    assert_empty titles(report, path, "assertion_unknown")
  end

  def test_a_relative_repo_path_still_runs_the_walker
    needs_walker
    dir = new_repo
    commit_tree(dir, File.join(FIXTURES, "audit_langs"))
    out, _err, status = Open3.capture3(RbConfig.ruby, SCRIPT, "audit", "--repo", ".", "--json", chdir: dir)
    report = JSON.parse(out)

    assert_equal 0, status.exitstatus
    assert_equal "ran", report["unchecked"]["typescript_walker"]
    assert_equal %w[focused_test skipped_test], report["signals"].map { |s| s["rule"] }.sort
  end

  def test_an_unloadable_typescript_is_reported_as_unavailable_with_a_reason
    skip "node is not installed here" unless system("node", "--version", out: File::NULL, err: File::NULL)
    dir = Dir.mktmpdir
    @dirs << dir
    GitFixture.git_init(dir, "-b", "main")
    GitFixture.git(dir, "config", "user.email", "fixture@example.com")
    GitFixture.git(dir, "config", "user.name", "Fixture")
    commit_tree(dir, File.join(FIXTURES, "audit_langs"))
    out, _err, _status = Open3.capture3(RbConfig.ruby, SCRIPT, "audit", "--repo", ".", "--json", chdir: dir)
    report = JSON.parse(out)

    assert_match(/unavailable: typescript not found in the repo \(\w+\)/, report["unchecked"]["typescript_walker"])
    assert_nil report["assertion_states"]
    assert(report["notes"].any? { |n| n.start_with?("TypeScript checks unavailable") })
    assert_equal "unavailable", report["status"]
    assert_match(/typescript not found/, report["status_reason"])
    text, = Open3.capture3(RbConfig.ruby, SCRIPT, "audit", "--repo", ".", chdir: dir)

    assert_match(/\Atest_signals audit \[unavailable: typescript not found/, text)
  end

  # ---- hints -------------------------------------------------------------

  def test_tautologies_are_found_and_distinct_values_are_not
    needs_walker
    found = titles(audit_report, "src/tautology.test.ts", "tautology")

    assert_equal [ "literal against literal", "expression against itself", "assert equal against itself" ], found
  end

  def test_mock_only_assertions_need_every_assertion_to_be_a_bare_mock_check
    needs_walker
    found = titles(audit_report, "src/mocks.test.ts", "mock_only_assertion")

    assert_equal [ "bare call check on a mock", "count check on a mock" ], found
  end

  def test_own_module_mocks_are_split_from_boundary_mocks
    needs_walker
    report = audit_report

    assert_equal [ "mocks ./cart, the repo's own code" ], rules(report, "src/mocks.test.ts", rule: "own_module_mock").map { |s| s["detail"] }
    assert_equal({ "files_with_mocks" => 2, "own_module_mocks" => 2, "boundary_mocks" => 2 }, report["mocks"])
  end

  # ---- diff rules --------------------------------------------------------

  def test_a_removed_assertion_is_reported_for_the_changed_test_only
    needs_walker
    report = diff_report("diff_removed")
    hits = rules(report, rule: "assertion_removed")

    assert_equal [ "totals the cart" ], hits.map { |s| s["test"] }
    refute hits.first["exact"]
    assert_equal "added", hits.first["scope"]
  end

  def test_a_changed_expected_value_under_the_same_title_is_reported
    needs_walker
    hits = rules(diff_report("diff_expected"), rule: "expected_changed")

    assert_equal [ "prices an item" ], hits.map { |s| s["test"] }
    assert_match(/20 became 25/, hits.first["detail"])
  end

  def test_signals_over_untouched_markers_reports_none_and_audit_reports_them
    needs_walker
    report = diff_report("diff_untouched")

    assert_empty rules(report, rule: "focused_test")
    assert_empty rules(report, rule: "skipped_test")
    assert_equal({ "has_assertion" => 1, "no_assertion" => 0, "unknown" => 0 }, report["assertion_states"])
    assert_empty report["not_applicable"]
  end

  def test_audit_reports_present_markers_marks_diff_rules_not_applicable_and_counts_unchecked_languages
    needs_walker
    report = audit_report("audit_langs")

    assert_equal [ "focused_test", "skipped_test" ], rules(report).map { |s| s["rule"] }.sort
    assert(rules(report).all? { |s| s["scope"] == "present" })
    assert_equal %w[assertion_removed expected_changed], report["not_applicable"].map { |n| n["rule"] }
    assert_equal({ "ruby" => 1, "python" => 1, "php" => 1, "other" => 0 }, report["unchecked"]["languages"])
  end

  def test_a_file_that_does_not_parse_is_noted_not_guessed
    needs_walker
    report = audit_report

    assert(report["notes"].any? { |n| n.include?("src/broken.test.ts") })
  end

  # ---- failure modes -----------------------------------------------------

  # Finds an executable on PATH without a shell builtin.
  def which(tool)
    dir = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).find { |d| File.executable?(File.join(d, tool)) }
    refute_nil dir, "#{tool} is not on PATH"
    File.join(dir, tool)
  end

  def run_cli(*args, env: {})
    Open3.capture3(env, RbConfig.ruby, SCRIPT, *args)
  end

  def test_exit_zero_with_a_note_when_node_is_missing
    dir = new_repo
    commit_tree(dir, File.join(FIXTURES, "audit_langs"))
    bin = Dir.mktmpdir
    @dirs << bin
    %w[git tar].each { |tool| File.symlink(which(tool), File.join(bin, tool)) }
    out, _err, status = run_cli("audit", "--repo", dir, "--json", env: { "PATH" => bin })
    report = JSON.parse(out)

    assert_equal 0, status.exitstatus
    assert_nil report["assertion_states"]
    assert_nil report["mocks"]
    assert_match(/unavailable: node not found/, report["unchecked"]["typescript_walker"])
    assert_equal 1, report["unchecked"]["languages"]["ruby"]
  end

  def test_exit_zero_with_a_note_when_the_repo_has_no_typescript
    skip "node is not installed here" unless system("node", "--version", out: File::NULL, err: File::NULL)
    dir = Dir.mktmpdir
    @dirs << dir
    GitFixture.git_init(dir, "-b", "main")
    GitFixture.git(dir, "config", "user.email", "fixture@example.com")
    GitFixture.git(dir, "config", "user.name", "Fixture")
    commit_tree(dir, File.join(FIXTURES, "audit_langs"))
    out, _err, status = run_cli("audit", "--repo", dir, "--json")

    assert_equal 0, status.exitstatus
    assert_match(/unavailable: typescript not found/, JSON.parse(out)["unchecked"]["typescript_walker"])
  end

  def test_a_usage_error_exits_two_and_everything_else_exits_zero
    assert_equal 2, run_cli.last.exitstatus
    assert_equal 2, run_cli("signals").last.exitstatus
    assert_equal 2, run_cli("audit", "--bogus").last.exitstatus
  end

  def test_an_unknown_ref_or_a_missing_repo_is_an_unavailable_report_with_exit_zero_in_every_shape
    dir = risk_repo
    bad = [ [ "signals", "--base", "no-such-ref", "--repo", dir ], [ "risk", "--base", "no-such-ref", "--repo", dir ],
            [ "reasons", "--base", "no-such-ref", "--repo", dir, "--body", "/no/body.md" ],
            [ "signals", "--base", "HEAD", "--repo", "/no/such/repo" ], [ "audit", "--repo", "/no/such/repo" ] ]
    bad.each do |args|
      out, _err, status = run_cli(*args, "--json")
      report = JSON.parse(out)

      assert_equal 0, status.exitstatus, args.inspect
      assert_equal "unavailable", report["status"], args.inspect
      assert_match(/test_signals failed: /, report["notes"].join, args.inspect)
    end
    keys = { "signals" => %w[version mode base head status status_reason files signals assertion_states mocks not_applicable unchecked notes],
             "risk" => %w[version mode status status_reason base head bug_fix bug_fix_reasons risky_paths_declared risky_paths_hit notes],
             "reasons" => %w[version mode status status_reason base head block_found weakenings explained unexplained invalid_reasons unused_reasons unchecked notes] }
    keys.each do |command, expected|
      args = [ command, "--base", "no-such-ref", "--repo", dir, "--json" ]
      args += [ "--body", "/no/body.md" ] if command == "reasons"

      assert_equal expected, JSON.parse(run_cli(*args).first).keys, command
    end
  end

  def test_the_human_headline_says_unavailable_and_json_is_printed_only_on_request
    out, _err, status = run_cli("risk", "--base", "no-such-ref", "--repo", risk_repo)

    assert_equal 0, status.exitstatus
    assert_match(/\Atest_signals risk \[unavailable: unknown ref no-such-ref/, out)
    refute out.start_with?("{")
  end

  def test_the_json_report_has_the_documented_shape
    needs_walker
    dir = new_repo
    commit_tree(dir, File.join(FIXTURES, "diff_untouched", "base"))
    commit_tree(dir, File.join(FIXTURES, "diff_untouched", "head"))
    out, _err, status = run_cli("signals", "--base", "HEAD~1", "--head", "HEAD", "--repo", dir, "--json")
    report = JSON.parse(out)

    assert_equal 0, status.exitstatus
    assert_equal %w[version mode base head status status_reason files signals assertion_states mocks not_applicable unchecked notes], report.keys
    assert_equal 1, report["version"]
    assert_equal "ok", report["status"]
    assert_equal "ran", report["unchecked"]["typescript_walker"]
  end

  # ---- reasons -----------------------------------------------------------

  CART = "src/cart.test.ts"
  PRICE = "src/price.test.ts"

  def weakened_repo
    dir = new_repo
    commit_tree(dir, File.join(FIXTURES, "diff_weakened", "base"))
    commit_tree(dir, File.join(FIXTURES, "diff_weakened", "head"))
    dir
  end

  def reasons_report(body)
    TestSignals.reasons(repo: weakened_repo, base: "HEAD~1", head: "HEAD", body: body)
  end

  def test_a_body_that_explains_one_of_two_weakenings_leaves_exactly_one_unexplained
    needs_walker
    body = "Core description.\n\n## Test changes\n- #{CART} :: totals the cart :: spec 4.2 drops the second line item\n"
    report = reasons_report(body)

    assert_equal 2, report["weakenings"]
    assert_equal 1, report["explained"]
    assert_equal [ [ PRICE, "prices an item", "expected_changed" ] ], report["unexplained"].map { |s| s.values_at("path", "test", "rule") }
    assert report["block_found"]
  end

  def test_a_body_with_no_block_leaves_every_weakening_unexplained_with_a_note
    needs_walker
    report = reasons_report("Just a description.\n")

    assert_equal 2, report["unexplained"].size
    refute report["block_found"]
    assert_includes report["notes"], "no `## Test changes` block in the PR body"
  end

  def test_a_line_with_an_empty_justification_covers_nothing
    needs_walker
    body = "## Test changes\n#{CART} :: totals the cart ::\n#{PRICE} :: prices an item :: pricing spec v2\n"
    report = reasons_report(body)

    assert_equal [ CART ], report["unexplained"].map { |s| s["path"] }
  end

  def test_a_block_that_explains_both_leaves_none
    needs_walker
    body = "## Test changes\n- [x] #{CART} :: totals the cart :: reason one\n- [ ] ./#{PRICE} :: `prices an item` :: reason two\n"

    assert_empty reasons_report(body)["unexplained"]
  end

  def test_lines_outside_the_block_do_not_count
    needs_walker
    body = "#{CART} :: totals the cart :: reason one\n## Test changes\n#{PRICE} :: prices an item :: reason two\n## Other\n#{CART} :: totals the cart :: reason three\n"

    assert_equal [ CART ], reasons_report(body)["unexplained"].map { |s| s["path"] }
  end

  def test_parse_test_changes_reads_bullets_and_ignores_malformed_lines
    entries, found, invalid = TestSignals.parse_test_changes("## test changes\n* a.ts :: t :: why :: more\nnot a line\n- b.ts :: only two\n")

    assert found
    assert_equal [ { path: "a.ts", title: "t", reason: "why :: more" } ], entries
    assert_equal [ "- b.ts :: only two" ], invalid.map { |i| i["line"] }
    assert_equal [ [], false, [] ], TestSignals.parse_test_changes(nil)
  end

  def test_a_reason_without_three_letters_or_digits_is_invalid_and_covers_nothing
    body = "## Test changes\n#{CART} :: totals the cart :: .\n#{CART} :: other :: -\n#{CART} :: more :: ok\n#{CART} :: fine :: why\n"
    entries, _found, invalid = TestSignals.parse_test_changes(body)

    assert_equal [ "fine" ], entries.map { |e| e[:title] }
    assert_equal 3, invalid.size
    assert_match(/at least 3 letters or digits/, invalid.first["problem"])
  end

  def test_a_heading_inside_a_fenced_block_is_ignored
    body = "```\n## Test changes\n#{CART} :: totals the cart :: r1 ok\n```\n"

    assert_equal [ [], false, [] ], TestSignals.parse_test_changes(body)
    inner = "## Test changes\n#{CART} :: totals the cart :: real reason\n~~~\n## Other\n~~~\n#{PRICE} :: prices an item :: another reason\n"
    entries, found, = TestSignals.parse_test_changes(inner)

    assert found
    assert_equal 2, entries.size
  end

  def test_invalid_and_unused_reason_lines_are_reported_and_cover_nothing
    needs_walker
    body = "## Test changes\n#{CART} :: totals the cart :: ok\n#{PRICE} :: prices an item :: pricing spec v2\n#{PRICE} :: no such test :: some reason\n"
    report = reasons_report(body)

    assert_equal [ CART ], report["unexplained"].map { |s| s["path"] }
    assert_equal [ "#{CART} :: totals the cart :: ok" ], report["invalid_reasons"].map { |r| r["line"] }
    assert_equal [ [ PRICE, "no such test" ] ], report["unused_reasons"].map { |r| r.values_at("path", "title") }
  end

  def test_two_weakened_tests_in_one_file_with_one_explaining_line_leave_exactly_one_unexplained
    needs_walker
    dir = new_repo
    commit_tree(dir, File.join(FIXTURES, "diff_weakened_one_file", "base"))
    commit_tree(dir, File.join(FIXTURES, "diff_weakened_one_file", "head"))
    body = "## Test changes\n#{CART} :: totals the cart :: spec 4.2 drops the second line item\n"
    report = TestSignals.reasons(repo: dir, base: "HEAD~1", head: "HEAD", body: body)

    assert_equal 2, report["weakenings"]
    assert_equal 1, report["explained"]
    assert_equal [ [ CART, "prices an item" ] ], report["unexplained"].map { |s| s.values_at("path", "test") }
  end

  def test_reasons_cli_exits_zero_and_prints_the_documented_json
    needs_walker
    dir = weakened_repo
    body_dir = Dir.mktmpdir
    @dirs << body_dir
    body = File.join(body_dir, "body.md")
    File.write(body, "## Test changes\n#{CART} :: totals the cart :: reason one\n")
    out, _err, status = run_cli("reasons", "--base", "HEAD~1", "--repo", dir, "--body", body, "--json")
    report = JSON.parse(out)

    assert_equal 0, status.exitstatus
    assert_equal %w[version mode status status_reason base head block_found weakenings explained unexplained invalid_reasons unused_reasons unchecked notes], report.keys
    assert_equal 1, report["unexplained"].size
  end

  def test_reasons_cli_needs_base_and_body_and_reads_a_missing_body_as_empty
    assert_equal 2, run_cli("reasons", "--base", "HEAD").last.exitstatus
    assert_equal 2, run_cli("reasons", "--body", "x").last.exitstatus
    needs_walker
    out, _err, status = run_cli("reasons", "--base", "HEAD~1", "--repo", weakened_repo, "--body", "/no/such/body.md", "--json")

    assert_equal 0, status.exitstatus
    assert_includes JSON.parse(out)["notes"], "body file unreadable: /no/such/body.md"
  end

  # --- risk ---------------------------------------------------------------------

  RISKY_CHANGE = "---\nchange_config:\n  test_quality:\n    risky_paths: [\"src/auth/**\", \"**/billing/**\", \"db/migrations/\"]\n---\n\nbody\n"

  def risk_repo(change_md: RISKY_CHANGE, branch: "main", subject: "Add a thing", files: [], base_files: [])
    dir = new_repo
    File.write(File.join(dir, "CHANGE.md"), change_md) if change_md
    File.write(File.join(dir, "README"), "x\n")
    base_files.each do |path|
      FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
      File.write(File.join(dir, path), "base content for #{path}\n")
    end
    GitFixture.git(dir, "add", "-A")
    GitFixture.git(dir, "commit", "-q", "-m", "base")
    GitFixture.git(dir, "checkout", "-q", "-b", branch) unless branch == "main"
    files.each do |path|
      FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
      File.write(File.join(dir, path), "y\n")
    end
    GitFixture.git(dir, "add", "-A")
    GitFixture.git(dir, "commit", "-q", "--allow-empty", "-m", subject)
    dir
  end

  def risk_report(dir, **opts)
    TestSignals.risk(repo: dir, base: "HEAD~1", head: "HEAD", **opts)
  end

  def test_risk_lists_the_changed_paths_that_match_the_declared_globs
    dir = risk_repo(files: [ "src/auth/login.ts", "src/auth/deep/er/login.ts", "web/billing/x/invoice.ts", "billing/top.ts", "db/migrations/2026/001.sql", "src/authz/no.ts", "src/other.ts" ])
    report = risk_report(dir)

    assert_equal %w[billing/top.ts db/migrations/2026/001.sql src/auth/deep/er/login.ts src/auth/login.ts web/billing/x/invoice.ts], report["risky_paths_hit"].sort
    assert_equal [ "src/auth/**", "**/billing/**", "db/migrations/" ], report["risky_paths_declared"]
    assert_equal "ok", report["status"]
    refute report["bug_fix"]
  end

  def test_risk_is_empty_without_a_change_md_or_without_the_field_and_says_so
    [ nil, "---\nchange_config:\n  lanes: {}\n---\n", "no frontmatter\n", "---\nchange_config:\n  test_quality:\n    risky_paths: []\n---\n" ].each do |change_md|
      report = risk_report(risk_repo(change_md:, files: [ "src/auth/x.ts" ]))

      assert_empty report["risky_paths_hit"]
      assert(report["notes"].any? { |n| n.match?(/\Ano risky_paths declared at base [0-9a-f]{7}\z/) }, report["notes"].inspect)
    end
  end

  def test_risk_ignores_a_malformed_field_with_a_note_and_an_unavailable_status
    bad = "---\nchange_config:\n  test_quality:\n    risky_paths: [\"/abs/**\"]\n---\n"
    report = risk_report(risk_repo(change_md: bad, files: [ "abs/x.ts" ]))

    assert_empty report["risky_paths_hit"]
    assert_match(/risky_paths ignored/, report["notes"].join)
    assert_equal "unavailable", report["status"]
  end

  def test_a_rename_or_a_copy_out_of_a_risky_directory_is_still_a_hit
    dir = risk_repo(base_files: [ "src/auth/login.rb" ])
    GitFixture.git(dir, "mv", "src/auth/login.rb", "src/login.rb")
    FileUtils.cp(File.join(dir, "src/login.rb"), File.join(dir, "src/copy.rb"))
    GitFixture.git(dir, "add", "-A")
    GitFixture.git(dir, "commit", "-q", "-m", "move it")

    assert_equal [ "src/auth/login.rb" ], TestSignals.risk(repo: dir, base: "HEAD~1", head: "HEAD")["risky_paths_hit"]
  end

  def glob_hit?(glob, path)
    TestSignals.risky_match?(glob, path)
  end

  def test_risky_glob_matching_rules
    assert glob_hit?("src/auth", "src/auth/a/b.ts")
    assert glob_hit?("src/auth/", "src/auth/a/b.ts")
    assert glob_hit?("src/auth/**", "src/auth/a/b.ts")
    refute glob_hit?("src/auth/**", "src/authz/a.ts")
    refute glob_hit?("src/auth", "src/authz/a.ts")
    assert glob_hit?("./src/auth/**", "src/auth/a.ts")
    assert glob_hit?("**", "any/path/at/all.rb")
    assert glob_hit?("src/auth/**", "src/auth/.secret")
    assert glob_hit?("src/.hidden/**", "src/.hidden/x.rb")
    assert glob_hit?("**/billing/**", "billing/top.ts")
    assert glob_hit?("**/migrations/**", "a/b/migrations/c/d.sql")
    assert glob_hit?("src/*.rb", "src/x.rb")
    refute glob_hit?("src/*.rb", "other/x.rb")
  end

  def test_the_unchanged_file_list_for_a_dotfile_directory_matches
    report = risk_report(risk_repo(change_md: "---\nchange_config:\n  test_quality:\n    risky_paths: [\"./.github/**\"]\n---\n", files: [ ".github/workflows/ci.yml", "README2" ]))

    assert_equal [ ".github/workflows/ci.yml" ], report["risky_paths_hit"]
  end

  def test_the_branch_comes_from_head_not_the_checked_out_branch_and_a_detached_head_is_no_name
    dir = risk_repo(branch: "fix/crash")
    GitFixture.git(dir, "checkout", "-q", "main")

    assert TestSignals.risk(repo: dir, base: "main", head: "fix/crash")["bug_fix"]
    GitFixture.git(dir, "checkout", "-q", "--detach", "fix/crash")

    refute TestSignals.risk(repo: dir, base: "main", head: "HEAD")["bug_fix"]
    sha = GitFixture.git(dir, "rev-parse", "HEAD").to_s.strip

    refute TestSignals.risk(repo: dir, base: "main", head: sha)["bug_fix"]
  end

  def test_risk_reads_the_declaration_at_the_base_not_the_head
    dir = risk_repo(files: [ "src/auth/x.ts" ])
    File.write(File.join(dir, "CHANGE.md"), "---\nchange_config:\n  test_quality:\n    risky_paths: []\n---\n")
    GitFixture.git(dir, "commit", "-q", "-am", "shrink the list")

    assert_equal [ "src/auth/x.ts" ], TestSignals.risk(repo: dir, base: "HEAD~2", head: "HEAD")["risky_paths_hit"]
  end

  def test_bug_fix_comes_from_the_branch_a_commit_subject_or_the_flag
    assert risk_report(risk_repo(branch: "fix/login-crash"))["bug_fix"]
    assert risk_report(risk_repo(subject: "fix(auth): reject empty token"))["bug_fix"]
    assert risk_report(risk_repo(subject: "Fix the cart total"))["bug_fix"]
    forced = risk_report(risk_repo, bug_fix: true)

    assert forced["bug_fix"]
    assert_equal [ "caller passed --bug-fix" ], forced["bug_fix_reasons"]
  end

  def test_bugfix_and_hotfix_branches_and_a_nested_fix_segment_count
    assert risk_report(risk_repo(branch: "bugfix/cart"))["bug_fix"]
    assert risk_report(risk_repo(branch: "team/hotfix-12"))["bug_fix"]
    assert risk_report(risk_repo(branch: "alice/fix-login"))["bug_fix"]
    assert risk_report(risk_repo(subject: "fixes #12"))["bug_fix"]
  end

  def test_a_name_that_only_starts_with_the_letters_fix_is_not_a_bug_fix
    refute risk_report(risk_repo(branch: "fixtures-refresh", subject: "fixture data and prefix handling"))["bug_fix"]
    refute risk_report(risk_repo(subject: "Add a prefix"))["bug_fix"]
    refute risk_report(risk_repo(subject: "fixup! tidy the cart"))["bug_fix"]
  end

  def test_the_risk_cli_exits_zero_with_the_documented_json_and_two_on_misuse
    dir = risk_repo(branch: "fix-bug", files: [ "src/auth/x.ts" ])
    out, _err, status = run_cli("risk", "--base", "HEAD~1", "--repo", dir, "--json")
    report = JSON.parse(out)

    assert_equal 0, status.exitstatus
    assert_equal %w[version mode status status_reason base head bug_fix bug_fix_reasons risky_paths_declared risky_paths_hit notes], report.keys
    assert_equal [ "src/auth/x.ts" ], report["risky_paths_hit"]
    text, = run_cli("risk", "--base", "HEAD~1", "--repo", dir)

    assert_match(/bug_fix true, 1 risky paths hit/, text)
    assert_equal 2, run_cli("risk").last.exitstatus
    assert_equal 0, run_cli("risk", "--base", "HEAD~1", "--repo", dir, "--bug-fix").last.exitstatus
  end
end
