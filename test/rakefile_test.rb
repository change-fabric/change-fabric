# frozen_string_literal: true

require_relative "test_helpers"
require "rake"
require "rake/testtask"
require "open3"

# What the Rakefile must keep doing: preload the fixture guard, the hang
# watchdog and the run reporter before every test file, in a CI shard and in
# the lane runner a plain `rake test` delegates to; run the whole suite; and,
# outside CI, record a suite pass after a green run.
class RakefileTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  # Fewer test files than this means the glob lost most of the suite.
  FILE_FLOOR = 400

  # Hands back the TestTask the Rakefile builds, rather than searching the heap.
  module Capture
    def new(*args, &block) = super.tap { |task| Thread.current[:cf_rakefile_tasks]&.<<(task) }
  end
  Rake::TestTask.singleton_class.prepend(Capture)

  def load_rakefile(env = {})
    saved = env.keys.to_h { |key| [ key, ENV.fetch(key, nil) ] }
    env.each { |key, value| ENV[key] = value }
    app = Rake::Application.new
    Thread.current[:cf_rakefile_tasks] = []
    Rake.with_application(app) { Dir.chdir(ROOT) { load "Rakefile" } }
    [ app, Thread.current[:cf_rakefile_tasks].find { |task| task.name == :test } ]
  ensure
    Thread.current[:cf_rakefile_tasks] = nil
    saved&.each { |key, value| ENV[key] = value }
  end

  PRELOADS = %w[-Itest -rgit_fixture -rhang_watchdog -rrun_report].freeze

  def test_a_ci_shard_gets_the_preloads
    _app, task = load_rakefile("TEST_SHARD" => "1/4")
    PRELOADS.each { |opt| assert_includes task.ruby_opts, opt }
  end

  def test_the_lane_runner_gets_the_preloads
    require_relative "../scripts/test_run"
    PRELOADS.each { |opt| assert_includes TestRun::RUBY_OPTS, opt }
  end

  def test_a_plain_rake_test_runs_every_lane
    app, task = load_rakefile("TEST_SHARD" => nil)
    assert_nil task, "no TestTask: the lane runner owns the full run"
    assert app.lookup("test"), "rake test still exists"
    assert_includes File.read(File.join(ROOT, "Rakefile")), "[ '--full' ]"
  end

  def test_the_full_run_covers_the_whole_suite
    require_relative "../scripts/test_manifest"
    files = TestManifest.load(ROOT).keys
    assert_operator files.size, :>=, FILE_FLOOR
    assert_includes files, "rakefile_test.rb"
  end

  def test_outside_ci_a_green_run_records_a_suite_pass
    app, = load_rakefile("CI" => nil)
    assert_equal 2, app.lookup("test").actions.size, "test task plus the suite-pass record"
  end

  def test_in_ci_no_suite_pass_is_recorded
    app, = load_rakefile("CI" => "true")
    assert_equal 1, app.lookup("test").actions.size
  end

  # nowrite makes the task's `ruby` call print its command instead of running it.
  DRY = 'require "rake"; Rake::FileUtilsExt.nowrite(true); Rake::FileUtilsExt.verbose(true); Rake.application.run(["test"])'

  def planned_command(env)
    out, = Open3.capture2e(env, "bundle", "exec", "ruby", "-e", DRY, chdir: ROOT)
    out.lines.grep(/test_run\.rb/).join
  end

  def test_test_selects_exactly_those_files
    cmd = planned_command("TEST" => "test/rakefile_test.rb,test/run_report_test.rb", "TEST_SHARD" => "")
    assert_includes cmd, "--files test/rakefile_test.rb,test/run_report_test.rb"
    refute_includes cmd, "--full"
  end

  def test_testopts_are_forwarded_to_minitest
    cmd = planned_command("TEST" => "test/rakefile_test.rb", "TESTOPTS" => "-n /plain/ -v", "TEST_SHARD" => "")
    assert_includes cmd, "--test-opts"
    assert_includes cmd, "-n /plain/ -v"
  end

  def test_neither_set_stays_full
    cmd = planned_command("TEST" => nil, "TESTOPTS" => nil, "TEST_SHARD" => "")
    assert_includes cmd, "--full"
    refute_includes cmd, "--test-opts"
  end
end
