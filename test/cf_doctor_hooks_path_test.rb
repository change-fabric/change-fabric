# frozen_string_literal: true

require_relative "test_helpers"
require "open3"
require "rbconfig"
require_relative "../scripts/cf_doctor"
require_relative "../scripts/cf_cli"
require "stringio"

# cf_doctor's hooks_path check: a checkout that tracks .githooks/pre-commit
# passes only with core.hooksPath exactly .githooks; otherwise it fails and
# names the fix.
class CfDoctorHooksPathTest < Minitest::Test
  SCRIPT = File.expand_path("../scripts/cf_doctor.rb", __dir__)

  def setup
    @home = Dir.mktmpdir
    @project = Dir.mktmpdir
    git("init", "-q")
    FileUtils.mkdir_p(File.join(@project, ".githooks"))
    File.write(File.join(@project, ".githooks", "pre-commit"), "#!/bin/sh\n")
  end

  def teardown
    FileUtils.remove_entry(@home)
    FileUtils.remove_entry(@project)
  end

  def git(*args) = system("git", "-C", @project, *args, out: File::NULL, err: File::NULL) || flunk("git #{args.join(' ')}")

  def check = CfDoctor.new(home: @home).hooks_path(@project)

  def assert_fails(pattern)
    result = check
    refute result["ok"]
    assert_match pattern, result["problem"]
    assert_includes result["fix"], "config core.hooksPath .githooks"
  end

  def test_unset_fails_with_the_fix
    assert_fails(/unset/)
  end

  def test_the_relative_githooks_passes
    git("config", "core.hooksPath", ".githooks")
    assert check["ok"]
  end

  def test_any_other_value_fails
    [ File.join(@project, ".githooks"), "hooks", "./.githooks", "/tmp/elsewhere" ].each do |value|
      git("config", "core.hooksPath", value)
      assert_fails(/is #{Regexp.escape(value)}, not \.githooks/)
    end
  end

  def test_a_project_without_repo_hooks_is_not_checked
    FileUtils.rm_rf(File.join(@project, ".githooks"))
    assert_nil check
  end

  def test_the_report_and_cf_doctor_carry_the_check_for_a_project
    report = CfDoctor.new(home: @home).report(host: "codex", version: "0.166.0", probe: false, project: @project)
    refute report.dig("hooks_path", "ok")
    io = StringIO.new
    CfCli.run([ "doctor", "--host", "codex", "--project", @project ], io: io, home: @home)
    assert_match(/^hooks_path: FAIL: core.hooksPath is unset/, io.string)
  end

  def test_the_script_prints_the_failure_and_exits_1_then_passes
    env = { "HOME" => @home }
    out, status = Open3.capture2e(env, RbConfig.ruby, SCRIPT, @project)
    assert_equal 1, status.exitstatus, out
    assert_match(/hooks_path: FAIL: core.hooksPath is unset\. Fix: git -C .* config core.hooksPath .githooks/, out)
    git("config", "core.hooksPath", ".githooks")
    out, status = Open3.capture2e(env, RbConfig.ruby, SCRIPT, @project)
    assert status.success?, out
    assert_match(/hooks_path: ok/, out)
  end
end
