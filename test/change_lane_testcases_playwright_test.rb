# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "yaml"
require "date"
require_relative "../scripts/change_config"
require_relative "../scripts/change_lane_testcases"
require_relative "../scripts/change_testcases_report"

# The testcases lane in `mode: playwright`: the normalization table, the
# trust and Chromium refusals, dated quarantine, and the history the lane
# feeds. Every row of the plan's table has a canned reporter fixture under
# test/fixtures/playwright/; no Node and no container runs here.
class ChangeLaneTestcasesPlaywrightTest < Minitest::Test
  Lane = ChangeLaneTestcasesPlaywright
  FIXTURES = File.expand_path("fixtures/playwright", __dir__)
  TODAY = Date.new(2026, 11, 28)
  Ctx = Struct.new(:network, :target_url, :browserless, :evidence_dir, :run_id, :commit)

  def setup
    @root = File.realpath(Dir.mktmpdir("cf-pw-test"))
    FileUtils.mkdir_p(File.join(@root, "e2e"))
    FileUtils.mkdir_p(File.join(@root, "node_modules", "@playwright", "test"))
    File.write(File.join(@root, "playwright.config.ts"), "export default {}\n")
    File.write(File.join(@root, "e2e", "home.spec.ts"), "// spec\n")
    File.write(File.join(@root, "node_modules", "@playwright", "test", "package.json"), JSON.generate("version" => "1.49.1"))
    @calls = []
    @browsers = 0
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURES, name)).gsub("__ROOT__", @root))
  end

  def process(code = 0, stderr: "", timed_out: false)
    Lane::ProcessResult.new(stdout: "", stderr: stderr, exit_code: code, timed_out: timed_out)
  end

  def verdict(name, code = nil, **opts)
    report = fixture(name)
    code ||= report.dig("stats", "unexpected").to_i.positive? ? 1 : 0
    Lane.normalize(report, process(code, **opts), today: TODAY, root: @root)
  end

  def checks(verdict) = verdict.problems.map { |problem| problem[:check] }

  def kinds(verdict) = verdict.rows.to_h { |row| [ row.titles.join(" > "), row.kind ] }

  # The runner seam: answers the probe pass and the real run from fixtures.
  def runner(probe: "probe_chromium.json", report: "pass.json", code: nil, list_code: 0)
    lambda do |argv, env:, chdir:, timeout_s:|
      @calls << { argv: argv, env: env, chdir: chdir, timeout_s: timeout_s }
      if env["CF_PROBE_OUT"]
        File.write(env["CF_PROBE_OUT"], File.read(File.join(FIXTURES, probe)).gsub("__ROOT__", @root)) if probe
        process(list_code)
      else
        File.write(env["PLAYWRIGHT_JSON_OUTPUT_NAME"], File.read(File.join(FIXTURES, report)).gsub("__ROOT__", @root)) if report
        data = report && fixture(report)
        process(code || (data && data.dig("stats", "unexpected").to_i.positive? ? 1 : 0))
      end
    end
  end

  def browser
    lambda do |&block|
      @browsers += 1
      block.call("ws://127.0.0.1:9999?token=t")
    end
  end

  def lane(raw = {}, runner_seam: runner, evidence: nil)
    config = ChangeConfig::LaneConfig.new(
      "testcases",
      { "mode" => "playwright", "trust_paths" => [ "playwright.config.ts", "e2e/" ] }.merge(raw), @root
    )
    ctx = Ctx.new(nil, "http://host.docker.internal:3000", nil, evidence, "run-1", "abc123")
    Lane.new(config, ctx, runner: runner_seam, browser: browser, today: TODAY)
  end

  def by_check(findings) = findings.to_h { |finding| [ finding.check, finding ] }

  # --- the table, one fixture per row ------------------------------------------

  def test_all_passing_run_passes
    result = verdict("pass.json")
    assert_empty result.problems
    assert_equal({ "loads the page" => :pass, "heading > shows the product name" => :pass }, kinds(result))
  end

  def test_exit_nonzero_with_no_failing_test_is_a_runner_error
    result = verdict("all_green.json", 1, stderr: "Error: webServer exited early\n")
    assert_equal [ "runner error" ], checks(result)
    assert_includes result.problems.first[:detail], "webServer exited early"
  end

  def test_reporter_errors_fail_one_finding_each
    result = verdict("reporter_errors.json", 1)
    assert_equal [ "reporter error" ], checks(result)
    assert_includes result.problems.first[:detail], "globalSetup failed"
  end

  def test_missing_empty_or_unparseable_json_fails
    [ nil, "", [], { "no" => "suites" } ].each do |report|
      result = Lane.normalize(report, process(1, stderr: "boom"), today: TODAY, root: @root)
      assert_equal [ "unparseable reporter output" ], checks(result), report.inspect
    end
  end

  def test_interrupted_and_never_started_tests_fail_as_incomplete
    result = verdict("interrupted.json", 1)
    assert_includes checks(result), "incomplete run"
    assert_equal({ "quick" => :pass, "long" => :interrupted, "never started" => :not_run }, kinds(result))
  end

  def test_a_timed_out_test_fails_as_incomplete
    result = verdict("timed_out.json", 1)
    assert_includes checks(result), "incomplete run"
    assert_equal :timed_out, kinds(result)["hangs"]
  end

  def test_the_lane_deadline_fails_as_incomplete
    result = Lane.normalize(fixture("pass.json"), process(nil, timed_out: true), today: TODAY, root: @root)
    assert_includes checks(result), "incomplete run"
  end

  def test_zero_tests_after_grep_is_an_empty_selection
    assert_equal [ "empty selection" ], checks(verdict("zero_tests.json"))
  end

  def test_a_test_fail_that_failed_passes_and_one_that_passed_fails
    ok = verdict("expected_fail.json")
    assert_empty ok.problems
    assert_equal :pass, kinds(ok)["known bug"]

    bad = verdict("unexpected_pass.json")
    assert_equal :unexpected_pass, kinds(bad)["known bug"]
    assert_equal "fail", bad.rows.find { |row| row.titles == [ "known bug" ] }.status
  end

  def test_skipped_tests_are_not_counted_but_listed
    result = verdict("quarantined.json")
    assert_equal 2, result.rows.size
    skipped = verdict("all_skipped.json")
    assert(skipped.rows.none?(&:executed?))
  end

  def test_every_test_skipped_is_nothing_executed
    assert_equal [ "nothing executed" ], checks(verdict("all_skipped.json"))
  end

  def test_no_executed_test_passing_fails_the_floor
    assert_equal [ "no passing test" ], checks(verdict("no_passing.json"))
  end

  def test_flaky_passes_and_is_recorded_with_its_attempts
    result = verdict("flaky.json")
    assert_empty result.problems
    row = result.rows.first
    assert_equal :flaky, row.kind
    assert_equal "pass", row.status
    assert_equal 2, row.attempts
  end

  def test_live_quarantine_on_a_failing_test_passes_with_a_note
    findings = lane.send(:findings_for, verdict("quarantined.json"))
    avatar = findings.find { |finding| finding.check.start_with?("uploads an avatar") }
    assert avatar.pass?
    assert_includes avatar.detail, "quarantined until 2099-12-31"
    assert_includes avatar.detail, "avatar CDN is flaky"
  end

  def test_expired_or_unparseable_quarantine_counts_the_real_result
    findings = lane.send(:findings_for, verdict("expired_quarantine.json"))
    real = findings.select { |finding| finding.fail? }.map(&:check)
    assert_equal [ "uploads an avatar [chromium]", "resets a password [chromium]" ], real
    warns = findings.select { |finding| finding.status == "warn" }
    assert_equal 2, warns.size
    assert(warns.any? { |finding| finding.detail.include?("expired 2020-01-01") })
    assert(warns.any? { |finding| finding.detail.include?("missing or not YYYY-MM-DD") })
  end

  def test_quarantine_expires_today
    report = fixture("quarantined.json")
    report["suites"][0]["specs"][0]["tests"][0]["annotations"][0]["description"] = "known; until=#{TODAY.iso8601}"
    result = Lane.normalize(report, process(1), today: TODAY, root: @root)
    assert_equal :expired, result.rows.first.quarantine
  end

  # --- identity ------------------------------------------------------------------

  def test_identity_is_project_file_and_title_path
    result = verdict("identity.json", 1)
    ids = result.rows.map(&:id)
    assert_equal ids.uniq, ids
    assert_includes ids, "chromium :: e2e/multi.spec.ts :: renders"
    assert_includes ids, "chromium-mobile :: e2e/multi.spec.ts :: renders"
    assert_includes ids, "chromium :: e2e/multi.spec.ts :: sorts by price"
    assert_includes ids, "chromium :: e2e/multi.spec.ts :: sorts by name"
    assert_includes ids, "chromium :: e2e/multi.spec.ts :: twice"
    assert_includes ids, "chromium :: e2e/multi.spec.ts :: twice (#2)"
  end

  def test_retries_aggregate_into_one_result
    result = verdict("identity.json", 1)
    retried = result.rows.find { |row| row.titles == [ "retried to failure" ] }
    assert_equal 3, retried.attempts
    assert_equal 330, retried.duration_ms
    assert_equal 1, result.rows.count { |row| row.titles == [ "retried to failure" ] }
    assert_includes retried.error, "third"
  end

  # --- findings ------------------------------------------------------------------

  def test_failure_detail_is_stripped_redacted_and_located
    findings = lane.send(:findings_for, verdict("fail.json"))
    failing = findings.find(&:fail?)
    assert_equal "submits the order [chromium]", failing.check
    assert_equal "e2e/checkout.spec.ts:5", failing.location
    refute_match(/\e\[/, failing.detail)
    refute_includes failing.detail, "abc123secret"
    assert_equal "high", failing.severity
  end

  # --- run, end to end with the seams --------------------------------------------

  def test_a_green_run_exports_the_endpoint_and_base_url
    findings = lane.run
    assert(findings.all?(&:pass?), findings.map(&:detail).inspect)
    real = @calls.last
    assert_equal "ws://127.0.0.1:9999?token=t", real[:env]["CF_BROWSER_WS"]
    assert_equal "http://host.docker.internal:3000", real[:env]["CF_BASE_URL"]
    assert_equal @root, real[:chdir]
    assert_equal %w[npx --no-install playwright test --config], real[:argv].first(5)
    assert_includes real[:argv], "--reporter=json"
    refute_includes real[:argv], "--grep"
    assert_equal 1, @browsers
  end

  def test_grep_is_passed_to_both_passes
    lane({ "playwright" => { "grep" => "@gate" } }).run
    @calls.each do |call|
      index = call[:argv].index("--grep")
      assert index, call[:argv].inspect
      assert_equal "@gate", call[:argv][index + 1]
    end
  end

  # `change_run.rb testcases --grep` (cf:testcases --verify-fix) narrows one run
  # and wins over the config's own grep.
  def test_the_invocation_grep_overrides_the_configured_one
    subject = lane({ "playwright" => { "grep" => "@gate" } })
    ctx = subject.instance_variable_get(:@context)
    ctx.define_singleton_method(:grep_select) { "@readonly" }
    subject.run

    @calls.each { |call| assert_equal "@readonly", call[:argv][call[:argv].index("--grep") + 1] }
  end

  def test_a_custom_config_path_is_used
    FileUtils.mkdir_p(File.join(@root, "e2e"))
    File.write(File.join(@root, "e2e", "pw.config.ts"), "export default {}\n")
    lane({ "playwright" => { "config" => "e2e/pw.config.ts" } }).run
    index = @calls.last[:argv].index("--config")
    assert_equal File.join(@root, "e2e", "pw.config.ts"), @calls.last[:argv][index + 1]
  end

  def test_missing_trust_paths_refuses_before_any_node
    result = lane({ "trust_paths" => nil }).run
    assert_equal 1, result.size
    assert_equal "trust_paths", result.first.check
    assert result.first.fail?
    assert_empty @calls
    assert_equal 0, @browsers
  end

  def test_trust_paths_missing_the_config_refuses
    result = lane({ "trust_paths" => [ "e2e/" ] }).run
    assert_includes result.first.detail, "playwright.config.ts"
    assert_empty @calls
  end

  def test_trust_paths_covering_only_the_config_refuses
    result = lane({ "trust_paths" => [ "playwright.config.ts" ] }).run
    assert_includes result.first.detail, "spec directory"
    assert_empty @calls
  end

  def test_a_spec_outside_trust_paths_refuses_before_the_browser
    result = lane(runner_seam: runner(probe: "probe_outside_trust.json")).run
    assert_equal [ "trust_paths" ], result.map(&:check)
    assert_includes result.first.detail, "legacy/old.spec.ts"
    assert_equal 0, @browsers
    assert_equal 1, @calls.size, "only the list pass ran"
  end

  def test_trust_paths_accept_globs_and_directories
    assert Lane.covered?("e2e/a/b.spec.ts", [ "e2e/" ])
    assert Lane.covered?("e2e/a/b.spec.ts", [ "e2e" ])
    assert Lane.covered?("e2e/a/b.spec.ts", [ "e2e/**/*.spec.ts" ])
    assert Lane.covered?("playwright.config.ts", [ "./playwright.config.ts" ])
    refute Lane.covered?("e2e2/a.spec.ts", [ "e2e" ])
    refute Lane.covered?("e2e/a.spec.ts", [ "tests/" ])
    refute Lane.covered?("e2e/a.spec.ts", [ "/e2e/", "../e2e/" ])
  end

  def test_missing_playwright_install_fails_loudly
    FileUtils.rm_rf(File.join(@root, "node_modules"))
    result = lane.run
    assert_includes result.first.detail, "@playwright/test is not installed"
    assert_empty @calls
  end

  def test_a_missing_config_file_fails
    FileUtils.rm_f(File.join(@root, "playwright.config.ts"))
    assert_includes lane.run.first.detail, "does not exist"
  end

  def test_webkit_and_firefox_projects_are_rejected_by_name
    result = lane(runner_seam: runner(probe: "probe_webkit.json")).run
    assert_equal [ "project mobile-safari", "project ff" ], result.map(&:check)
    assert(result.all?(&:fail?))
    assert_includes result.first.detail, "webkit"
    assert_includes result.last.detail, "firefox"
    assert_includes result.first.detail, "never swapped"
    assert_equal 0, @browsers
  end

  def test_a_non_chromium_project_outside_the_selection_is_not_rejected
    findings = lane(runner_seam: runner(probe: "probe_unselected_webkit.json")).run
    assert(findings.all?(&:pass?))
  end

  def test_a_list_pass_that_writes_nothing_is_a_runner_error
    result = lane(runner_seam: runner(probe: nil, list_code: 1)).run
    assert_equal [ "runner error" ], result.map(&:check)
    assert_equal 0, @browsers
  end

  def test_infrastructure_failure_fails_the_lane_with_no_failing_test
    findings = lane(runner_seam: runner(report: "all_green.json", code: 1)).run
    assert_includes findings.select(&:fail?).map(&:check), "runner error"
  end

  def test_a_run_whose_json_never_appears_fails
    findings = lane(runner_seam: runner(report: nil, code: 1)).run
    assert_equal [ "unparseable reporter output" ], findings.select(&:fail?).map(&:check)
  end

  def test_a_grep_that_lists_no_tests_fails_before_the_browser
    findings = lane({ "playwright" => { "grep" => "@nothing" } }, runner_seam: runner(probe: "probe_empty.json")).run
    assert_equal [ "empty selection" ], findings.map(&:check)
    assert(findings.all?(&:fail?))
    assert_equal 0, @browsers
    assert_equal 1, @calls.size
  end

  def test_lane_level_problems_fail_even_when_no_test_finding_failed
    findings = lane(runner_seam: runner(report: "zero_tests.json")).run
    assert_equal [ "empty selection" ], findings.map(&:check)
    assert(findings.all?(&:fail?))
  end

  def test_the_acceptance_section_lists_skipped_tests
    subject = lane(runner_seam: runner(report: "all_skipped.json"))
    subject.run
    assert_includes subject.acceptance_section, "not yet"
    assert_includes subject.acceptance_section, "skipped"
  end

  def test_the_testcases_lane_dispatches_on_mode
    config = ChangeConfig::LaneConfig.new("testcases", { "mode" => "playwright", "trust_paths" => [ "playwright.config.ts", "e2e/" ] }, @root)
    outer = ChangeLaneTestcases.new(config, Ctx.new(nil, "http://app", nil, nil, "r", "c"))
    inner = Lane.new(config, Ctx.new(nil, "http://app", nil, nil, "r", "c"), runner: runner, browser: browser, today: TODAY)
    outer.instance_variable_set(:@playwright, inner)
    assert(outer.run.all?(&:pass?))
    assert_includes outer.acceptance_section, "Playwright tests"
  end

  def test_yaml_mode_is_not_dispatched
    config = ChangeConfig::LaneConfig.new("testcases", { "suites" => [ "none/*.yml" ] }, @root)
    outer = ChangeLaneTestcases.new(config, Ctx.new(nil, "http://app", nil, nil, "r", "c"))
    refute outer.send(:playwright_mode?)
  end

  # --- history and flake triage ----------------------------------------------------

  def test_records_land_in_the_evidence_dir_and_feed_the_ledger
    Dir.mktmpdir do |out|
      evidence = ChangeTestcasesEvidence.prepare(out, "run-1")
      lane(runner_seam: runner(report: "flaky.json"), evidence: evidence).run
      path = File.join(evidence, ChangeTestcasesEvidence::RESULTS_FILE)
      records = File.readlines(path).map { |line| ChangeCaseResult.from_h(JSON.parse(line)) }
      assert_equal 2, records.size
      flaky = records.find(&:flaky?)
      assert_equal "playwright/chromium :: e2e/search.spec.ts :: filters results", flaky.key
      assert_equal "abc123", flaky.commit
      assert_equal 2, flaky.attempts.size
      refute_empty flaky.case_hash

      ledger = File.join(out, "history.jsonl")
      paths = ChangeTestcasesReport.new(run_dir: evidence, ledger: ledger).write
      assert File.file?(paths[:html])
      assert_includes File.read(paths[:html]), "filters results"
      assert_equal 2, File.readlines(ledger).size
    end
  end

  def test_a_flipping_test_gets_a_quarantine_annotation_proposal
    Dir.mktmpdir do |out|
      history = []
      %w[pass.json fail.json pass.json].each_with_index do |name, index|
        status = name == "pass.json" ? "pass" : "fail"
        history << ChangeCaseResult.new(key: "playwright/chromium :: e2e/checkout.spec.ts :: submits the order", suite: "playwright",
                                        id: "chromium :: e2e/checkout.spec.ts :: submits the order", status: status,
                                        attempts: [], case_hash: "h1", run_id: "r#{index}")
      end
      triage = ChangeFlakeTriage.new(history, today: TODAY)
      refute_empty triage.proposals
      written = triage.write(out)
      text = File.read(written[:markdown])
      assert_includes text, "```ts"
      assert_includes text, "type: 'quarantine'"
      assert_includes text, "until=2026-12-05"
      refute_includes text, "quarantined: true"
    end
  end

  # --- config and doctor ---------------------------------------------------------------

  def load_config(lane_block)
    path = File.join(@root, "CHANGE.md")
    File.write(path, "#{YAML.dump("change_config" => { "project" => "app", "lanes" => { "testcases" => lane_block } })}---\n\nbody\n")
    ChangeConfig.load(path)
  end

  def test_config_accepts_the_playwright_keys
    config = load_config("mode" => "playwright", "playwright" => { "config" => "playwright.config.ts", "grep" => "@gate" },
                         "trust_paths" => [ "e2e/", "playwright.config.ts" ])
    assert_equal "playwright", config.lane("testcases")["mode"]
  end

  def test_config_rejects_a_bad_mode_or_playwright_block
    [
      { "mode" => "cypress" },
      { "mode" => "playwright", "playwright" => { "browser" => "firefox" } },
      { "mode" => "playwright", "playwright" => { "config" => "../outside.config.ts" } },
      { "mode" => "playwright", "playwright" => { "config" => "/abs/pw.config.ts" } },
      { "mode" => "playwright", "playwright" => { "grep" => "" } },
      { "mode" => "playwright", "trust_paths" => "e2e/" },
      { "mode" => "playwright", "playwright" => "yes" }
    ].each do |block|
      assert_raises(ChangeConfig::ConfigError, block.inspect) { load_config(block) }
    end
  end

  def test_doctor_notes_the_projects_playwright_version
    config = load_config("mode" => "playwright", "trust_paths" => [ "e2e/", "playwright.config.ts" ])
    lines = ChangeConfig.testcase_suite_lines(config)
    assert(lines.any? { |line| line.include?("Playwright 1.49.1") }, lines.inspect)
    refute(lines.any? { |line| line.start_with?("warning") || line.start_with?("error") })
  end

  def test_doctor_warns_when_playwright_is_not_installed_and_trust_is_missing
    FileUtils.rm_rf(File.join(@root, "node_modules"))
    config = load_config("mode" => "playwright")
    lines = ChangeConfig.testcase_suite_lines(config)
    assert(lines.any? { |line| line.start_with?("warning:") && line.include?("@playwright/test is not installed") })
    assert(lines.any? { |line| line.start_with?("error:") && line.include?("trust_paths") })
  end

  def test_the_cf_doctor_reports_the_installed_version
    require_relative "../scripts/cf_doctor"
    doctor = CfDoctor.new(home: @root)
    report = doctor.report(host: "claude", probe: false, project: @root)
    assert_equal "1.49.1", report["playwright"]["installed_version"]
  end
end
