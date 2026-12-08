# frozen_string_literal: true

require_relative "test_helpers"
require_relative "../scripts/changed_tests"

class ChangedTestsTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    %w[test/widget_test.rb test/gear_test.rb test/helper.rb scripts/widget.rb scripts/orphan.rb].each do |rel|
      FileUtils.mkdir_p(File.dirname(File.join(@dir, rel)))
      File.write(File.join(@dir, rel), "")
    end
  end

  def teardown = FileUtils.remove_entry(@dir)

  def test_a_source_file_maps_to_its_test_and_a_test_file_to_itself
    assert_equal %w[test/gear_test.rb test/widget_test.rb],
                 ChangedTests.for_paths(@dir, %w[scripts/widget.rb test/gear_test.rb test/widget_test.rb])
  end

  def test_a_nested_test_file_stands_for_itself_and_a_source_file_finds_a_nested_test
    %w[test/models/cog_test.rb app/models/cog.rb].each do |rel|
      FileUtils.mkdir_p(File.dirname(File.join(@dir, rel)))
      File.write(File.join(@dir, rel), "")
    end
    assert_equal %w[test/models/cog_test.rb], ChangedTests.for_paths(@dir, %w[test/models/cog_test.rb])
    assert_equal %w[test/models/cog_test.rb], ChangedTests.for_paths(@dir, %w[app/models/cog.rb])
  end

  def test_files_with_no_test_and_non_ruby_files_map_to_nothing
    assert_empty ChangedTests.for_paths(@dir, %w[scripts/orphan.rb test/helper.rb README.md test/missing_test.rb])
  end

  def test_ci_runs_suite_only_when_a_workflow_runs_rake_test
    refute ChangedTests.ci_runs_suite?(@dir)
    FileUtils.mkdir_p(File.join(@dir, ".github/workflows"))
    File.write(File.join(@dir, ".github/workflows/lint.yml"), "run: bundle exec rubocop\n")
    refute ChangedTests.ci_runs_suite?(@dir)
    File.write(File.join(@dir, ".github/workflows/ci.yaml"), "run: bundle exec rake test\n")
    assert ChangedTests.ci_runs_suite?(@dir)
  end

  def test_the_command_never_invokes_rake_and_runs_real_files
    File.write(File.join(@dir, "test/widget_test.rb"), "File.write('ran', 'yes')\n")
    command = ChangedTests.command(@dir, %w[test/widget_test.rb]).delete_prefix("bundle exec ")
    refute_match(/rake|git_fixture/, command)
    assert system(command, chdir: @dir, out: File::NULL, err: File::NULL)
    assert_equal "yes", File.read(File.join(@dir, "ran"))
    File.write(File.join(@dir, "test/git_fixture.rb"), "")
    assert_includes ChangedTests.command(@dir, %w[test/widget_test.rb]), " -rgit_fixture "
  end

  # Rake's test task loads lib; a targeted run must too, or a test that
  # requires a lib file passes under rake and fails in the gate.
  def test_lib_stays_on_the_load_path_when_the_repo_has_one
    refute_includes ChangedTests.command(@dir, %w[test/widget_test.rb]), "-Ilib"
    FileUtils.mkdir_p(File.join(@dir, "lib"))
    File.write(File.join(@dir, "lib/widget.rb"), "WIDGET = 'ok'\n")
    File.write(File.join(@dir, "test/widget_test.rb"), "require 'widget'\nFile.write('ran', WIDGET)\n")
    command = ChangedTests.command(@dir, %w[test/widget_test.rb]).delete_prefix("bundle exec ")
    assert_includes command, " -Ilib "
    assert system(command, chdir: @dir, out: File::NULL, err: File::NULL)
    assert_equal "ok", File.read(File.join(@dir, "ran"))
  end
end
