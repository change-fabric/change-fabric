# frozen_string_literal: true

require_relative "test_helpers"
require "open3"
require_relative "#{SKILL_SCRIPTS}/doctrine_digest"
require_relative "#{SKILL_SCRIPTS}/model_role_guard"
require_relative "#{SKILL_SCRIPTS}/change_autopilot"

# Phase 6 doctrine levels: the resolution chain, its stability within a
# session, the per-level digest snapshots, and the risk bump deny.
class DoctrineLevelTest < Minitest::Test
  include SkillTempHome

  FIXTURES = File.expand_path("fixtures/doctrine", __dir__)
  CLIENT_REMOTE = -> { "origin\thttps://github.com/some-client/their-app.git (fetch)\n" }

  def write_level_file(value)
    FileUtils.mkdir_p(File.join(@home, ".claude", "cf"))
    File.write(File.join(@home, ".claude", "cf", "doctrine_level"), "#{value}\n")
  end

  def test_chain_order_env_then_file_then_tier
    assert_equal "strict", ModelRoles.doctrine_level(tier: "haiku", env: {}, home: @home)
    assert_equal "standard", ModelRoles.doctrine_level(tier: "sonnet", env: {}, home: @home)
    assert_equal "lean", ModelRoles.doctrine_level(tier: "opus", env: {}, home: @home)
    assert_equal "lean", ModelRoles.doctrine_level(tier: "fable", env: {}, home: @home)
    assert_equal "standard", ModelRoles.doctrine_level(tier: "unknown", env: {}, home: @home)
    write_level_file("strict")
    assert_equal "strict", ModelRoles.doctrine_level(tier: "opus", env: {}, home: @home)
    assert_equal "lean", ModelRoles.doctrine_level(tier: "opus", env: { "CF_DOCTRINE_LEVEL" => "lean" }, home: @home)
    assert_equal "strict", ModelRoles.doctrine_level(tier: "opus", env: { "CF_DOCTRINE_LEVEL" => "bogus" }, home: @home)
  end

  def test_session_level_is_fixed_at_first_resolution
    first = ModelRoles.session_doctrine("s1", model: "claude-opus-5-5", env: {}, home: @home)
    assert_equal({ "level" => "lean", "tier" => "opus" }, first)
    write_level_file("strict")
    again = ModelRoles.session_doctrine("s1", model: "claude-haiku-4-5", env: { "CF_DOCTRINE_LEVEL" => "strict" }, home: @home)
    assert_equal first, again
    assert_equal "lean", SkillRegistry.session_level(env: { "CF_DOCTRINE_LEVEL" => "strict" }, home: @home, session: "s1")
  end

  def digest(level)
    DoctrineDigest.new({ "session_id" => "" }, remote_v: CLIENT_REMOTE, level: level).lines.join("\n") + "\n"
  end

  def test_digests_match_the_level_snapshots
    ModelRoles::LEVELS.each do |level|
      assert_equal File.read(File.join(FIXTURES, "#{level}.txt")), digest(level), "#{level} digest drifted"
    end
  end

  def test_digests_differ_as_the_matrix_says
    lean, standard, strict = %w[lean standard strict].map { |level| digest(level) }
    [ lean, standard, strict ].each do |text|
      assert_includes text, "spec and the tests conflict"
      assert_includes text, "this needs a plan"
      refute_includes text, "attribution footer"
    end
    refute_includes lean, "run the check and quote its output"
    assert_includes standard, "run the check and quote its output"
    refute_includes standard, "3-line plan"
    assert_includes strict, "3-line plan"
    assert_includes strict, "Haiku agents"
    assert_includes lean, "CF_DOCTRINE_LEVEL=strict"
    refute_includes strict, "CF_DOCTRINE_LEVEL=strict"
  end

  def test_the_hook_list_is_identical_at_every_level
    script = 'require "json"; load ARGV[0]; puts JSON.generate(Install::Installer::HOOKS)'
    lists = ModelRoles::LEVELS.map do |level|
      out, status = Open3.capture2({ "CF_DOCTRINE_LEVEL" => level }, RbConfig.ruby, "-e", script,
                                   File.expand_path("../install.rb", __dir__))
      assert status.success?
      out
    end
    assert_equal 1, lists.uniq.size
  end

  def guard(command, session:, tool: "Bash", env: {})
    input = tool == "Bash" ? { "command" => command } : { "file_path" => command }
    io = StringIO.new
    ModelRoleGuard.new({ "tool_name" => tool, "tool_input" => input, "session_id" => session },
                       env: env, home: @home).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string)["hookSpecificOutput"]
  end

  def test_a_lean_session_issuing_a_prod_command_is_denied_with_the_handoff
    ModelRoles.session_doctrine("lean-s", model: "claude-opus-5-5", env: {}, home: @home)
    out = guard("ruby ~/.claude/cf/bin/change_prod_run.rb --env prod", session: "lean-s")
    assert_equal "deny", out["permissionDecision"]
    assert_includes out["permissionDecisionReason"], "CF_DOCTRINE_LEVEL=strict"
    assert_includes out["permissionDecisionReason"], "model_role_guard/risk_bump"
  end

  def test_each_risk_class_is_caught_and_ordinary_work_is_not
    ModelRoles.session_doctrine("std-s", model: "claude-sonnet-4-6", env: {}, home: @home)
    assert_equal "deny", guard("terraform -chdir=infra apply", session: "std-s")["permissionDecision"]
    assert_equal "deny", guard("git push origin skills/v1.2.3", session: "std-s")["permissionDecision"]
    assert_equal "deny", guard("main.tf", session: "std-s", tool: "Write")["permissionDecision"]
    assert_equal "deny", guard("cd x && change_prod_run.rb --env prod", session: "std-s")["permissionDecision"]
    assert_nil guard("cat scripts/change_prod_gate.rb", session: "std-s")
    assert_nil guard("git diff -- scripts/change_prod_gate.rb", session: "std-s")
    assert_nil guard("ruby -Itest test/change_prod_gate_test.rb", session: "std-s")
    assert_equal "deny", guard("git -C . push origin skills/v1.2.3", session: "std-s")["permissionDecision"]
    assert_equal "deny", guard("git push origin app/v1.2.3", session: "std-s")["permissionDecision"]
    assert_nil guard("git push origin HEAD", session: "std-s")
    assert_nil guard("git push -u origin feature/value", session: "std-s")
    assert_nil guard("terraform plan", session: "std-s")
    assert_equal "deny", guard("cd infra && TF_LOG=1 terraform apply", session: "std-s")["permissionDecision"]
    assert_nil guard('rg "terraform apply" .', session: "std-s")
    assert_nil guard('printf "terraform apply\\n"', session: "std-s")
    assert_nil guard("cat docs/terraform apply.md", session: "std-s")
  end

  def test_a_strict_session_or_env_is_allowed
    ModelRoles.session_doctrine("strict-s", model: "claude-haiku-4-5", env: {}, home: @home)
    assert_nil guard("git push origin --tags", session: "strict-s")
    ModelRoles.session_doctrine("lean-2", model: "claude-opus-5-5", env: {}, home: @home)
    assert_nil guard("git push origin --tags", session: "lean-2", env: { "CF_DOCTRINE_LEVEL" => "strict" })
  end

  def test_a_risk_denial_is_logged_under_the_risk_bump_rule
    path = File.join(@home, "events.jsonl")
    out = { hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "deny" } }.to_json
    ENV["CF_GUARD_EVENTS_PATH"] = path
    HookEvent.observe("model_role_guard", { "session_id" => "x", "tool_name" => "Bash" }, out, home: @home)
    rows = File.readlines(HookEvent.events_path(@home)).map { |line| JSON.parse(line) }
    assert_equal "model_role_guard/risk_bump", rows.find { |r| r["type"] == "intervention" }["rule_id"]
  ensure
    ENV.delete("CF_GUARD_EVENTS_PATH")
  end

  def test_haiku_sessions_are_not_autopilot_eligible
    ModelRoles.session_doctrine("h", model: "claude-haiku-4-5", env: {}, home: @home)
    ModelRoles.session_doctrine("o", model: "claude-opus-5-5", env: {}, home: @home)
    refute ModelRoles.autopilot_eligible?("h", home: @home)
    assert ModelRoles.autopilot_eligible?("o", home: @home)
    assert_nil ChangeAutopilot.waive!("review", guard: "t", session: "h")
  end
end
