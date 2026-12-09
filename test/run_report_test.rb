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

  def test_a_second_run_appends_rather_than_overwrites
    2.times { run_fixture("CF_RUN_REPORT" => @report) }
    assert_equal 2, File.readlines(@report).size
  end

  def test_an_error_is_counted_apart_from_a_failure
    File.write(File.join(@dir, "fixture_test.rb"), FIXTURE.sub('assert(false, "boom")', 'raise "kaboom"'))
    run_fixture("CF_RUN_REPORT" => @report)
    row = JSON.parse(File.readlines(@report).first)
    assert_equal [ 0, 1 ], [ row["failures"], row["errors"] ]
  end

  # A test file run with the Rakefile's own ruby_opts writes a report line.
  def test_the_rakefiles_ruby_opts_report_a_test_file
    require "rake"
    root = File.expand_path("..", __dir__)
    opts = nil
    Rake.with_application(Rake::Application.new) do
      Dir.chdir(root) { load "Rakefile" }
      opts = ObjectSpace.each_object(Rake::TestTask).find { |t| t.name == :test }.ruby_opts
    end
    opts = opts.map { |opt| opt == "-Itest" ? "-I#{File.join(root, 'test')}" : opt }
    _out, status = Open3.capture2e({ "CF_RUN_REPORT" => @report }, RbConfig.ruby, *opts, "fixture_test.rb", chdir: @dir)
    refute status.success?
    assert_equal "fixture_test.rb", JSON.parse(File.readlines(@report).first)["file"]
  end

  # A test that spawns its own test run (a fixture Rakefile, say) must not
  # write that nested run's rows into the outer report.
  def test_a_nested_test_run_does_not_inherit_the_report
    File.write(File.join(@dir, "inner_test.rb"), "require 'minitest/autorun'\nclass InnerTest < Minitest::Test; def test_ok = assert(true); end\n")
    File.write(File.join(@dir, "fixture_test.rb"), <<~RUBY)
      require "minitest/autorun"
      require "rbconfig"
      class OuterTest < Minitest::Test
        def test_spawns_a_nested_run
          assert system(RbConfig.ruby, "-I#{File.expand_path(__dir__)}", "-rrun_report", "inner_test.rb", out: File::NULL)
        end
      end
    RUBY
    run_fixture("CF_RUN_REPORT" => @report)
    assert_equal %w[fixture_test.rb], File.readlines(@report).map { |line| JSON.parse(line)["file"] }
  end

  def test_off_when_the_variable_is_unset
    run_fixture("CF_RUN_REPORT" => nil)
    refute File.exist?(@report)
  end
end
