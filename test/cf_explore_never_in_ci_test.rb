# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "rbconfig"
require_relative "../scripts/change_config"
require_relative "../scripts/cf_explore"

# Exploratory QA never gates (PRINCIPLES.md). The engine is non-deterministic,
# so it must not run in CI, must not be reachable from the gate path, and must
# not be able to write a gate record. Four ways to break that, four checks:
# the CI refusal, the gate-path files and lane registry, the workflows, and the
# engine's own sources.
class CfExploreNeverInCiTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  ENGINE = Dir.glob(File.join(ROOT, "scripts", "cf_explore*")).sort
  GATE_PATH = %w[change_run change_gate_check change_merge_guard change_tag_guard].map { |name| File.join(ROOT, "scripts", "#{name}.rb") }
  GATE_WRITERS = /change_gate_store|ChangeGateStore|change_gate_check|change_run\b|change_merge_guard|change_tag_guard/

  def test_the_engine_sources_are_found
    names = ENGINE.map { |path| File.basename(path) }
    assert_includes names, "cf_explore.rb"
    assert_includes names, "cf_explore_cdp.js"
    assert_includes names, "cf_explore_handoff.rb"
  end

  def test_the_cli_and_the_bundle_writer_exit_2_when_ci_is_set
    Dir.mktmpdir do |root|
      %w[CI GITHUB_ACTIONS].each do |name|
        env = { name => "true", "CF_QA_SESSIONS_DIR" => root }
        _out, err, status = Open3.capture3(env, RbConfig.ruby, File.join(ROOT, "scripts", "cf_explore.rb"), "charter", "--text", "x")
        assert_equal 2, status.exitstatus, "cf_explore.rb under #{name}"
        assert_includes err, "never runs in CI"

        _out, _err, status = Open3.capture3(env, RbConfig.ruby, File.join(ROOT, "scripts", "cf_explore_handoff.rb"), "build", root)
        assert_equal 2, status.exitstatus, "cf_explore_handoff.rb under #{name}"
      end
      assert_empty Dir.children(root), "a refused run leaves nothing behind"
    end
  end

  def test_main_refuses_in_process_before_reading_any_command
    saved = ENV.to_h.slice("CI", "GITHUB_ACTIONS")
    ENV["GITHUB_ACTIONS"] = "true"
    _out, err = capture_io { assert_equal 2, CfExplore.main([ "start", "--charter", "/nonexistent" ]) }
    assert_includes err, "CI"
  ensure
    %w[CI GITHUB_ACTIONS].each { |name| saved.key?(name) ? ENV[name] = saved[name] : ENV.delete(name) }
  end

  def test_the_gate_path_never_references_the_engine
    GATE_PATH.each do |path|
      assert File.file?(path), "#{path} moved; update this test"
      refute_match(/cf_explore/, File.read(path), "#{File.basename(path)} must not reference the exploratory engine")
    end
  end

  def test_no_lane_is_the_engine_and_no_lane_script_references_it
    ChangeConfig::LANES.each { |lane| refute_match(/explor|\buat\b/, lane, "lane #{lane} looks like the engine") }
    Dir.glob(File.join(ROOT, "scripts", "change_lane_*.rb")).each do |path|
      refute_match(/cf_explore/, File.read(path), "#{File.basename(path)} must not reference the exploratory engine")
    end
  end

  def test_no_workflow_references_the_engine
    workflows = Dir.glob(File.join(ROOT, ".github", "workflows", "*.{yml,yaml}"))
    refute_empty workflows
    workflows.each do |path|
      text = File.read(path)
      refute_match(/cf_explore|qa-sessions/, text, "#{File.basename(path)} must not run exploratory QA")
    end
  end

  def test_the_engine_never_touches_the_gate_store
    ENGINE.each do |path|
      refute_match(GATE_WRITERS, File.read(path), "#{File.basename(path)} must not call the gate store or any gate script")
    end
  end

  def test_the_engine_refuses_ci_in_its_own_source
    assert_match(/GITHUB_ACTIONS/, File.read(File.join(ROOT, "scripts", "cf_explore.rb")))
    assert_match(/GITHUB_ACTIONS/, File.read(File.join(ROOT, "scripts", "cf_explore_handoff.rb")))
  end
end
