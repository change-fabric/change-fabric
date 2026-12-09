# frozen_string_literal: true

require_relative "test_helpers"
require "open3"

# The repo's pre-commit hook, run in a scratch repo with a stub
# scripts/changed_tests.rb that records it was called.
class PreCommitHookTest < Minitest::Test
  HOOK = File.expand_path("../.githooks/pre-commit", __dir__)

  def setup
    @dir = Dir.mktmpdir
    git("init", "-q")
    FileUtils.mkdir_p(File.join(@dir, "scripts"))
    File.write(File.join(@dir, "scripts/changed_tests.rb"), "File.write('selected', ARGV.join(' '))\n")
  end

  def teardown = FileUtils.remove_entry(@dir)

  def git(*args) = system("git", "-C", @dir, *args, out: File::NULL, err: File::NULL) || flunk("git #{args.join(' ')}")

  def stage(rel, body)
    File.write(File.join(@dir, rel), body)
    git("add", rel)
  end

  def run_hook(env = {}) = Open3.capture2e(env, "bash", HOOK, chdir: @dir)

  def test_a_yaml_only_commit_runs_the_test_selection
    stage("lanes.yml", "a: 1\n")
    out, status = run_hook
    assert status.success?, out
    assert_equal "staged --max-wait 600", File.read(File.join(@dir, "selected"))
  end

  def test_a_file_staged_and_also_edited_is_named_in_one_warning_line
    stage("lanes.yml", "a: 1\n")
    File.write(File.join(@dir, "lanes.yml"), "a: 2\n")
    out, = run_hook
    assert_equal [ "[pre-commit] warning: staged and working tree differ for: lanes.yml" ], out.lines(chomp: true).grep(/warning/)
  end

  # A PATH holding only the named tools, so a missing one is really missing.
  def path_with(*tools)
    bin = File.join(@dir, "bin-#{tools.join('-')}")
    FileUtils.mkdir_p(bin)
    tools.each do |tool|
      path = ENV.fetch("PATH").split(":").map { |dir| File.join(dir, tool) }.find { |file| File.executable?(file) }
      File.symlink(path, File.join(bin, tool))
    end
    bin
  end

  def test_a_ruby_only_commit_runs_the_test_selection
    stage("widget.rb", "WIDGET = 1\n")
    run_hook
    assert_equal "staged --max-wait 600", File.read(File.join(@dir, "selected"))
  end

  def test_a_missing_ruby_fails_with_the_install_hint
    stage("lanes.yml", "a: 1\n")
    out, status = run_hook("PATH" => path_with("git", "bash", "env"))
    assert_equal 1, status.exitstatus, out
    assert_match(/ruby not found; install it with: brew install ruby/, out)
  end

  def test_a_missing_bundle_fails_with_the_install_hint
    stage("lanes.yml", "a: 1\n")
    out, status = run_hook("PATH" => path_with("git", "bash", "env", "ruby", "sort", "comm", "tr"))
    assert_equal 1, status.exitstatus, out
    assert_match(/bundler not found; install it with: gem install bundler && bundle install/, out)
    refute File.exist?(File.join(@dir, "selected"))
  end

  # A stub `bundle` first on PATH: records its arguments, exits RUBOCOP_EXIT.
  def with_stub_bundle(rubocop_exit: 0)
    bin = File.join(@dir, "stub-bin")
    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, "bundle"), "#!/usr/bin/env bash\necho \"$*\" >> \"#{File.join(@dir, 'bundle-calls')}\"\nexit #{rubocop_exit}\n")
    FileUtils.chmod(0o755, File.join(bin, "bundle"))
    { "PATH" => "#{bin}:#{ENV.fetch('PATH')}" }
  end

  def bundle_calls = File.exist?(File.join(@dir, "bundle-calls")) ? File.read(File.join(@dir, "bundle-calls")) : ""

  def selection_exits(code)
    File.write(File.join(@dir, "scripts/changed_tests.rb"), "puts '[suite-lock] held by pid 1'\nexit #{code}\n")
  end

  def test_nothing_staged_passes_without_running_anything
    out, status = run_hook(with_stub_bundle)
    assert status.success?, out
    refute File.exist?(File.join(@dir, "selected"))
  end

  def test_a_failing_selection_fails_the_commit
    selection_exits(1)
    stage("lanes.yml", "a: 1\n")
    out, status = run_hook(with_stub_bundle)
    assert_equal 1, status.exitstatus, out
    assert_match(/a test for the staged files failed/, out)
  end

  def test_a_lock_wait_past_the_limit_fails_naming_the_holder
    selection_exits(75)
    stage("lanes.yml", "a: 1\n")
    out, status = run_hook(with_stub_bundle)
    assert_equal 1, status.exitstatus, out
    assert_match(/held by pid 1/, out)
    assert_match(/could not take the suite lock within 10 minutes/, out)
  end

  def test_a_ruby_commit_runs_rubocop
    stage("widget.rb", "WIDGET = 1\n")
    out, status = run_hook(with_stub_bundle)
    assert status.success?, out
    assert_equal "exec rubocop\n", bundle_calls
  end

  def test_a_yaml_only_commit_skips_rubocop
    stage("lanes.yml", "a: 1\n")
    run_hook(with_stub_bundle)
    assert_equal "", bundle_calls
  end

  def test_rubocop_offenses_fail_the_commit
    stage("widget.rb", "WIDGET = 1\n")
    out, status = run_hook(with_stub_bundle(rubocop_exit: 1))
    assert_equal 1, status.exitstatus, out
    assert_match(/rubocop found offenses/, out)
  end

  def test_a_schema_file_runs_the_spec_check_and_drift_fails
    FileUtils.mkdir_p(File.join(@dir, "test"))
    File.write(File.join(@dir, "test/change_schema_spec_test.rb"), "abort 'drift'\n")
    stage("test/change_schema_spec_test.rb", File.read(File.join(@dir, "test/change_schema_spec_test.rb")))
    out, status = run_hook(with_stub_bundle)
    assert_equal 1, status.exitstatus, out
    assert_match(/CHANGE.md spec\/code drift detected/, out)
  end
end
