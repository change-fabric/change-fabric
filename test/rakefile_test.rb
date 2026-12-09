# frozen_string_literal: true

require_relative "test_helpers"
require "rake"
require "rake/testtask"

# What the Rakefile must keep doing: preload the fixture guard, the hang
# watchdog and the run reporter before every test file; find the whole suite
# with its glob; and, outside CI, record a suite pass after a green run.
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

  def test_every_test_file_gets_the_three_preloads
    _app, task = load_rakefile
    %w[-Itest -rgit_fixture -rhang_watchdog -rrun_report].each { |opt| assert_includes task.ruby_opts, opt }
  end

  def test_the_glob_finds_the_whole_suite
    _app, task = load_rakefile("TEST_SHARD" => nil)
    files = Dir.glob(task.pattern, base: ROOT)
    assert_operator files.size, :>=, FILE_FLOOR
    assert_includes files, "test/rakefile_test.rb"
  end

  def test_outside_ci_a_green_run_records_a_suite_pass
    app, = load_rakefile("CI" => nil)
    assert_equal 2, app.lookup("test").actions.size, "test task plus the suite-pass record"
  end

  def test_in_ci_no_suite_pass_is_recorded
    app, = load_rakefile("CI" => "true")
    assert_equal 1, app.lookup("test").actions.size
  end
end
