# frozen_string_literal: true

require_relative "test_helpers"
require "json"
require "open3"
require "rbconfig"

# The reporter runs in a child process over a fixture file, the way the
# Rakefile loads it (-rrun_report), so this file's own run never reports.
class RunReportTest < Minitest::Test
  FIXTURE = <<~RUBY
    require "minitest/autorun"
    class FixtureTest < Minitest::Test
      def test_passes = assert(true)
      def test_skips = skip("no docker here")
      def test_fails = assert(false, "boom")
    end
  RUBY

  def setup
    @dir = Dir.mktmpdir
    File.write(File.join(@dir, "fixture_test.rb"), FIXTURE)
    @report = File.join(@dir, "report.jsonl")
  end

  def teardown = FileUtils.remove_entry(@dir)

  def run_fixture(env)
    test_dir = File.expand_path(__dir__)
    Open3.capture2e(env, RbConfig.ruby, "-I#{test_dir}", "-rrun_report", "fixture_test.rb", "--seed", "1", chdir: @dir)
  end

  def test_one_pass_one_skip_one_failure_give_one_json_line_for_the_file
    _out, status = run_fixture("CF_RUN_REPORT" => @report)
    refute status.success?
    lines = File.readlines(@report)
    assert_equal 1, lines.size
    row = JSON.parse(lines.first)
    assert_equal "fixture_test.rb", row["file"]
    assert_equal 3, row["runs"]
    assert_equal 2, row["assertions"]
    assert_equal [ { "name" => "FixtureTest#test_skips", "message" => "no docker here" } ], row["skips"]
    assert_equal 1, row["failures"]
    assert_equal 0, row["errors"]
    assert_kind_of Float, row["wall_s"]
    assert_kind_of Integer, row["pid"]
  end

  def test_a_second_run_appends_and_an_error_is_counted_apart_from_a_failure
    File.write(File.join(@dir, "fixture_test.rb"), FIXTURE.sub('assert(false, "boom")', 'raise "kaboom"'))
    2.times { run_fixture("CF_RUN_REPORT" => @report) }
    rows = File.readlines(@report).map { |line| JSON.parse(line) }
    assert_equal 2, rows.size
    assert_equal [ [ 0, 1 ] ], rows.map { |row| [ row["failures"], row["errors"] ] }.uniq
  end

  # rake test loads the reporter before every test file.
  def test_the_rakefile_loads_the_reporter_for_every_test_file
    require "rake"
    app = Rake::Application.new
    Rake.with_application(app) { Dir.chdir(File.expand_path("..", __dir__)) { load "Rakefile" } }
    task = ObjectSpace.each_object(Rake::TestTask).find { |t| t.name == :test }
    assert_includes task.ruby_opts, "-rrun_report"
  end

  def test_off_when_the_variable_is_unset
    run_fixture("CF_RUN_REPORT" => nil)
    refute File.exist?(@report)
  end
end
