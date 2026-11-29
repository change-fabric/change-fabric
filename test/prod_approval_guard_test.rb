# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require_relative "../scripts/prod_approval_guard"

class ProdApprovalGuardTest < Minitest::Test
  QUEUE = "~/.claude/cf/manual/queue"

  def decide(command, tool: "Bash", cwd: Dir.pwd)
    io = StringIO.new
    ProdApprovalGuard.new({ "tool_name" => tool, "cwd" => cwd, "tool_input" => { "command" => command } }).emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecision")
  end

  def reason(command, cwd: Dir.pwd)
    io = StringIO.new
    ProdApprovalGuard.new({ "tool_name" => "Bash", "cwd" => cwd, "tool_input" => { "command" => command } }).emit(io)
    JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  def assert_denied(command, **opts) = assert_equal("deny", decide(command, **opts), command)

  def assert_allowed(command, **opts) = assert_nil(decide(command, **opts), command)

  def test_denies_any_mention_of_the_human_only_approval_tool
    assert_denied "ruby ~/.claude/cf/bin/change_prod_approve.rb 1234 --remote"
    assert_denied "cd repo && ruby scripts/change_prod_approve.rb abc"
    assert_denied "bash -c 'ruby /x/change_prod_approve.rb abc'"
    assert_denied "echo 1 | ruby change_prod_approve.rb abc"
  end

  def test_denies_pending_deployments
    assert_denied "gh api repos/o/r/actions/runs/9/pending_deployments"
    assert_denied "gh api -X POST repos/o/r/actions/runs/9/pending_deployments -f state=approved"
  end

  def test_environment_writes_are_denied_and_reads_allowed
    assert_denied "gh api -X PUT repos/o/r/environments/prod"
    assert_denied "gh api --method DELETE repos/o/r/environments/prod"
    assert_denied "gh api repos/o/r/environments/prod -f x=y"
    assert_denied "gh api repos/o/r/environments/prod --input body.json"
    assert_allowed "gh api repos/o/r/environments"
    assert_allowed "gh api repos/o/r/environments/prod"
  end

  def test_environment_writes_in_equals_form_are_denied
    assert_denied "gh api repos/o/r/environments/prod --field=name=main"
    assert_denied "gh api repos/o/r/environments/prod --raw-field=x=y"
    assert_denied "gh api repos/o/r/environments/prod --input=body.json"
    assert_denied "gh api repos/o/r/environments/prod -f=x=y"
    assert_denied "gh api repos/o/r/environments/prod -F=x=y"
  end

  def test_explicit_get_with_query_fields_is_a_read
    assert_allowed "gh api -X GET repos/o/r/environments -f per_page=10"
    assert_allowed "gh api --method GET repos/o/r/environments -f per_page=10"
  end

  def test_unrelated_get_does_not_exempt_an_environment_write
    assert_denied "gh api repos/o/r/environments/prod -X PUT --input p.json; gh api repos/o/r -X GET"
  end

  def test_heredoc_commit_mentioning_cf_prod_is_allowed
    assert_allowed "git commit -F - <<EOF\nfix refs/cf-prod/claims docs\nEOF"
    assert_allowed "gh pr create --body \"$(cat <<'EOF'\nrefs/cf-prod notes\nEOF\n)\""
  end

  def test_git_ref_writes_are_allowed_because_the_gate_is_the_enforcer
    assert_allowed "git push origin refs/cf-prod/approvals/x"
    assert_allowed "git update-ref --stdin"
    assert_allowed "git fast-import"
  end

  def test_the_approved_runner_and_console_may_name_the_queue
    assert_allowed "ruby ~/.claude/cf/bin/cf_run_approved.rb #{QUEUE}/0001-x.sh"
    assert_allowed "ruby ~/.claude/cf/bin/approval_console.rb request --type run-script --script #{QUEUE}/0001-x.sh --no-wait"
  end

  def test_other_queue_use_is_denied
    assert_denied "bash #{QUEUE}/0001-x.sh"
    assert_denied "cat #{QUEUE}/0001-x.sh | sh"
    assert_denied "ls #{QUEUE}"
  end

  def test_any_command_in_the_queue_dir_is_denied_even_with_the_runner_prefix
    cwd = File.expand_path(QUEUE)
    assert_denied "ls", cwd: cwd
    assert_denied "ruby ~/.claude/cf/bin/cf_run_approved.rb 0001-x.sh", cwd: cwd
  end

  def test_deny_reason_names_the_human_path_and_body_file
    text = reason("ruby change_prod_approve.rb abc")
    assert_includes text, "real terminal"
    assert_includes text, "--body-file"
  end

  def test_ignores_other_tools_and_unrelated_commands
    assert_nil decide("ruby change_prod_approve.rb abc", tool: "Read")
    assert_allowed "git status"
  end

  def test_fails_silent_on_a_malformed_event
    io = StringIO.new
    ProdApprovalGuard.new({ "tool_name" => "Bash", "tool_input" => "oops" }).emit(io)
    assert_empty io.string
    ProdApprovalGuard.new(nil).emit(io)
    assert_empty io.string
  end
end
