# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "yaml"
require "stringio"
require "fileutils"
require_relative "../scripts/change_testcases_migrate"
require_relative "../scripts/incident_report"
require_relative "../scripts/overnight_plan"

# The deterministic half of cf:testcases migrate: the per-case manifest, the
# spec map and assertion floor, the base-versus-head parity table, the mutation
# spot-check, the overlay guard and the release N+1 manifest gate.
class ChangeTestcasesMigrateTest < Minitest::Test
  M = ChangeTestcasesMigrate

  SUITE = {
    "suite" => "checkout", "suite_version" => 3,
    "cases" => [
      { "id" => "happy", "tags" => %w[smoke read-only], "acceptance" => "A guest reaches the confirmation page.",
        "steps" => [ { "goto" => "/products" }, { "click" => "[data-test=add]" },
                     { "expect_text" => { "selector" => "[data-test=count]", "equals" => "1" } },
                     { "expect_url" => { "contains" => "/confirmation" } } ] },
      { "id" => "admin", "tags" => %w[admin], "persona" => "admin", "acceptance" => "Admin sees users.",
        "quarantined" => true, "quarantine_reason" => "flaky gateway", "quarantine_until" => "2099-01-01",
        "steps" => [ { "goto" => "/users" }, { "expect_visible" => "table.users" } ] }
    ]
  }.freeze

  def setup
    @dir = Dir.mktmpdir
    @suite_path = File.join(@dir, "checkout.cf-testcases.yml")
    File.write(@suite_path, YAML.dump(SUITE))
    @set = ChangeSuiteSet.load([ "*.cf-testcases.yml" ], @dir)
    @lane = ChangeConfig::LaneConfig.new("testcases", { "suites" => [ "*.cf-testcases.yml" ],
                                                         "personas" => { "admin" => { "login_url" => "/login", "email_env" => "A_EMAIL", "password_env" => "A_PASS" } } }, @dir)
  end

  def teardown = FileUtils.remove_entry(@dir)

  def manifest = M.manifest(@set, @lane)

  def spec_text(happy_expects: 2, admin_expects: 1, happy_key: "checkout#happy", admin_key: "checkout#admin")
    happy = (1..happy_expects).map { "    await expect(page.locator('[data-test=count]')).toHaveText('1')" }.join("\n")
    admin = (1..admin_expects).map { "    await expect(page.locator('table.users')).toBeVisible()" }.join("\n")
    <<~TS
      import { test, expect } from './support/test'
      // expect(page) in a comment never counts
      test('A guest reaches the confirmation page. @smoke @readonly', { annotation: [{ type: 'cf-case', description: '#{happy_key}' }] }, async ({ page }) => {
          await page.goto('/products')
          await page.locator('[data-test=add]').click()
      #{happy}
      })
      test('Admin sees users. @admin', { annotation: [{ type: 'cf-case', description: '#{admin_key}' }] }, async ({ page }) => {
          await page.goto('/users')
      #{admin}
      })
    TS
  end

  def write_spec(text = spec_text)
    path = File.join(@dir, "checkout.spec.ts")
    File.write(path, text)
    path
  end

  # --- manifest ----------------------------------------------------------------

  def test_manifest_has_one_entry_per_case_with_title_tokens_and_counts
    cases = manifest["cases"]

    assert_equal %w[checkout#happy checkout#admin], cases.map { |c| c["case_key"] }
    happy = cases.first
    assert_equal "A guest reaches the confirmation page. @smoke @read-only", happy["title"]
    assert_equal 2, happy["expects"]
    assert_equal 4, happy["steps"]
    assert happy["readonly"]
    assert_equal "e2e/cf/checkout.spec.ts", happy["spec_file"]
    assert_equal [ "[data-test=add]", "[data-test=count]" ], happy["selectors"].map { |s| s["selector"] }
  end

  def test_manifest_carries_the_quarantine_annotation_and_personas_as_storage_state
    admin = manifest["cases"].last
    assert_equal "2099-01-01", admin["quarantine"]["until"]
    assert_includes admin["quarantine"]["annotation"], "until=2099-01-01"
    assert_includes admin["quarantine"]["annotation"], "type: 'quarantine'"

    persona = manifest["personas"].first
    assert_equal "admin", persona["name"]
    assert_equal "e2e/cf/.auth/admin.json", persona["storage_state"]
    assert_equal "A_EMAIL", persona["email_env"]
    assert persona["declared"]
  end

  def test_manifest_includes_the_default_persona_when_a_case_uses_the_default_login
    lane = ChangeConfig::LaneConfig.new("testcases", { "suites" => [ "*.cf-testcases.yml" ],
                                                        "auth" => { "login_url" => "/signin", "email_env" => "D_EMAIL", "password_env" => "D_PASS" },
                                                        "personas" => { "admin" => { "login_url" => "/login" } } }, @dir)
    personas = M.manifest(@set, lane)["personas"]
    default = personas.find { |p| p["name"] == "default" }
    refute_nil default, "default-auth cases need a storageState setup entry"
    assert_equal "e2e/cf/.auth/default.json", default["storage_state"]
    assert_equal "D_EMAIL", default["email_env"]
    assert default["declared"]
    assert_equal %w[default admin], personas.map { |p| p["name"] }
    assert_equal %w[admin], manifest["personas"].map { |p| p["name"] }, "no lane auth, no default entry"
  end

  def test_mutate_spec_finds_the_second_of_two_tests_with_the_same_title
    text = <<~TS
      test.describe('guest', () => {
        test('Loads', { annotation: [{ type: 'cf-case', description: 'checkout#happy' }] }, async ({ page }) => {
          await page.locator('.same').click()
        })
      })
      test.describe('admin', () => {
        // test('Loads', in a comment
        test('Loads', { annotation: [{ type: 'cf-case', description: 'checkout#admin' }] }, async ({ page }) => {
          await page.locator('.same').click()
        })
      })
    TS
    path = write_spec(text)
    mutated, selector = M.mutate_spec(path, "checkout#admin")
    assert_equal ".same", selector
    assert_equal 1, mutated.scan("cf-mutant-absent").size
    assert_operator mutated.index("cf-mutant-absent"), :>, mutated.index("checkout#admin"), "the admin test is the one mutated"
    first, = M.mutate_spec(path, "checkout#happy")
    assert_operator first.index("cf-mutant-absent"), :<, first.index("checkout#admin")
  end

  # --- spec map and assertion floor ----------------------------------------------

  def test_a_complete_one_to_one_map_with_enough_assertions_passes
    result = M.check_specs(manifest, [ write_spec ])

    assert result["ok"], result["problems"].inspect
    assert result["cases"].all? { |row| row["mapped"] && row["assertions_ok"] }
    assert_equal 2, result["cases"].first["expects_spec"], "comment text is not counted"
  end

  def test_a_case_with_no_test_fails_the_map
    path = write_spec(spec_text.sub("'checkout#admin'", "'checkout#other'"))
    result = M.check_specs(manifest, [ path ])

    refute result["ok"]
    assert(result["problems"].any? { |p| p.include?("checkout#admin has no spec test") })
    assert(result["problems"].any? { |p| p.include?("checkout#other (") && p.include?("names no manifest case") })
  end

  def test_two_tests_for_one_case_fail_the_map
    path = write_spec(spec_text(admin_key: "checkout#happy"))
    result = M.check_specs(manifest, [ path ])

    assert(result["problems"].any? { |p| p.include?("checkout#happy maps to 2 spec tests") })
  end

  def test_fewer_assertions_than_expect_steps_fails_the_floor
    result = M.check_specs(manifest, [ write_spec(spec_text(happy_expects: 1)) ])

    refute result["ok"]
    assert(result["problems"].any? { |p| p.include?("asserts 1 time(s), fewer than the case's 2") })
    refute result["cases"].first["assertions_ok"]
  end

  # --- normalized results ---------------------------------------------------------

  def report(tests)
    { "suites" => [ { "title" => "f", "specs" => [], "suites" => [ { "title" => "d", "specs" => tests.map { |t| { "title" => "t", "tests" => [ t ] } } } ] } ] }
  end

  def pw_test(key, status, results: [])
    { "annotations" => [ { "type" => "cf-case", "description" => key } ], "status" => status, "results" => results }
  end

  def test_pw_results_map_statuses_by_case_annotation
    out = M.pw_results(report([ pw_test("a#1", "expected"), pw_test("a#2", "unexpected"), pw_test("a#3", "flaky"),
                                pw_test("a#4", "skipped"), pw_test("a#5", "expected", results: [ { "status" => "interrupted" } ]),
                                pw_test("a#1", "expected"), { "annotations" => [], "status" => "expected" } ]))

    assert_equal({ "a#1" => "duplicate", "a#2" => "fail", "a#3" => "pass", "a#4" => "skipped", "a#5" => "incomplete" }, out)
  end

  def test_yaml_results_read_case_results_jsonl
    path = File.join(@dir, "case-results.jsonl")
    File.write(path, [ { "key" => "checkout/happy", "status" => "pass" }, { "key" => "checkout/admin", "status" => "auth_interrupted" },
                       { "key" => "checkout/x", "status" => "skipped" }, { "key" => "bad", "status" => "pass" } ].map(&:to_json).join("\n"))

    assert_equal({ "checkout#happy" => "pass", "checkout#admin" => "incomplete", "checkout#x" => "skipped" }, M.yaml_results(path))
  end

  # --- parity -----------------------------------------------------------------------

  def doc(results, revision: "abc", reset: true) = M.results_doc(runner: "r", revision: revision, reset: reset, results: results)

  def all_pass = { "checkout#happy" => "pass", "checkout#admin" => "pass" }

  def docs(base: all_pass, head: all_pass, pw_base: base, pw_head: head, rev: "abc")
    { "yaml_base" => doc(base, revision: rev), "yaml_head" => doc(head, revision: "def"),
      "pw_base" => doc(pw_base, revision: rev), "pw_head" => doc(pw_head, revision: "def") }
  end

  def mutations(yaml: "fail", pw: "fail")
    manifest["cases"].to_h { |c| [ c["case_key"], { "yaml" => yaml, "pw" => pw } ] }
  end

  def spec_check = M.check_specs(manifest, [ write_spec ])

  def parity(docs_hash = docs, muts = mutations) = M.parity(manifest, spec_check, docs_hash, muts)

  def test_identical_verdicts_with_failing_mutations_are_migrated
    result = parity

    assert result["migrated"]
    assert result["rows"].all? { |row| row.verdict == "proven" }
  end

  def test_a_base_fail_in_both_runners_is_still_parity_when_the_head_passes
    base = { "checkout#happy" => "fail", "checkout#admin" => "pass" }

    assert parity(docs(base: base))["migrated"]
  end

  def test_differing_verdicts_are_a_mismatch
    result = parity(docs(pw_head: { "checkout#happy" => "fail", "checkout#admin" => "pass" }))

    refute result["migrated"]
    assert_equal "mismatch", result["rows"].first.verdict
    assert_match(/head verdicts differ/, result["rows"].first.why)
  end

  def test_a_skipped_or_missing_case_is_unproven_not_passing
    skipped = all_pass.merge("checkout#admin" => "skipped")
    result = parity(docs(pw_head: skipped, head: skipped))

    refute result["migrated"]
    assert_equal "unproven", result["rows"].last.verdict
    assert_match(/pw_head=skipped/, result["rows"].last.why)

    missing = parity(docs(pw_base: { "checkout#happy" => "pass" }))
    assert_match(/pw_base=missing/, missing["rows"].last.why)
  end

  def test_a_mutation_that_still_passes_marks_the_case_unproven
    muts = mutations.merge("checkout#happy" => { "yaml" => "fail", "pw" => "pass" })
    result = parity(docs, muts)

    refute result["migrated"]
    assert_equal "unproven", result["rows"].first.verdict
    assert_match(/mutation/, result["rows"].first.why)
  end

  def test_no_mutation_record_leaves_every_case_unproven
    result = parity(docs, {})

    refute result["migrated"]
    assert(result["rows"].all? { |row| row.cells["mutation_pw"] == "not run" })
  end

  def test_a_case_with_no_one_to_one_mapping_is_unmapped
    path = write_spec(spec_text.sub("'checkout#admin'", "'checkout#other'"))
    result = M.parity(manifest, M.check_specs(manifest, [ path ]), docs, mutations)

    refute result["migrated"]
    assert_equal "unmapped", result["rows"].last.verdict
    refute_empty result["extras"], "an extra mapping fails parity too"
  end

  def test_one_test_carrying_two_cases_is_never_migrated
    both = spec_text.sub("{ type: 'cf-case', description: 'checkout#happy' }", "{ type: 'cf-case', description: 'checkout#happy' }, { type: 'cf-case', description: 'checkout#admin' }")
    path = write_spec(both.sub(/^test\('Admin sees users.*?^\}\)\n/m, ""))
    check = M.check_specs(manifest, [ path ])
    result = M.parity(manifest, check, docs, mutations)

    refute check["ok"]
    refute result["migrated"]
    assert(result["rows"].none? { |row| row.verdict == "proven" })
  end

  def test_a_test_block_ends_at_its_own_closing_paren_not_the_next_hook
    path = File.join(@dir, "hook.spec.ts")
    File.write(path, <<~TS)
      test('Status @readonly', async ({ page }) => {
        await page.goto('/status (v2)')
      })
      test.describe('admin', () => {
        test.beforeEach(async ({ page }) => { await page.goto('/admin') })
      })
    TS
    blocks = M.spec_blocks(path)

    assert_equal 1, blocks.size
    refute_includes blocks.first.body, "/admin"
    assert_equal [ "/status (v2)" ], IncidentReport::Capture.allowed_routes([ path ])
  end

  def test_fewer_assertions_make_the_case_unproven
    result = M.parity(manifest, M.check_specs(manifest, [ write_spec(spec_text(happy_expects: 1)) ]), docs, mutations)

    assert_equal "unproven", result["rows"].first.verdict
  end

  def test_the_two_runners_must_share_a_revision_and_reset_data
    split = docs
    split["pw_base"] = doc(all_pass, revision: "zzz")
    result = parity(split)
    refute result["migrated"]
    assert_includes result["harness"], "base: the two runners ran against different app revisions"

    unreset = docs
    unreset["yaml_head"] = doc(all_pass, revision: "def", reset: false)
    assert_includes parity(unreset)["harness"], "yaml_head: data was not reset before this runner"

    blank = docs
    blank["pw_head"] = doc(all_pass, revision: "")
    assert_includes parity(blank)["harness"], "pw_head: no app revision recorded"
  end

  def test_the_parity_table_names_every_case_and_the_result
    markdown = M.parity_markdown(parity(docs, {}), base_rev: "abc", head_rev: "def")

    assert_includes markdown, "NOT MIGRATED"
    assert_includes markdown, "| checkout#happy | pass | pass | pass | pass | not run | not run | unproven |"
    assert_includes M.parity_markdown(parity, base_rev: "abc", head_rev: "def"), "MIGRATED, every case proven"
  end

  # --- mutation -----------------------------------------------------------------------

  def test_mutate_yaml_breaks_the_first_selector_of_the_named_case_only
    text, selector = M.mutate_yaml(@suite_path, "happy")
    mutated = YAML.safe_load(text)

    assert_equal "[data-test=add]", selector
    assert_equal "#cf-mutant-absent :is([data-test=add])", mutated["cases"][0]["steps"][1]["click"]
    assert_equal "table.users", mutated["cases"][1]["steps"][1]["expect_visible"], "other cases are untouched"
    assert_equal SUITE["cases"][0]["steps"][1], YAML.safe_load(File.read(@suite_path))["cases"][0]["steps"][1], "the source is never rewritten"
  end

  def test_mutate_yaml_reports_a_case_with_no_mutable_selector
    File.write(@suite_path, YAML.dump("suite" => "s", "cases" => [ { "id" => "nav", "acceptance" => "x", "steps" => [ { "goto" => "/" }, { "expect_url" => { "contains" => "/" } } ] } ]))

    assert_equal [ nil, nil ], M.mutate_yaml(@suite_path, "nav")
    assert_raises(M::Error) { M.mutate_yaml(@suite_path, "nope") }
  end

  def test_mutate_spec_breaks_the_first_locator_inside_the_annotated_test
    path = write_spec
    text, selector = M.mutate_spec(path, "checkout#admin")

    assert_equal "table.users", selector
    assert_includes text, "locator('#cf-mutant-absent :is(table.users)')"
    assert_includes text, "locator('[data-test=add]')", "the other test keeps its selector"
    assert_raises(M::Error) { M.mutate_spec(path, "checkout#none") }
  end

  # --- overlay ------------------------------------------------------------------------

  def test_overlay_copies_new_files_and_refuses_to_change_app_files
    from = File.join(@dir, "from")
    to = File.join(@dir, "to")
    FileUtils.mkdir_p([ File.join(from, "e2e/cf"), File.join(to, "src") ])
    File.write(File.join(from, "e2e/cf/a.spec.ts"), "spec")
    File.write(File.join(from, "src.ts"), "generated")
    File.write(File.join(to, "src.ts"), "application code")

    assert_equal [ "e2e/cf/a.spec.ts" ], M.overlay(from, to, [ "e2e/cf" ])
    assert_equal "spec", File.read(File.join(to, "e2e/cf/a.spec.ts"))
    assert_equal [ "e2e/cf/a.spec.ts" ], M.overlay(from, to, [ "e2e/cf" ]), "an identical file is fine"
    err = assert_raises(M::Error) { M.overlay(from, to, [ "src.ts" ]) }
    assert_match(/refusing to overwrite src.ts/, err.message)
    assert_equal "application code", File.read(File.join(to, "src.ts"))
    assert_raises(M::Error) { M.overlay(from, to, [ "../escape" ]) }
    assert_raises(M::Error) { M.overlay(from, to, [ "missing" ]) }
  end

  # --- release N+1 gate -----------------------------------------------------------------

  def good_manifest(overrides = {})
    consumers = M::CONSUMERS.to_h { |name| [ name, { "status" => "migrated", "pr" => "https://x/pull/1", "evidence" => "p.md" } ] }
    { "removal_version" => "0.62.0", "consumers" => consumers.merge(overrides) }
  end

  def test_manifest_check_passes_only_when_every_consumer_is_migrated_or_waived
    assert_empty M.manifest_problems(good_manifest)
    assert_empty M.manifest_problems(good_manifest("consumer-3" => { "status" => "waived", "waiver" => "rcpt-1" }))
  end

  def test_manifest_check_fails_on_missing_unknown_pending_and_incomplete_entries
    doc = good_manifest("consumer-1" => { "status" => "pending" }, "consumer-2" => { "status" => "migrated", "pr" => "x" },
                        "consumer-3" => { "status" => "waived" }, "consumer-4" => { "status" => "done" }, "consumer-9" => { "status" => "pending" })
    doc["consumers"].delete("consumer-5")
    problems = M.manifest_problems(doc)

    assert_includes problems, "consumer-1: still pending"
    assert_includes problems, "consumer-2: migrated needs evidence"
    assert_includes problems, "consumer-3: waived needs a waiver receipt id"
    assert(problems.any? { |p| p.start_with?("consumer-4: status") })
    assert_includes problems, "consumer-5: missing entry"
    assert_includes problems, "consumer-9: unknown consumer"
    assert_includes M.manifest_problems(good_manifest.merge("removal_version" => "soon")).first, "removal_version"
  end

  def test_the_real_manifest_names_the_constant_and_exactly_the_six_consumers
    doc = YAML.safe_load(File.read(M::MIGRATION_MANIFEST))

    assert_equal ChangeSuite::REMOVAL_VERSION, doc["removal_version"]
    assert_equal M::CONSUMERS, doc["consumers"].keys
    assert(doc["consumers"].values.all? { |entry| M::CONSUMER_STATUSES.include?(entry["status"]) })
    refute_match(/https?:\/\/|github\.com/, File.read(M::MIGRATION_MANIFEST).lines.reject { |l| l.start_with?("#") }.join, "no real repo identity lives here")
  end

  # --- CLI -------------------------------------------------------------------------------

  def cli(*args)
    out = StringIO.new
    err = StringIO.new
    code = M.run(args, out: out, err: err)
    [ code, out.string, err.string ]
  end

  def test_manifest_check_exits_nonzero_on_the_pending_real_file_and_zero_on_a_good_one
    code, _out, err = cli("manifest-check")
    assert_equal 1, code
    assert_match(/consumer-1: still pending/, err)

    good = File.join(@dir, "good.yml")
    File.write(good, YAML.dump(good_manifest))
    assert_equal 0, cli("manifest-check", "--file", good).first
  end

  def test_cli_pipeline_from_manifest_to_parity_table
    File.write(File.join(@dir, "CHANGE.md"), "---\nchange_config:\n  project: demo\n  lanes:\n    testcases:\n      suites: [ '*.cf-testcases.yml' ]\n---\nbody\n")
    man = File.join(@dir, "manifest.json")
    assert_equal 0, cli("manifest", "--config", File.join(@dir, "CHANGE.md"), "--out", man).first
    assert_equal 2, JSON.parse(File.read(man))["cases"].size

    checked = File.join(@dir, "spec-check.json")
    assert_equal 0, cli("check-specs", "--manifest", man, "--spec", write_spec, "--out", checked).first

    files = %w[yaml-base yaml-head pw-base pw-head].to_h { |name| [ name, File.join(@dir, "#{name}.json") ] }
    files.each_value do |path|
      File.write(path, JSON.generate(doc(all_pass, revision: path.include?("base") ? "abc" : "def")))
    end
    muts = File.join(@dir, "mut.json")
    %w[checkout#happy checkout#admin].each do |key|
      %w[yaml pw].each do |runner|
        File.write(File.join(@dir, "run.json"), JSON.generate(doc({ key => "fail" })))
        assert_equal 0, cli("record-mutation", "--runner", runner, "--results", File.join(@dir, "run.json"), "--case", key, "--into", muts).first
      end
    end

    args = [ "parity", "--manifest", man, "--spec-check", checked, "--yaml-base", files["yaml-base"], "--yaml-head", files["yaml-head"],
             "--pw-base", files["pw-base"], "--pw-head", files["pw-head"], "--mutations", muts, "--out", File.join(@dir, "out") ]
    code, out, = cli(*args)

    assert_equal 0, code
    assert_includes out, "MIGRATED"
    assert_includes File.read(File.join(@dir, "out", "migration-parity.md")), "checkout#admin"
    assert_equal 1, cli(*args[0...-4], "--out", File.join(@dir, "out2")).first, "no mutation record leaves cases unproven"
  end

  def test_cli_rejects_unknown_commands_and_missing_options
    assert_equal 2, cli("nope").first
    code, _out, err = cli("parity")
    assert_equal 2, code
    assert_match(/missing --manifest/, err)
  end

  def test_cli_mutate_writes_a_scratch_copy_and_never_the_source
    scratch = File.join(@dir, "scratch", "mut.yml")
    code, out, = cli("mutate", "--kind", "yaml", "--file", @suite_path, "--case", "happy", "--out", scratch)

    assert_equal 0, code
    assert_equal true, JSON.parse(out)["mutated"]
    assert_includes File.read(scratch), "cf-mutant-absent"
    assert_equal 2, cli("mutate", "--kind", "yaml", "--file", @suite_path, "--case", "happy", "--out", @suite_path).first
  end

  # --- Playwright mode consumers (E7) ---------------------------------------------------

  def test_incident_capture_allows_only_routes_of_readonly_tagged_playwright_tests
    path = File.join(@dir, "ro.spec.ts")
    File.write(path, <<~TS)
      test('Status page loads @readonly', async ({ page }) => {
        await page.goto('/status')
        await page.goto("https://app.example.test/pricing?plan=a")
      })
      test('Admin deletes a user', async ({ page }) => {
        await page.goto('/admin')
      })
    TS

    assert_equal [ "/status", "/pricing?plan=a" ], IncidentReport::Capture.allowed_routes([ path ])
  end

  def test_overnight_smoke_selects_the_readonly_tag_in_playwright_mode
    assert_equal "/cf:testcases --grep @readonly ", OvernightPlan.smoke_command(true)
    assert_equal "/cf:testcases --suite overnight-smoke ", OvernightPlan.smoke_command(false)

    pw = File.join(@dir, "pw")
    FileUtils.mkdir_p(pw)
    File.write(File.join(pw, "CHANGE.md"), "---\nchange_config:\n  project: demo\n  lanes:\n    testcases:\n      mode: playwright\n---\nbody\n")
    assert OvernightPlan.playwright_mode?(pw)
    refute OvernightPlan.playwright_mode?(@dir)
  end

  def test_the_removal_version_is_one_x_y_z_and_the_message_names_it
    assert_match(/\A\d+\.\d+\.\d+\z/, ChangeSuite::REMOVAL_VERSION)
    message = ChangeSuite.deprecation_message("a.cf-testcases.yml")
    assert_includes message, "removed in #{ChangeSuite::REMOVAL_VERSION}"
    assert_includes message, "cf:testcases migrate"
  end
end
