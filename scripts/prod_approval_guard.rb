#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require_relative 'hook_event'

# PreToolUse (Bash): friction against an agent approving its own prod op. It
# matches raw command text and never parses shell. It denies text naming
# change_prod_approve.rb, the manual queue outside cf_run_approved.rb or
# approval_console.rb, any command run from the queue dir, and gh api calls to
# pending_deployments or environment writes.
#
# Refs under refs/cf-prod are not guarded by text: change_prod_gate.rb verifies
# every proof offline against pinned keys, so a forged ref fails. cf_run_approved.rb
# enforces receipts only for its own runs, so the queue check is bypassable
# friction (a copied or chained script gets past it); only absent ambient prod
# credentials stop that. The agent's admin token can bypass any hook: friction,
# not a sandbox. Fails silent on error.
class ProdApprovalGuard
  EVENT = 'PreToolUse'
  APPROVE_CLI = 'change_prod_approve.rb'
  QUEUE = 'cf/manual/queue'
  QUEUE_DIR = %r{cf/manual/queue/?\z}
  QUEUE_TOOLS = %w[cf_run_approved.rb approval_console.rb].freeze
  # Deleted once the agent token is non-admin (plan Phase B).
  PENDING = %r{repos/[^/\s]+/[^/\s]+/actions/runs/[^/\s]+/pending_deployments}
  ENVIRONMENTS = %r{repos/[^/\s]+/[^/\s]+/environments(?:/|\b)}
  METHOD_WRITE = /(?:-X|--method)[\s=]*['"]?(?:PUT|POST|PATCH|DELETE)\b/
  FIELD_FLAG = /\s(?:-f|-F|--field|--raw-field|--input)(?:\s|=)/
  EXPLICIT_GET = /(?:-X|--method)[\s=]*['"]?GET\b/

  def initialize(event) = @event = event

  def emit(io = $stdout)
    reason = denial
    io.puts(JSON.generate(deny(reason))) if reason
  rescue StandardError
    nil
  end

  def denial
    return unless @event['tool_name'] == 'Bash'

    input = @event['tool_input']
    command = input.is_a?(Hash) ? input['command'].to_s : ''
    return "a shell command naming #{APPROVE_CLI}" if command.include?(APPROVE_CLI)
    return queue_reason if @event['cwd'].to_s.match?(QUEUE_DIR)
    return queue_reason if command.include?(QUEUE) && !queue_tool?(command)
    return 'a gh api call to pending_deployments' if command.match?(PENDING)
    return 'a gh api write to a repository environment' if env_write?(command)

    nil
  end

  private

  def queue_reason = 'a shell command touching the manual queue outside the approved runner'

  # The first two whitespace tokens: ruby, then the runner or console script.
  def queue_tool?(command)
    first, second = command.split
    first == 'ruby' && QUEUE_TOOLS.include?(File.basename(second.to_s))
  end

  # An explicit GET turns -f/-F into query parameters: a read. It never
  # exempts a write method named anywhere else in the same command.
  def env_write?(command)
    return false unless command.match?(ENVIRONMENTS)

    command.match?(METHOD_WRITE) || (command.match?(FIELD_FLAG) && !command.match?(EXPLICIT_GET))
  end

  def deny(reason)
    {
      hookSpecificOutput: {
        hookEventName: EVENT,
        permissionDecision: 'deny',
        permissionDecisionReason: "[cf:prod] #{reason}. Production approvals and queued scripts are human-gated: " \
                                  'run queued scripts with `ruby cf_run_approved.rb <script>` after a phone approval, ' \
                                  'and run change_prod_approve.rb yourself in a real terminal. If this text only mentions ' \
                                  'the path (a PR body, commit message or note), write it to a file with the Write tool ' \
                                  'and pass --body-file or `git commit -F <file>`.'
      }
    }
  end
end

if __FILE__ == $PROGRAM_NAME
  event = HookEvent.read
  HookEvent.instrument('prod_approval_guard', event) { ProdApprovalGuard.new(event).emit }
end
