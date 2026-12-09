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

  def test_the_manifest_selects_the_inventory_and_lane_tests
    write("test/test_manifest_test.rb", "")
    write("test/test_run_test.rb", "")
    write("test/test_shards_test.rb", "")
    assert_equal [ :files, %w[test/test_manifest_test.rb test/test_run_test.rb test/test_shards_test.rb] ],
                 ChangedTests.selection(@dir, %w[test/manifest.yml])
  end

  def test_the_rakefile_selects_the_shard_test
    write("test/test_shards_test.rb", "")
    assert_includes ChangedTests.selection(@dir, %w[Rakefile]).last, "test/test_shards_test.rb"
  end

  def test_change_md_selects_its_explicit_tests_not_the_docs_pair
    %w[test/change_merge_guard_test.rb test/change_policy_authority_test.rb].each { |rel| write(rel, "") }
    assert_equal [ :files, %w[test/change_merge_guard_test.rb test/change_policy_authority_test.rb test/change_schema_spec_test.rb] ],
                 ChangedTests.selection(@dir, %w[CHANGE.md])
  end

  def test_skill_markdown_is_not_docs_only
    assert_equal :full, ChangedTests.selection(@dir, %w[skills/cf/SKILL.md]).first
  end

  def test_a_mapped_ruby_change_runs_only_its_tests
    assert_equal [ :files, %w[test/widget_test.rb] ], ChangedTests.selection(@dir, %w[scripts/widget.rb])
  end

  def test_one_unmapped_file_beside_a_mapped_one_runs_the_full_suite
    assert_equal [ :full, %w[Dockerfile] ], ChangedTests.selection(@dir, %w[scripts/widget.rb Dockerfile])
  end

  # Every file the provenance phase touches selects the tests that cover it,
  # so committing it never falls back to the full suite. Pairs written out
  # from the plan and the mapping ruling, not read from ChangedTests.
  def assert_maps(path, test)
    repo = File.expand_path("..", __dir__)
    assert_includes ChangedTests.for_paths(repo, [ path ]), test, "#{path} should select #{test}"
  end

  def test_each_phase1_file_maps_to_its_covering_tests
    assert_maps ".githooks/pre-commit", "test/pre_commit_hook_test.rb"
    assert_maps "CHANGE.md", "test/change_schema_spec_test.rb"
    assert_maps "CHANGE.md", "test/change_merge_guard_test.rb"
    assert_maps "Rakefile", "test/run_report_test.rb"
    assert_maps "Rakefile", "test/rakefile_test.rb"
    assert_maps "Rakefile", "test/suite_pass_cache_test.rb"
    assert_maps "install.rb", "test/install_test.rb"
    assert_maps "install.rb", "test/install_githooks_test.rb"
    assert_maps "scripts/cf_cli.rb", "test/cf_doctor_hooks_path_test.rb"
    assert_maps "scripts/cf_doctor.rb", "test/cf_doctor_test.rb"
    assert_maps "scripts/cf_doctor.rb", "test/cf_doctor_hooks_path_test.rb"
    assert_maps "scripts/changed_tests.rb", "test/changed_tests_test.rb"
    assert_maps "scripts/changed_tests.rb", "test/changed_tests_empty_selection_test.rb"
    assert_maps "scripts/test_baseline.rb", "test/test_baseline_test.rb"
    assert_maps "test/run_report.rb", "test/run_report_test.rb"
  end

  def commit_all
    git("add", "-A")
    git("-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "--no-verify", "-m", "base")
  end

  def test_a_deletion_only_commit_runs_the_full_suite
    write("config/lanes.yml", "a: 1\n")
    commit_all
    git("rm", "-q", "config/lanes.yml")
    out, status = Open3.capture2e({ "BUNDLE_GEMFILE" => GEMFILE, "CF_SUITE_PASS_DIR" => @cache }, RbConfig.ruby, SCRIPT, "staged",
                                  chdir: @dir)
    assert status.success?, out
    assert_match(%r{no test maps to: config/lanes\.yml}, out)
    assert ran?("full-suite"), out
  end

  def test_a_deleted_source_file_is_unmapped_even_with_a_basename_test
    assert_equal [ :full, %w[scripts/widget.rb] ], ChangedTests.selection(@dir, [], deleted: %w[scripts/widget.rb])
  end

  def test_a_deleted_test_file_alone_runs_nothing
    assert_equal [ :deleted_tests, %w[test/gone_test.rb] ], ChangedTests.selection(@dir, [], deleted: %w[test/gone_test.rb])
  end

  # An EXPLICIT key's mapped tests are not all of its dependents: deleting
  # scripts/cf_doctor.rb must not run only the hooks_path test.
  def test_a_deleted_file_with_an_explicit_mapping_is_still_unmapped
    write("test/cf_doctor_test.rb", "")
    write("test/cf_doctor_hooks_path_test.rb", "")
    assert_equal [ :full, %w[scripts/cf_doctor.rb] ],
                 ChangedTests.selection(@dir, [], deleted: %w[scripts/cf_doctor.rb])
  end

  def test_a_renames_old_path_brings_its_own_tests
    write("test/gear_test.rb", "")
    assert_equal [ :files, %w[test/gear_test.rb test/widget_test.rb] ],
                 ChangedTests.selection(@dir, %w[scripts/widget.rb], renamed_from: %w[scripts/gear.rb])
  end

  def test_a_rename_whose_old_path_maps_to_nothing_is_unmapped
    assert_equal [ :full, %w[scripts/legacy.rb] ], ChangedTests.selection(@dir, %w[scripts/widget.rb], renamed_from: %w[scripts/legacy.rb])
  end

  def test_staged_reports_a_rename_as_old_and_new_paths
    write("scripts/legacy_name.rb", "LEGACY = 1\n" * 20)
    commit_all
    git("mv", "scripts/legacy_name.rb", "scripts/new_name.rb")
    assert_equal({ paths: %w[scripts/new_name.rb], deleted: [], renamed_from: %w[scripts/legacy_name.rb] }, ChangedTests.staged(@dir))
  end

  def test_the_full_run_waits_on_the_suite_lock_at_most_max_wait
    write("scripts/suite_lock.rb", "")
    assert_equal "ruby scripts/suite_lock.rb --max-wait 600 -- bundle exec rake test", ChangedTests.full_command(@dir, max_wait: "600")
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
