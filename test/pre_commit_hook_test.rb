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
    assert_equal "staged", File.read(File.join(@dir, "selected"))
  end

  def test_a_file_staged_and_also_edited_is_named_in_one_warning_line
    stage("lanes.yml", "a: 1\n")
    File.write(File.join(@dir, "lanes.yml"), "a: 2\n")
    out, = run_hook
    assert_equal [ "[pre-commit] warning: staged and working tree differ for: lanes.yml" ], out.lines(chomp: true).grep(/warning/)
  end

  def test_a_missing_ruby_fails_with_the_install_hint
    bin = File.join(@dir, "bin")
    FileUtils.mkdir_p(bin)
    %w[git bash env].each do |tool|
      path = ENV.fetch("PATH").split(":").map { |dir| File.join(dir, tool) }.find { |file| File.executable?(file) }
      File.symlink(path, File.join(bin, tool))
    end
    stage("lanes.yml", "a: 1\n")
    out, status = run_hook("PATH" => bin)
    assert_equal 1, status.exitstatus, out
    assert_match(/ruby not found; install Ruby/, out)
  end
end
