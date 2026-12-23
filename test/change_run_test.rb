# frozen_string_literal: true

require_relative "test_helpers"
require "stringio"
require_relative "../scripts/change_run"
require_relative "../scripts/change_gate_store"

# The dogfooding fix: a boot or health failure used to abort with nothing but
# the command line, hiding the one line of output that names the real cause.
# These exercise that the captured subprocess output actually reaches the
# abort message, via the same private methods change_run.rb's own flow calls.
class ChangeRunTest < Minitest::Test
  def runner = ChangeRun.new(%w[all])

  def capture_stderr
    original = $stderr
    $stderr = StringIO.new
    yield
    $stderr.string
  ensure
    $stderr = original
  end

  Boot = Struct.new(:up, :down, :health_url, :health_status, :health_timeout, :network, :target_url) do
    def up? = !up.to_s.empty?
    def env_file_entries = []
    def env_names = []
    def timeout_seconds = nil
  end

  # Every step trusted, so these tests exercise the boot mechanics; trust
  # itself is covered by change_boot_trust_test.rb.
  TRUSTED = Object.new
  def TRUSTED.trusted?(_step) = true

  # The whole boot-to-teardown cycle runs in one slot of the machine's queue.
  def test_a_run_takes_a_slot_in_the_machine_queue
    Dir.mktmpdir do |dir|
      saved = ENV.to_h.slice("CF_SUITE_LOCK_DIR", "CI", SuiteLock::SLOT_ENV, SuiteLock::HELD_ENV)
      saved.each_key { |key| ENV.delete(key) }
      ENV["CF_SUITE_LOCK_DIR"] = dir
      run = runner
      run.define_singleton_method(:run_app) { |*, **| Dir.children(SuiteLock.jobs_dir).map { |job| JSON.parse(File.read(File.join(SuiteLock.jobs_dir, job))) } }
      sweep = ChangeDocker.method(:sweep_dead_owners)
      ChangeDocker.define_singleton_method(:sweep_dead_owners) { [] }
      job = run.send(:with_app, Struct.new(:boot).new(Boot.new("")), trust: TRUSTED).first
      assert_equal %w[cf:change running], job.values_at("kind", "state")
      assert_empty Dir.children(SuiteLock.jobs_dir)
    ensure
      ChangeDocker.define_singleton_method(:sweep_dead_owners, sweep) if sweep
      ENV.delete("CF_SUITE_LOCK_DIR")
      saved.each { |key, value| ENV[key] = value }
    end
  end

  Ctx = Struct.new(:trust, :suite_select, :case_select)

  # The lanes that may be stopped, of `lanes`, given their configs.
  def stoppable(lanes, configs = {}, ctx: Ctx.new, dir: Dir.pwd, restartable: true)
    run = runner
    run.define_singleton_method(:scheduled_lane) { |_config, name| ChangeConfig::LaneConfig.new(name, configs[name] || {}, dir) }
    allowed = false
    seen = []
    ran = @ran = []
    run.define_singleton_method(:run_lane) { |name, *| (ran << name) && (seen << name if allowed) && nil || [ [], nil ] }
    original = SuiteLock.method(:restartable)
    SuiteLock.define_singleton_method(:restartable) { |&block| (allowed = true) && block.call.tap { allowed = false } }
    run.send(:execute, nil, lanes, ctx, restartable: restartable)
    seen
  ensure
    SuiteLock.define_singleton_method(:restartable, original) if original
  end

  # Starting over repeats every lane that already ran, so those that may have
  # changed the server's data go last, and from the first of them on nothing is
  # stopped. The order is the same without goals, or k6 would measure
  # differently with them.
  def test_lanes_that_must_not_run_twice_go_last_and_are_never_stopped
    reading = %w[k6 a11y zap browserless]
    clicks = { "routes" => [ "/", { "path" => "/menu", "states" => [ { "name" => "open" } ] } ] }
    own = { "k6" => { "script" => "load.js" } }
    [ [ reading, {}, reading, [] ],
      [ reading + %w[command], {}, reading, %w[command] ],
      [ reading + %w[command], own, %w[a11y zap browserless], %w[k6 command] ],
      [ reading, { "zap" => { "mode" => "full" } }, %w[k6 a11y browserless], %w[zap] ],
      [ reading, { "browserless" => clicks }, %w[k6 a11y zap], %w[browserless] ] ].each do |lanes, configs, first, last|
      assert_equal first, stoppable(lanes, configs)
      assert_equal first + last, @ran
      assert_empty stoppable(lanes, configs, restartable: false)
      assert_equal first + last, @ran
    end
  end

  def test_test_cases_are_stopped_only_when_each_selected_one_may_run_again
    Dir.mktmpdir do |dir|
      steps = "    acceptance: It works.\n    steps:\n      - goto: /\n"
      File.write(File.join(dir, "a.yml"), "suite: a\nsuite_version: 2\ncases:\n  - id: reads\n    safe_rerun: true\n#{steps}  - id: writes\n#{steps}")
      lanes = %w[k6 testcases zap]
      config = { "suites" => [ "a.yml" ] }
      check = ->(extra = {}, ctx = Ctx.new) { stoppable(lanes, { "testcases" => config.merge(extra) }, ctx: ctx, dir: dir) }
      assert_equal %w[k6 zap], check.call
      assert_equal %w[k6 testcases zap], check.call({}, Ctx.new(nil, nil, [ "a/reads" ]))
      assert_equal %w[k6 zap], check.call({ "mode" => "playwright" }, Ctx.new(nil, nil, [ "a/reads" ]))
      File.write(File.join(dir, "b.yml"), "suite: [")
      assert_equal %w[k6 zap], check.call({ "suites" => [ "*.yml" ] }, Ctx.new(nil, nil, [ "a/reads" ])), "a suite that does not load"
    end
  end

  def test_only_a_run_with_its_own_boot_outside_a_release_may_start_over
    config = ->(up) { Struct.new(:boot).new(Boot.new(up)) }
    assert runner.send(:may_start_over?, config.call("make up"))
    refute runner.send(:may_start_over?, config.call("")), "the server is not reset between attempts"
    refute ChangeRun.new(%w[all --target-url https://staging.example]).send(:may_start_over?, config.call("make up"))
    refute ChangeRun.new(%w[all --for-tag v1]).send(:may_start_over?, config.call("make up"))
  end

  # Containers go before the network they are on; the next attempt boots anew.
  def test_a_stopped_attempt_keeps_nothing
    Dir.mktmpdir do |dir|
      saved = ENV.to_h.slice("CF_SUITE_LOCK_DIR", "CI", SuiteLock::SLOT_ENV, SuiteLock::HELD_ENV)
      saved.each_key { |key| ENV.delete(key) }
      ENV["CF_SUITE_LOCK_DIR"] = File.join(dir, "queue")
      evidence = File.join(dir, "evidence").tap { |path| Dir.mkdir(path) }
      run = runner
      events = []
      ids = []
      sweep = ChangeDocker.method(:sweep_dead_owners)
      remove = SuiteLock.method(:remove_containers)
      ChangeDocker.define_singleton_method(:sweep_dead_owners) { [] }
      SuiteLock.define_singleton_method(:remove_containers) { |pids| events << [ :containers, pids ] }
      finished = File.join(dir, "finished").tap { |path| Dir.mkdir(path) }
      config = Struct.new(:boot).new(Boot.new(""))
      run.instance_variable_set(:@evidence_dirs, { 1 => finished, config.object_id => evidence })
      run.define_singleton_method(:scheduled_lane) { |*| {} }
      run.define_singleton_method(:run_lane) { |*| ids.size < 2 ? raise(SuiteLock::Preempted, "ship it") : [ [], nil ] }
      run.define_singleton_method(:run_app) do |*, **, &block|
        ids << boot_run_id
        block.call(nil)
      ensure
        events << [ :teardown ]
      end
      capture_stderr { run.send(:with_app, config, trust: TRUSTED) { run.send(:execute, nil, %w[zap], nil) } }
      assert_equal [ [ :containers, [ Process.pid ] ], [ :teardown ], [ :teardown ] ], events
      assert_equal 2, ids.uniq.size
      refute Dir.exist?(evidence)
      assert Dir.exist?(finished), "an app that finished keeps its evidence"
    ensure
      ChangeDocker.define_singleton_method(:sweep_dead_owners, sweep) if sweep
      SuiteLock.define_singleton_method(:remove_containers, remove) if remove
      ENV.delete("CF_SUITE_LOCK_DIR")
      saved.each { |key, value| ENV[key] = value }
    end
  end

  def test_boot_up_surfaces_captured_output_on_failure
    boot = Boot.new("sh -c 'echo BOOM 1>&2; exit 1'")
    output = capture_stderr { assert_raises(SystemExit) { runner.send(:boot_up, boot, trust: TRUSTED) } }
    assert_match(/BOOM/, output)
    assert_match(/boot command failed/, output)
  end

  def test_wait_healthy_surfaces_curl_output_on_timeout
    boot = Boot.new(nil, nil, "http://127.0.0.1:1/nope", 200, 0)
    output = capture_stderr { assert_raises(SystemExit) { runner.send(:wait_healthy, boot) } }
    assert_match(/never became healthy/, output)
    assert_match(/last health check output/, output)
  end

  # report_sections (F6 step 1): the browserless lane's own per-cell timing
  # table rides alongside the k6 narrative as an extra Markdown section, read
  # off the lane instance execute() already ran rather than re-derived.
  StubConfig = Struct.new(:scenario) do
    def lane(_name) = { "scenario" => scenario }
  end

  def test_report_sections_includes_browserless_timing_when_the_lane_ran
    lane = Object.new
    def lane.timing_section = "### Browserless per-cell timing (ms)"
    sections = runner.send(:report_sections, StubConfig.new(nil), %w[browserless], { "browserless" => lane })
    assert_equal [ "### Browserless per-cell timing (ms)" ], sections
  end

  def test_report_sections_omits_browserless_timing_when_the_lane_did_not_run
    sections = runner.send(:report_sections, StubConfig.new(nil), %w[a11y], {})
    assert_empty sections
  end

  def test_report_sections_omits_browserless_timing_when_it_has_no_data
    lane = Object.new
    def lane.timing_section = nil
    sections = runner.send(:report_sections, StubConfig.new(nil), %w[browserless], { "browserless" => lane })
    assert_empty sections
  end

  def test_sweep_scope_is_a_valid_argument
    args = runner.send(:parse_args, %w[sweep])
    assert_equal "sweep", args.scope
    assert_equal ChangeConfig::DEFAULT_PATH, args.config_path
    assert_nil args.profile
    assert_equal [], args.apps
  end

  def test_profile_flag_is_parsed
    args = runner.send(:parse_args, %w[all --profile staging])
    assert_equal "all", args.scope
    assert_equal ChangeConfig::DEFAULT_PATH, args.config_path
    assert_equal "staging", args.profile
  end

  def test_app_flag_is_repeatable
    args = runner.send(:parse_args, %w[all --app portal --app scattergram])
    assert_equal %w[portal scattergram], args.apps
  end

  def test_target_url_and_health_url_flags_are_parsed
    args = runner.send(:parse_args, %w[all --target-url https://preview.example --health-url https://preview.example/health])
    assert_equal "https://preview.example", args.target_url
    assert_equal "https://preview.example/health", args.health_url
  end

  # --suite: the deterministic regression entry point cf:qa drives. Repeatable,
  # and it reaches the lane on the run context rather than through the config,
  # because it narrows this invocation and not the repo.
  def test_suite_flag_is_repeatable_on_the_testcases_scope
    args = runner.send(:parse_args, %w[testcases --suite checkout --suite smoke])
    assert_equal %w[checkout smoke], args.suites
  end

  # --grep: the Playwright-mode selection for one run. Only the testcases scope,
  # so a narrowed run can never record the whole-sweep pass.
  def test_grep_flag_reaches_the_args_on_the_testcases_scope
    assert_equal "@readonly", runner.send(:parse_args, %w[testcases --grep @readonly]).grep
    assert_nil runner.send(:parse_args, %w[testcases]).grep
  end

  def test_grep_flag_is_refused_outside_the_testcases_scope
    output = capture_stderr { assert_raises(SystemExit) { runner.send(:parse_args, %w[all --grep @readonly]) } }
    assert_includes output, "--grep narrows the Playwright testcases lane"
  end

  def test_suite_flag_is_accepted_on_a_full_sweep
    assert_equal %w[checkout], runner.send(:parse_args, %w[all --suite checkout]).suites
  end

  def test_no_suite_flag_leaves_the_selection_empty
    assert_equal [], runner.send(:parse_args, %w[testcases]).suites
  end

  # --lane names one lane: an alias for the lane scope, so `all --lane a11y`
  # and `a11y` run the same thing, and a conflicting scope is refused.
  def test_lane_flag_narrows_all_to_one_lane
    args = runner.send(:parse_args, %w[all --app portal --lane a11y --profile staging])
    assert_equal "a11y", args.scope
    assert_equal %w[portal], args.apps
    assert_equal "a11y", runner.send(:parse_args, %w[--lane a11y]).scope
    assert_equal "a11y", runner.send(:parse_args, %w[a11y --lane a11y]).scope
  end

  def test_lane_flag_refuses_an_unknown_lane_or_a_conflicting_scope
    output = capture_stderr { assert_raises(SystemExit) { runner.send(:parse_args, %w[all --lane nope]) } }
    assert_includes output, "--lane must be one of"
    output = capture_stderr { assert_raises(SystemExit) { runner.send(:parse_args, %w[k6 --lane a11y]) } }
    assert_includes output, "change_run.rb a11y"
  end

  # A flag that is silently ignored is indistinguishable, from the outside, from
  # a filter that matched, so a scope no testcases lane runs in refuses it.
  def test_suite_flag_is_refused_on_a_scope_that_cannot_read_it
    output = capture_stderr { assert_raises(SystemExit) { runner.send(:parse_args, %w[k6 --suite checkout]) } }
    assert_includes output, "--suite narrows the testcases lane"
  end

  # No browser lane enabled, so the context is built without standing up a real
  # browserless container; what is under test is the selection reaching it.
  ContextConfig = Struct.new(:boot) do
    def enabled_lanes = %w[k6]
    def profile = nil
  end

  def test_the_suite_selection_reaches_the_lane_context
    run = ChangeRun.new(%w[all --suite checkout])
    config = ContextConfig.new(Boot.new(nil, nil, "http://app/health", 200, 1, "net", "http://app"))
    captured = nil
    run.send(:with_context, config, Struct.new(:name).new("net")) { |ctx| captured = ctx }

    assert_equal %w[checkout], captured.suite_select
  end

  # boot.env_file: the compose build-arg trap fix. A KEY=VALUE file gets parsed
  # (not shell-sourced) and, for the names boot.env declares (0.17.0), reaches
  # the boot subprocess environment.
  def test_boot_up_sources_env_file_into_the_subprocess
    Dir.mktmpdir do |dir|
      env_path = File.join(dir, ".env.local")
      File.write(env_path, "export FOO=bar\n# a comment\n\nQUOTED=\"baz\"\n")
      out_path = File.join(dir, "out.txt")
      boot = Boot.new("sh -c 'echo $FOO-$QUOTED > #{out_path}'")
      boot.define_singleton_method(:env_file_entries) { [ env_path ] }
      boot.define_singleton_method(:env_names) { %w[FOO QUOTED] }

      capture_stderr { runner.send(:boot_up, boot, trust: TRUSTED) }

      assert_equal "bar-baz\n", File.read(out_path)
    end
  end

  def test_boot_up_fails_fast_on_a_missing_env_file
    boot = Boot.new("true")
    boot.define_singleton_method(:env_file_entries) { [ "/no/such/.env.local" ] }
    output = capture_stderr { assert_raises(SystemExit) { runner.send(:boot_up, boot, trust: TRUSTED) } }
    assert_match(%r{boot\.env_file not found: /no/such/\.env\.local}, output)
  end

  FakeBoot = Struct.new(:target_url)
  FakeConfig = Struct.new(:profile, :boot, :lane_targets)

  def test_report_meta_states_the_resolved_profile_and_target
    config = FakeConfig.new("staging", FakeBoot.new("https://staging.example"), { "k6" => [ "https://staging.example" ] })
    meta = runner.send(:report_meta, config, Findings.new)
    assert_equal "staging", meta["profile"]
    assert_equal "https://staging.example", meta["target"]
    assert_equal "k6=https://staging.example", meta["lane targets"]
  end

  def test_report_meta_states_none_when_there_is_no_profile
    config = FakeConfig.new(nil, FakeBoot.new("http://app:3000"), {})
    meta = runner.send(:report_meta, config, Findings.new)
    assert_equal "(none)", meta["profile"]
  end

  def test_for_tag_flag_is_parsed
    args = runner.send(:parse_args, %w[all --for-tag staging/v1.4.0])
    assert_equal "staging/v1.4.0", args.for_tag
  end

  def test_gate_status_scope_is_a_valid_argument
    args = runner.send(:parse_args, %w[gate-status --ref staging/v1.4.0])
    assert_equal "gate-status", args.scope
    assert_equal "staging/v1.4.0", args.ref
  end

  # --- the run manifest ---------------------------------------------------------

  ManifestConfig = Struct.new(:digest)

  def manifest(lanes) = runner.send(:run_manifest, ManifestConfig.new("abc123"), lanes)

  def test_the_manifest_names_the_digest_pinned_image_of_every_lane_that_ran
    all = manifest(%w[k6 a11y zap browserless])
    assert_equal ChangeDocker::K6_IMAGE, all["k6 image"]
    assert_equal ChangeDocker::ZAP_IMAGE, all["zap image"]
    assert_equal ChangeDocker::BROWSERLESS_IMAGE, all["browserless image"]
    assert_match(/@sha256:/, all["browserless image"])
  end

  # The manifest describes this run, not the platform: a k6-only run names no
  # browser image it never started.
  def test_the_manifest_omits_an_image_no_lane_in_this_run_used
    only_k6 = manifest(%w[k6])
    assert_equal ChangeDocker::K6_IMAGE, only_k6["k6 image"]
    refute only_k6.key?("browserless image")
    refute only_k6.key?("zap image")
    refute only_k6.key?("axe-core")
  end

  def test_the_browser_image_is_named_once_for_either_browser_lane
    assert_equal ChangeDocker::BROWSERLESS_IMAGE, manifest(%w[browserless])["browserless image"]
    assert_equal ChangeDocker::BROWSERLESS_IMAGE, manifest(%w[a11y])["browserless image"]
  end

  def test_the_manifest_records_the_vendored_axe_version_when_the_a11y_lane_ran
    assert_equal ChangeLaneA11y::AXE_VERSION, manifest(%w[a11y])["axe-core"]
  end

  def test_the_manifest_records_the_resolved_config_digest_and_the_toolkit_version
    recorded = manifest(%w[k6])
    assert_equal "sha256:abc123", recorded["config digest"]
    refute_empty recorded["toolkit version"]
  end

  # --- the retry policy ----------------------------------------------------------

  # A lane that hands back whatever findings its script was seeded with, one
  # list per attempt, so a retry can be observed without a container.
  class ScriptedLane
    ATTEMPTS = []

    def initialize(config, _ctx)
      @config = config
      @attempt = ATTEMPTS.shift
    end

    def run = @attempt
    def self_retrying? = false
  end

  def with_scripted_lane(attempts)
    ScriptedLane::ATTEMPTS.replace(attempts)
    original = ChangeRun::LANE_CLASSES
    ChangeRun.send(:remove_const, :LANE_CLASSES)
    ChangeRun.const_set(:LANE_CLASSES, original.merge("k6" => ScriptedLane))
    capture_stderr { yield }
  ensure
    ChangeRun.send(:remove_const, :LANE_CLASSES)
    ChangeRun.const_set(:LANE_CLASSES, original)
    ScriptedLane::ATTEMPTS.clear
  end

  def finding(status) = Finding.new(lane: "k6", check: "p95", status: status)

  def lane_config(raw) = ChangeConfig::LaneConfig.new("k6", raw, "/repo")

  # A gate that quietly re-runs until green is not a gate, so nothing retries
  # unless a lane's own config asks: the second scripted attempt, which would
  # have passed, is never reached.
  def test_a_lane_runs_exactly_once_by_default
    results = nil
    with_scripted_lane([ [ finding("fail") ], [ finding("pass") ] ]) do
      results, = runner.send(:run_lane, "k6", lane_config({}), nil)
      assert_equal 1, ScriptedLane::ATTEMPTS.size
    end
    assert_equal [ "fail" ], results.map(&:status)
    assert_equal [ 1 ], results.map(&:attempts)
  end

  # A pass bought by a retry is still a pass, and is labeled as bought.
  def test_a_pass_that_needed_a_retry_is_recorded_as_flaky
    results = nil
    with_scripted_lane([ [ finding("fail") ], [ finding("pass") ] ]) do
      results, = runner.send(:run_lane, "k6", lane_config("retries" => 1), nil)
    end
    assert_equal [ "pass" ], results.map(&:status)
    assert_equal [ 2 ], results.map(&:attempts)
    assert results.all?(&:flaky)
  end

  # A failure that survives its budget is a plain failure, never flaky: nothing
  # about it was intermittent.
  def test_a_failure_that_survives_every_retry_is_not_flaky
    results = nil
    with_scripted_lane([ [ finding("fail") ], [ finding("fail") ], [ finding("fail") ] ]) do
      results, = runner.send(:run_lane, "k6", lane_config("retries" => 2), nil)
    end
    assert_equal [ "fail" ], results.map(&:status)
    assert_equal [ 3 ], results.map(&:attempts)
    refute results.any?(&:flaky)
  end

  def test_a_lane_that_passes_first_time_never_burns_its_budget
    results = nil
    with_scripted_lane([ [ finding("pass") ], [ finding("fail") ] ]) do
      results, = runner.send(:run_lane, "k6", lane_config("retries" => 1), nil)
    end
    assert_equal [ 1 ], results.map(&:attempts)
    refute results.any?(&:flaky)
  end

  def test_a_negative_retry_count_is_floored_at_no_retries
    assert_equal 0, runner.send(:retry_budget, lane_config("retries" => -3))
    assert_equal 0, runner.send(:retry_budget, lane_config({}))
    assert_equal 2, runner.send(:retry_budget, lane_config("retries" => 2))
  end
end

# --for-tag and gate-status resolve against a real CHANGE.md and a real git
# repo, so these run against a throwaway fixture repo, with only repo_root
# stubbed -- exactly the pattern change_tag_guard_test.rb and
# change_merge_guard_test.rb already use to exercise the real decision logic.
class StubChangeRun < ChangeRun
  def initialize(argv, root:)
    @root = root
    super(argv)
  end

  private

  def repo_root = @root
end

class ChangeRunForTagAndGateStatusTest < Minitest::Test
  def setup
    @home = Dir.mktmpdir
    @prev_home = Dir.home
    ENV["HOME"] = @home

    @repo = Dir.mktmpdir
    GitFixture.git_init(@repo, "-b", "main")
    git("config", "user.email", "test@example.com")
    git("config", "user.name", "Test")
    write_file("app.txt", "one")
    git("add", "app.txt")
    git("commit", "-q", "-m", "initial")
  end

  def teardown
    ENV["HOME"] = @prev_home
    FileUtils.remove_entry(@home)
    FileUtils.remove_entry(@repo)
  end

  def git(*args) = GitFixture.git(@repo, *args)
  def write_file(name, contents) = File.write(File.join(@repo, name), contents)
  def head_sha = git("rev-parse", "HEAD").strip

  def write_change_md(policy_yaml)
    File.write(File.join(@repo, "CHANGE.md"), "---\n#{policy_yaml}---\n\nbody\n")
  end

  def record_pass(sha: head_sha, profile: nil)
    ChangeGateStore.new(sha, profile: profile).record(
      scope: "all", status: "pass", project: "app", lanes: {}, report: "r.md"
    )
  end

  def runner(argv) = StubChangeRun.new(argv, root: @repo)

  def capture_stderr
    original = $stderr
    $stderr = StringIO.new
    result = yield
    [ result, $stderr.string ]
  ensure
    $stderr = original
  end

  TAG_POLICY = <<~YAML
    change_policy:
      promotion:
        tag:staging/v*: { require_change_pass: true, profile: staging }
  YAML

  def test_resolve_for_tag_profiles_selects_the_matched_rules_profile
    write_change_md(TAG_POLICY)
    _result, output = capture_stderr do
      profiles = runner(%w[all]).send(:resolve_for_tag_profiles, "staging/v1.4.0")
      assert_equal [ "staging" ], profiles
    end
    assert_equal "", output
  end

  def test_resolve_for_tag_profiles_exits_2_when_no_rule_matches
    write_change_md(TAG_POLICY)
    _result, output = capture_stderr do
      assert_raises(SystemExit) { runner(%w[all]).send(:resolve_for_tag_profiles, "production/v1.0.0") }
    end
    assert_match(/no change_policy\.promotion tag: rule matches/, output)
  end

  def test_resolve_for_tag_profiles_exits_2_on_profile_conflict
    write_change_md(TAG_POLICY)
    _result, output = capture_stderr do
      assert_raises(SystemExit) do
        runner(%w[all --profile production]).send(:resolve_for_tag_profiles, "staging/v1.4.0")
      end
    end
    assert_match(/conflicts with the profile/, output)
  end

  def test_resolve_for_tag_profiles_allows_a_tag_pointing_at_head
    write_change_md(TAG_POLICY)
    git("tag", "staging/v1.4.0")
    _result, output = capture_stderr do
      profiles = runner(%w[all]).send(:resolve_for_tag_profiles, "staging/v1.4.0")
      assert_equal [ "staging" ], profiles
    end
    assert_equal "", output
  end

  def test_resolve_for_tag_profiles_refuses_a_tag_not_pointing_at_head
    write_change_md(TAG_POLICY)
    git("tag", "staging/v1.4.0")
    write_file("app.txt", "two")
    git("add", "app.txt")
    git("commit", "-q", "-m", "second")

    _result, output = capture_stderr do
      assert_raises(SystemExit) { runner(%w[all]).send(:resolve_for_tag_profiles, "staging/v1.4.0") }
    end
    assert_match(/HEAD is/, output)
  end

  def test_gate_status_returns_0_when_there_is_no_change_md
    result, output = capture_stderr { runner(%w[gate-status]).send(:gate_status) }
    assert_equal 0, result
    assert_match(/no CHANGE\.md/, output)
  end

  def test_an_oversized_change_md_is_a_setup_error_not_an_ungoverned_repo
    File.write(File.join(@repo, "CHANGE.md"), "x" * (ChangeFrontmatter::MAX_BYTES + 1))
    result, output = capture_stderr { runner(%w[gate-status --ref main]).run }
    assert_equal 2, result
    assert_match(/CHANGE.md is too large/, output)
  end

  def test_gate_status_returns_0_when_no_rule_matches_ref
    write_change_md(TAG_POLICY)
    result, = capture_stderr { runner(%w[gate-status --ref main]).send(:gate_status) }
    assert_equal 0, result
  end

  def test_gate_status_returns_1_when_a_matching_rule_is_not_satisfied
    write_change_md(TAG_POLICY)
    git("tag", "staging/v1.4.0")
    result, output = capture_stderr { runner(%w[gate-status --ref staging/v1.4.0]).send(:gate_status) }
    assert_equal 1, result
    assert_match(/NOT SATISFIED/, output)
  end

  def test_gate_status_returns_0_when_the_matching_rule_is_satisfied
    write_change_md(TAG_POLICY)
    git("tag", "staging/v1.4.0")
    record_pass(profile: "staging")
    result, output = capture_stderr { runner(%w[gate-status --ref staging/v1.4.0]).send(:gate_status) }
    assert_equal 0, result
    assert_match(/SATISFIED/, output)
  end

  # gate-status reports what the guards decide: a proofless override does not
  # satisfy a passkey repo, and a broken approver list satisfies nothing.
  def test_gate_status_checks_proofs_at_the_policys_level
    git("tag", "staging/v1.4.0")
    ChangeOverrideStore.new(head_sha, profile: "staging").record(reason: "a reason of twenty-plus characters", recorded_by: "t")
    status = -> { capture_stderr { runner(%w[gate-status --ref staging/v1.4.0]).send(:gate_status) } }
    write_change_md(TAG_POLICY)
    assert_equal 0, status.call.first, "no proof level: the override stands"

    fingerprint = "sha256:#{'a' * 64}"
    passkey = TAG_POLICY.sub("change_policy:\n", "change_policy:\n  require_approval_proof: passkey\n" \
                                                 "  approvers: [{ id: a, rp_id: a.example.com, receipt_key_fingerprint: \"#{fingerprint}\" }]\n")
    write_change_md(passkey)
    assert_equal 1, status.call.first

    write_change_md(passkey.sub("id: a,", "id: default,"))
    record_pass(profile: "staging")
    result, output = status.call
    assert_equal 1, result
    assert_match(/NOT SATISFIED \(.*must not be default/, output)
  end

  def test_gate_status_returns_2_when_the_ref_cannot_be_resolved
    write_change_md(TAG_POLICY)
    result, output = capture_stderr { runner(%w[gate-status --ref no-such-ref]).send(:gate_status) }
    assert_equal 2, result
    assert_match(/could not resolve ref/, output)
  end

  def test_each_app_in_a_sweep_gets_its_own_evidence_dir
    Dir.mktmpdir do |out|
      plain = ChangeRun.new(%w[testcases --out] + [ out ])
      plain.instance_variable_set(:@args, plain.send(:parse_args, %w[testcases --out] + [ out ]))
      config = Struct.new(:enabled_lanes, :profile).new(%w[testcases], "staging")
      dirs = %w[portal admin].map do |app|
        plain.instance_variable_set(:@evidence_app, app)
        plain.instance_variable_set(:@evidence_dirs, nil)
        plain.send(:evidence_dir, config)
      end
      assert_equal 2, dirs.uniq.size
      assert(dirs.all? { |path| File.basename(path).start_with?("testcases-") && path.include?("-staging-") })
    end
  end

  # Names that read alike once slugged, and tuples that join alike, still get
  # their own dirs.
  def test_app_and_profile_names_that_slug_alike_get_distinct_evidence_dirs
    Dir.mktmpdir do |out|
      plain = ChangeRun.new(%w[testcases --out] + [ out ])
      plain.instance_variable_set(:@args, plain.send(:parse_args, %w[testcases --out] + [ out ]))
      config = Struct.new(:enabled_lanes, :profile)
      dirs = [ [ "staging", "web_api" ], [ "staging", "web-api" ], [ "staging-web", "api" ], [ "Staging", "web-api" ] ]
             .map do |profile, app|
        plain.instance_variable_set(:@evidence_app, app)
        plain.instance_variable_set(:@evidence_dirs, nil)
        plain.send(:evidence_dir, config.new(%w[testcases], profile))
      end
      assert_equal 4, dirs.uniq.size
    end
  end

  def test_a_scheduled_run_writes_the_testcases_report_too
    source = File.read(File.expand_path("../scripts/change_run.rb", __dir__))
    schedule = source[/def execute_schedule.*?^  end$/m]
    assert_includes schedule, "write_testcases_report(config)"
  end

  def test_the_testcases_report_is_written_into_the_run_dir
    Dir.mktmpdir do |dir|
      record = ChangeCaseResult.new(key: "s/c", suite: "s", id: "c", status: "pass", run_id: "r1")
      File.write(File.join(dir, "case-results.jsonl"), "#{record.to_json}\n")
      plain = ChangeRun.new(%w[all])
      plain.define_singleton_method(:evidence_dir) { |_config| dir }
      plain.define_singleton_method(:log) { |_line| nil }
      ledger = File.join(dir, "ledger.jsonl")
      original = ChangeTestcasesReport.method(:ledger_path)
      ChangeTestcasesReport.define_singleton_method(:ledger_path) { |_project, **_scope| ledger }
      begin
        plain.send(:write_testcases_report, Struct.new(:project).new("app"))
      ensure
        ChangeTestcasesReport.define_singleton_method(:ledger_path, original)
      end
      assert File.exist?(File.join(dir, "report.html"))
      assert File.exist?(File.join(dir, "junit.xml"))
      assert_equal 1, File.readlines(ledger).size
    end
  end

  def test_out_names_the_report_dir_and_the_desktop_is_the_default
    plain = ChangeRun.new(%w[all])
    assert_equal File.expand_path("/tmp/qa-out"), plain.send(:parse_args, %w[testcases --out /tmp/qa-out]).out
    assert_nil plain.send(:parse_args, %w[testcases]).out
    assert_equal ChangeReport::DESKTOP, plain.send(:out_dir)
  end
end
