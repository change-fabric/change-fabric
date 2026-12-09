# frozen_string_literal: true

require_relative "test_helpers"
require "open3"
require "rbconfig"
require_relative "../scripts/changed_tests"
require_relative "../scripts/suite_pass_cache"

# The pre-commit selection never passes a commit having run zero tests: a path
# no test maps to runs the full suite (or reuses a suite-pass for the staged
# tree), and a docs-only commit runs the docs and schema tests by name.
class ChangedTestsEmptySelectionTest < Minitest::Test
  SCRIPT = File.expand_path("../scripts/changed_tests.rb", __dir__)
  GEMFILE = File.expand_path("../Gemfile", __dir__)
  DOCS_TESTS = %w[test/docs_check_test.rb test/change_schema_spec_test.rb].freeze

  def setup
    @dir = Dir.mktmpdir
    @cache = Dir.mktmpdir
    git("init", "-q", "-b", "main")
    write("scripts/widget.rb", "")
    write("test/widget_test.rb", "File.write('ran-widget', 'yes')\n")
    DOCS_TESTS.each { |rel| write(rel, "File.write('ran-#{File.basename(rel, '.rb')}', 'yes')\n") }
    # The full suite here is a Rakefile whose test task leaves a marker.
    write("Rakefile", "task(:test) { File.write('ran-full-suite', 'yes') }\n")
  end

  def teardown
    FileUtils.remove_entry(@dir)
    FileUtils.remove_entry(@cache)
  end

  def write(rel, body)
    FileUtils.mkdir_p(File.dirname(File.join(@dir, rel)))
    File.write(File.join(@dir, rel), body)
  end

  def git(*args) = system("git", "-C", @dir, *args, out: File::NULL, err: File::NULL) || flunk("git #{args.join(' ')}")

  def staged_run(*paths)
    git("add", "--", *paths)
    env = { "BUNDLE_GEMFILE" => GEMFILE, "CF_SUITE_PASS_DIR" => @cache }
    SuitePassCache::FILTER_VARS.each { |name| env[name] = nil }
    Open3.capture2e(env, RbConfig.ruby, SCRIPT, "staged", chdir: @dir)
  end

  def ran?(name) = File.exist?(File.join(@dir, "ran-#{name}"))

  def test_a_yaml_only_change_runs_the_full_suite
    write("config/lanes.yml", "a: 1\n")
    out, status = staged_run("config/lanes.yml")
    assert status.success?, out
    refute_match(/no test file maps/, out)
    assert_match(%r{no test maps to: config/lanes\.yml}, out)
    assert ran?("full-suite"), out
  end

  def test_a_yaml_only_change_reuses_a_suite_pass_for_the_staged_tree
    write("config/lanes.yml", "a: 1\n")
    git("add", "config/lanes.yml")
    tree = Dir.chdir(@dir) { `git write-tree`.strip }
    with_env("CF_SUITE_PASS_DIR" => @cache) do
      FileUtils.mkdir_p(@cache)
      File.write(File.join(@cache, SuitePassCache.key(@dir, tree)), "#{tree}\n")
    end
    out, status = staged_run("config/lanes.yml")
    assert status.success?, out
    assert_match(/suite-pass cache hit/, out)
    refute ran?("full-suite"), out
  end

  def test_a_markdown_only_change_runs_the_docs_and_schema_tests_by_name
    write("docs/guide.md", "# Guide\n")
    out, status = staged_run("docs/guide.md")
    assert status.success?, out
    DOCS_TESTS.each do |rel|
      assert_includes out, rel
      assert ran?(File.basename(rel, ".rb")), out
    end
    refute ran?("full-suite"), out
  end

  def test_change_md_and_skill_markdown_are_not_docs_only
    assert_equal [ :files, %w[test/change_schema_spec_test.rb] ], ChangedTests.selection(@dir, %w[CHANGE.md])
    assert_equal :full, ChangedTests.selection(@dir, %w[skills/cf/SKILL.md]).first
  end

  def test_a_mapped_ruby_change_still_runs_only_its_tests
    assert_equal [ :files, %w[test/widget_test.rb] ], ChangedTests.selection(@dir, %w[scripts/widget.rb])
    assert_equal :full, ChangedTests.selection(@dir, %w[scripts/widget.rb Dockerfile]).first
  end

  # Every file the provenance phase touches selects the tests that cover it,
  # so committing it never falls back to the full suite.
  PHASE1 = {
    ".githooks/pre-commit" => %w[test/pre_commit_hook_test.rb],
    "CHANGE.md" => %w[test/change_schema_spec_test.rb test/change_merge_guard_test.rb],
    "Rakefile" => %w[test/run_report_test.rb],
    "install.rb" => %w[test/install_test.rb test/install_githooks_test.rb],
    "scripts/cf_cli.rb" => %w[test/cf_doctor_hooks_path_test.rb],
    "scripts/cf_doctor.rb" => %w[test/cf_doctor_test.rb test/cf_doctor_hooks_path_test.rb],
    "scripts/changed_tests.rb" => %w[test/changed_tests_test.rb test/changed_tests_empty_selection_test.rb],
    "scripts/test_baseline.rb" => %w[test/test_baseline_test.rb],
    "test/run_report.rb" => %w[test/run_report_test.rb]
  }.freeze

  def test_each_phase1_file_maps_to_its_covering_tests
    repo = File.expand_path("..", __dir__)
    PHASE1.each do |path, tests|
      tests.each { |test| assert_includes ChangedTests.for_paths(repo, [ path ]), test, path }
    end
    kind, = ChangedTests.selection(repo, PHASE1.keys + PHASE1.values.flatten.uniq)
    assert_equal :files, kind
  end

  def test_the_exit_status_is_the_full_runs_status
    write("Rakefile", "task(:test) { abort 'suite failed' }\n")
    write("run.sh", "true\n")
    out, status = staged_run("Rakefile", "run.sh")
    refute status.success?, out
  end

  def with_env(vars)
    saved = vars.keys.to_h { |key| [ key, ENV.fetch(key, nil) ] }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    saved.each { |key, value| ENV[key] = value }
  end
end
