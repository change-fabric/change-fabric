# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
require "yaml"
require "json"
require "etc"
require_relative "../scripts/test_run"
require_relative "../scripts/triage/command"
require_relative "../scripts/test_shards"

class TestRunTest < Minitest::Test
  REPO = File.expand_path("..", __dir__)

  def entry(lane, resources = [ "pure" ], covers = [])
    { "system" => "shared", "resources" => resources, "lane" => lane, "weight_s" => 1, "covers" => covers }
  end

  def with_repo(entries, files = entries.keys)
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "test"))
      files.each { |name| File.write(File.join(root, "test", name), "") }
      File.write(File.join(root, "test", "manifest.yml"), entries.to_yaml)
      yield root
    end
  end

  # A runner that records the lanes it was handed and answers with `summary`.
  def fake_runner(calls, ok: true, summary: [ 2, 3, 0, 0, 0 ])
    ->(files, _root, _out) { calls << files; [ ok, summary ] }
  end

  def run_cli(argv, root, runner)
    out = StringIO.new
    err = StringIO.new
    code = TestRun.run(argv, root: root, out: out, err: err, runner: runner, docker: -> { false })
    [ code, out.string, err.string ]
  end

  def test_the_full_plan_holds_every_test_file_once
    manifest = TestManifest.load(REPO)
    expected = Dir.chdir(REPO) { Dir["test/*_test.rb"].sort }
    plan = TestRun.full_plan(manifest)
    assert_equal [], TestRun.coverage_problems(plan, expected)
    assert_equal expected, plan.flat_map(&:last).sort
  end

  def test_full_runs_each_lane_in_order_and_totals_them
    calls = []
    with_repo("a_test.rb" => entry("parallel"), "b_test.rb" => entry("serial"), "c_test.rb" => entry("container", [ "docker" ])) do |root|
      code, out, = run_cli([], root, fake_runner(calls))
      assert_equal 0, code, out
      assert_equal [ [ "test/a_test.rb" ], [ "test/b_test.rb" ], [ "test/c_test.rb" ] ], calls
      assert_equal "6 runs, 9 assertions, 0 failures, 0 errors, 0 skips (all lanes)", out.lines.last.chomp
      assert_equal 6, TestShards.runs_in(out)
    end
  end

  def test_a_file_missing_from_the_manifest_fails_before_anything_runs
    calls = []
    with_repo({ "a_test.rb" => entry("parallel") }, [ "a_test.rb", "new_thing_test.rb" ]) do |root|
      code, _, err = run_cli([ "--full" ], root, fake_runner(calls))
      assert_equal 1, code
      assert_includes err, "test/new_thing_test.rb is in no lane"
      assert_empty calls
    end
  end

  def test_a_file_in_two_lanes_or_not_on_disk_is_a_problem
    plan = [ [ "parallel", [ "test/a_test.rb" ] ], [ "serial", [ "test/a_test.rb", "test/gone_test.rb" ] ], [ "container", [] ] ]
    problems = TestRun.coverage_problems(plan, [ "test/a_test.rb" ])
    assert_includes problems, "test/a_test.rb is in more than one lane"
    assert_includes problems, "test/gone_test.rb is planned but not a test file"
  end

  def test_a_lane_with_no_files_is_reported
    calls = []
    with_repo("a_test.rb" => entry("parallel")) do |root|
      code, out, = run_cli([ "--full" ], root, fake_runner(calls))
      assert_equal 0, code
      assert_includes out, "lane serial: 0 file(s), nothing to run"
      assert_includes out, "lane container: 0 file(s), nothing to run"
      assert_equal 1, calls.size
    end
  end

  def test_an_empty_selection_never_passes
    with_repo("a_test.rb" => entry("parallel")) do |root|
      code, _, err = run_cli([ "--lane", "container" ], root, fake_runner([]))
      assert_equal 1, code
      assert_includes err, "nothing ran, which is not a pass"
    end
  end

  def test_a_failed_lane_or_one_with_no_summary_fails_the_run
    with_repo("a_test.rb" => entry("parallel")) do |root|
      assert_equal 1, run_cli([], root, fake_runner([], ok: false)).first
      code, _, err = run_cli([], root, fake_runner([], summary: nil))
      assert_equal 1, code
      assert_includes err, "lane parallel printed no minitest summary"
    end
  end

  def test_dry_run_plans_without_running
    calls = []
    with_repo("a_test.rb" => entry("parallel")) do |root|
      code, out, = run_cli([ "--dry-run" ], root, fake_runner(calls))
      assert_equal 0, code
      assert_includes out, "lane parallel: 1 file(s)"
      assert_empty calls
    end
  end

  def test_files_and_system_select_and_group_by_lane
    entries = { "a_test.rb" => entry("parallel"), "b_test.rb" => entry("serial").merge("system" => "guards") }
    with_repo(entries) do |root|
      calls = []
      run_cli([ "--files", "a_test.rb,test/b_test.rb" ], root, fake_runner(calls))
      assert_equal [ [ "test/a_test.rb" ], [ "test/b_test.rb" ] ], calls
      calls.clear
      run_cli([ "--system", "guards" ], root, fake_runner(calls))
      assert_equal [ [ "test/b_test.rb" ] ], calls
    end
  end

  def test_changed_maps_test_files_basenames_and_covers
    entries = { "a_test.rb" => entry("parallel", [ "pure" ], [ "lib/a/**" ]), "b_test.rb" => entry("parallel"), "c_test.rb" => entry("parallel") }
    with_repo(entries) do |root|
      manifest = TestManifest.load(root)
      assert_equal [ "test/a_test.rb" ], TestRun.changed(root, [ "lib/a/deep/x.json" ], manifest)
      assert_equal [ "test/b_test.rb" ], TestRun.changed(root, [ "scripts/b.rb" ], manifest)
      assert_equal [ "test/c_test.rb" ], TestRun.changed(root, [ "test/c_test.rb" ], manifest)
      assert_equal [], TestRun.changed(root, [ "README.md" ], manifest)
    end
  end

  def test_the_rakefile_shard_task_preloads_what_the_runner_does
    rakefile = File.read(File.join(REPO, "Rakefile"))
    opts = rakefile[/t\.ruby_opts = %w\[([^\]]*)\]/, 1].split
    assert_equal TestRun::RUBY_OPTS - [ "-w" ], opts
    assert_match(/t\.warning = true/, rakefile)
  end

  # End to end: a fixture declared pure that reaches a container call fails
  # with UndeclaredResource before any docker client starts.
  def test_a_pure_file_that_starts_a_container_fails_at_run_time
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p([ File.join(root, "test"), File.join(root, "scripts") ])
      %w[git_fixture.rb home_fixture.rb isolation_check.rb hang_watchdog.rb run_report.rb test_caps.rb].each do |f|
        FileUtils.cp(File.join(REPO, "test", f), File.join(root, "test", f))
      end
      FileUtils.cp(File.join(REPO, "scripts", "test_manifest.rb"), File.join(root, "scripts"))
      File.write(File.join(root, "test", "manifest.yml"), { "sneaky_test.rb" => entry("parallel") }.to_yaml)
      File.write(File.join(root, "test", "sneaky_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require #{File.join(REPO, 'scripts', 'change_docker').inspect}
        class SneakyTest < Minitest::Test
          def test_starts_a_container
            assert_equal "pure", ENV["CF_TEST_CAPS"]
            ChangeDocker.bounded([ "docker", "run", "--rm", "alpine", "true" ], name: "cf-never")
          end
        end
      RUBY
      out = StringIO.new
      ok, summary = TestRun.run_lane([ "test/sneaky_test.rb" ], root, out)
      refute ok, out.string
      assert_equal [ 1, 1, 0, 1, 0 ], summary
      assert_includes out.string, "ChangeDocker::UndeclaredResource"
      assert_includes out.string, "lack docker"
    end
  end

  def test_test_opts_follow_the_files_after_a_separator
    cmd = TestRun.lane_command([ "test/a_test.rb" ], TestRun.parse([ "--test-opts", "-n /x/ -v" ])[:test_opts])
    assert_equal [ "test/a_test.rb", "--", "-n", "/x/", "-v" ], cmd.drop_while { |a| a != "test/a_test.rb" }
  end

  def test_test_opts_reach_the_runner
    with_repo({ "a_test.rb" => entry("parallel") }) do |root|
      seen = []
      runner = ->(_files, _root, _out, test_opts: []) { seen << test_opts; [ true, [ 1, 1, 0, 0, 0 ] ] }
      run_cli([ "--files", "a_test.rb", "--test-opts", "-v" ], root, runner)
      assert_equal [ [ "-v" ] ], seen
    end
  end

  # A runner that writes one run-report row with `skips` for each file it
  # runs, the way -rrun_report does in a real lane.
  def skipping_runner(skips)
    lambda do |files, _root, _out|
      File.open(ENV.fetch("CF_RUN_REPORT"), "a") do |io|
        files.each { |f| io.puts JSON.generate({ "file" => f, "runs" => 1, "skips" => skips.fetch(f, []) }) }
      end
      [ true, [ files.size, 1, 0, 0, skips.values.flatten.size ] ]
    end
  end

  def skip_row(name, message) = { "name" => "SomeTest##{name}", "message" => message }

  def test_full_fails_on_a_skip_that_is_not_allowlisted
    with_repo("a_test.rb" => entry("parallel")) do |root|
      code, _, err = run_cli([ "--full" ], root, skipping_runner("test/a_test.rb" => [ skip_row("test_x", "docker not available") ]))
      assert_equal 1, code
      assert_includes err, "skip not on test/skip_allowlist.yml: test/a_test.rb test_x (docker not available)"
    end
  end

  def test_full_accepts_a_node_skip_in_a_file_that_declares_env_skip_node
    with_repo("a_test.rb" => entry("parallel").merge("env_skip" => [ "node" ])) do |root|
      code, out, = run_cli([ "--full" ], root, skipping_runner("test/a_test.rb" => [ skip_row("test_x", "node not installed") ]))
      assert_equal 0, code, out
      assert_includes out, "1 environment skip(s) not covered here"
    end
  end

  def test_a_non_node_skip_in_an_env_skip_file_still_fails
    with_repo("a_test.rb" => entry("parallel").merge("env_skip" => [ "node" ])) do |root|
      assert_equal 1, run_cli([ "--full" ], root, skipping_runner("test/a_test.rb" => [ skip_row("test_x", "docker not available") ])).first
    end
  end

  def test_a_node_skip_without_env_skip_fails
    with_repo("a_test.rb" => entry("parallel")) do |root|
      assert_equal 1, run_cli([ "--full" ], root, skipping_runner("test/a_test.rb" => [ skip_row("test_x", "node not installed") ])).first
    end
  end

  def test_an_allowlisted_skip_passes
    out = StringIO.new
    err = StringIO.new
    rows = [ { "file" => "test/a_test.rb", "skips" => [ skip_row("test_x", "soak") ] } ]
    assert_empty TestRun.skip_problems(rows, {}, out, err, allowed: [ [ "test/a_test.rb", "test_x" ] ])
  end

  def test_a_stuck_docker_stops_a_run_with_containers_before_anything_runs
    { "container" => 1, "parallel" => 0 }.each do |lane, expected|
      with_repo("a_test.rb" => entry(lane)) do |root|
        calls = []
        err = StringIO.new
        code = TestRun.run([ "--full" ], root: root, out: StringIO.new, err: err, runner: fake_runner(calls), docker: -> { true })
        assert_equal [ expected, 1 - expected ], [ code, calls.size ], lane
        assert_equal expected == 1, err.string.include?("not a test failure")
      end
    end
  end

  def test_docker_is_stuck_only_when_a_container_does_not_start_in_time
    seen = []
    { false => { ok: true, timed_out: false }, true => { ok: false, timed_out: true } }.each do |stuck, result|
      answer = Triage::Command::Result.new(out: "", err: "", **result)
      assert_equal stuck, TestRun.docker_stuck?(runner: ->(argv, _limit) { seen << argv[1] && answer })
    end
    assert_equal %w[run run rm], seen, "a stuck container is removed"
  end

  def test_a_lane_selection_does_not_judge_skips
    with_repo("a_test.rb" => entry("parallel")) do |root|
      code, = run_cli([ "--lane", "parallel" ], root, ->(_f, _r, _o) { [ true, [ 1, 1, 0, 0, 1 ] ] })
      assert_equal 0, code
    end
  end

  def test_the_callers_run_report_keeps_its_rows_and_only_new_rows_are_judged
    with_repo("a_test.rb" => entry("parallel")) do |root|
      path = File.join(root, "caller.jsonl")
      File.write(path, JSON.generate({ "file" => "test/old_test.rb", "skips" => [ skip_row("test_old", "stale") ] }) + "\n")
      ENV["CF_RUN_REPORT"] = path
      code, = run_cli([ "--full" ], root, skipping_runner({}))
      assert_equal 0, code
      assert_equal 2, File.readlines(path).size
      assert_equal path, ENV.fetch("CF_RUN_REPORT")
    ensure
      ENV.delete("CF_RUN_REPORT")
    end
  end
  # Runs one real lane over a fixture test file outside the repo.
  def run_real_lane(body)
    Dir.mktmpdir do |dir|
      file = File.join(dir, "fixture_test.rb")
      File.write(file, "require \"minitest/autorun\"\nclass FixtureTest < Minitest::Test\n  #{body}\nend\n")
      out = StringIO.new
      ok, = TestRun.run_lane([ file ], REPO, out)
      [ ok, out.string ]
    end
  end

  # An isolation pid inherited from the caller must not switch the lane's
  # leak check off.
  def test_a_lane_catches_a_leak_even_under_an_inherited_isolation_pid
    prior = ENV.fetch("CF_TEST_ISOLATION_PID", nil)
    ENV["CF_TEST_ISOLATION_PID"] = "1"
    ok, out = run_real_lane('def test_leak = ENV["CF_FIXTURE_LEAK"] = "1"')
    refute ok, out
    assert_includes out, "fixture_test.rb left the test process changed"
  ensure
    prior ? ENV["CF_TEST_ISOLATION_PID"] = prior : ENV.delete("CF_TEST_ISOLATION_PID")
  end

  # A write through Etc.getpwuid.dir bypasses the private HOME; the lane
  # still fails, naming the dir and the entry.
  def test_a_lane_that_writes_the_real_home_fails
    probe = File.join(Etc.getpwuid.dir, ".config", "cf-test-probe")
    ok, out = run_real_lane("def test_write = File.write(#{probe.dump}, \"x\")")
    refute ok, out
    assert_includes out, "the lane changed the real home: #{File.dirname(probe)}: added [\"cf-test-probe\"]"
  ensure
    FileUtils.rm_f(probe)
  end

  def test_the_cf_tree_skips_only_the_live_hook_outputs
    Dir.mktmpdir do |home|
      cf = File.join(home, ".claude", "cf")
      FileUtils.mkdir_p([ File.join(cf, "sessions", "s1"), File.join(cf, "state") ])
      %w[state/guard_events.jsonl state/approvals.json sessions/s1/turns].each { |f| File.write(File.join(cf, f), "") }
      seen = TestRun.home_snapshot(home).fetch(cf).keys.map { |path| path.delete_prefix("#{cf}/") }
      assert_includes seen, "state/approvals.json"
      refute_includes seen, "state/guard_events.jsonl"
      assert_empty seen.grep(/\Asessions/)
    end
  end

  def test_home_changes_ignore_live_session_entries_but_never_new_ones
    before = { "/h/.claude" => %w[projects settings.json todos], "/h/.claude/cf" => { "/h/.claude/cf/a" => 1.0 } }
    live = before.merge("/h/.claude" => %w[settings.json])
    assert_empty TestRun.home_changes(before, live)
    grown = before.merge("/h/.claude" => %w[new projects settings.json todos], "/h/.claude/cf" => { "/h/.claude/cf/a" => 2.0 })
    assert_equal [ '/h/.claude: added ["new"], removed []', '/h/.claude/cf: changed ["/h/.claude/cf/a"]' ],
                 TestRun.home_changes(before, grown)
  end
end
