#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require_relative 'hook_event'
require_relative 'model_roles'
require_relative 'guarded_command'

# PreToolUse hook. Advisory part: a skill that spawns an agent as prose declares its
# role with a leading `[role:<role>]` tag. When the spawn's model differs from
# that role's model in the install snapshot, or the spawn names no model at all
# (it then inherits the orchestrator tier), warn in additionalContext. It never
# denies and never exits nonzero. It reads the snapshot only, never live env or
# user files, so it agrees with the skills install.rb rendered. Workflow
# agent() calls are linted statically instead (test/model_roles_lint_test.rb).
# Disabled with CF_MODEL_ROLE_GUARD=0.
#
# Risk bump (deny, rule model_role_guard/risk_bump): a prod, infra, or release
# tool call from a session whose stored doctrine level is not strict is denied
# with the handoff line. The parent level never changes; the work moves to a new
# session started with CF_DOCTRINE_LEVEL=strict. CF_MODEL_ROLE_GUARD=0 does not
# silence it.
class ModelRoleGuard
  EVENT = 'PreToolUse'
  TOOLS = %w[Agent Task].freeze
  HOST = 'claude'
  TAG = /\A\s*\[role:(?<role>[a-z]+)\]/
  RISK_COMMANDS = {
    # Only a change_prod_* script in command position (alone or after ruby and
    # its flags), never a filename passed to cat, git diff, or a test run.
    'prod' => %r{(?:\A|[;&|(]\s*)(?:\w+=\S*\s+)*(?:\S*ruby\s+(?:-\S+\s+)*)?(?:\S*/)?change_prod_\w+(?<!_test)(?:\.rb)?(?=\s|\z)},
    # terraform as the executed command (after env assignments), never a mention
    # inside rg, printf, or cat arguments.
    'infra' => /(?:\A|[;&|(]\s*)(?:\w+=\S*\s+)*(?:\S*\/)?terraform\s+(?:-chdir=\S+\s+)?apply\b/
  }.freeze
  # A pushed tag: --tags, --follow-tags, refs/tags/..., or a <track>/v<digit> ref.
  TAG_ARG = %r{\A(?:--tags|--follow-tags|(?:\+?refs/tags/|[\w.-]+/v\d).*)\z}
  WRITE_TOOLS = %w[Write Edit MultiEdit].freeze
  HANDOFF = 'Run it in a new subagent or worktree session started with CF_DOCTRINE_LEVEL=strict; ' \
            'this session keeps its level.'

  def initialize(event, snapshot_path: ModelRoles.default_snapshot_path, env: ENV, home: Dir.home)
    @event = event
    @snapshot_path = snapshot_path
    @env = env
    @home = home
  end

  def emit(io = $stdout)
    risk = risk_class
    return deny(io, risk) if risk && !strict?

    text = warning
    io.puts(JSON.generate(hookSpecificOutput: { hookEventName: EVENT, additionalContext: text })) if text
  rescue StandardError
    nil
  end

  # The warning text, or nil when the spawn is fine or cannot be judged.
  def warning
    return nil if @env['CF_MODEL_ROLE_GUARD'] == '0'
    return nil unless TOOLS.include?(@event['tool_name'])

    input = @event['tool_input']
    return nil unless input.is_a?(Hash)

    role = role_of(input)
    return nil unless role

    expected = ModelRoles.snapshot_roles(HOST, path: @snapshot_path)&.dig(role)
    return nil unless expected

    actual = input['model'].to_s
    return nil if actual == expected

    detail = actual.empty? ? 'no model (it inherits the orchestrator tier)' : "model #{actual}"
    "[cf model roles] This spawn is tagged [role:#{role}], whose model is #{expected}, but it has #{detail}. " \
      'Pass the role model, or drop the tag if the override is deliberate. Advisory only; ' \
      'CF_MODEL_ROLE_GUARD=0 silences this.'
  end

  # The risk class of this tool call, or nil.
  def risk_class
    input = @event['tool_input']
    return nil unless input.is_a?(Hash)
    return 'infra' if WRITE_TOOLS.include?(@event['tool_name']) && input['file_path'].to_s.end_with?('.tf')
    return nil unless @event['tool_name'] == 'Bash'

    command = input['command'].to_s
    return 'release' if release_push?(command)

    RISK_COMMANDS.find { |_, pattern| command.match?(pattern) }&.first
  end

  private

  # GuardedCommand parses every `git [opts] push` segment, so `git -C . push`
  # counts too.
  def release_push?(command)
    GuardedCommand.push_args(command).any? { |args| args.any? { |arg| arg.match?(TAG_ARG) } }
  rescue ArgumentError
    false
  end

  def strict?
    return true if @env['CF_DOCTRINE_LEVEL'].to_s.strip.downcase == 'strict'

    ModelRoles.session_doctrine(@event['session_id'], model: @event['model'], env: @env, home: @home)['level'] == 'strict'
  end

  def deny(io, risk)
    reason = "[cf doctrine] #{risk} work needs doctrine level strict. #{HANDOFF} (model_role_guard/risk_bump)"
    io.puts(JSON.generate(hookSpecificOutput: { hookEventName: EVENT, permissionDecision: 'deny', permissionDecisionReason: reason }))
  end

  def role_of(input)
    description = input['description'].to_s
    tag = description.match(TAG) || input['prompt'].to_s.match(TAG)
    role = tag && tag[:role]
    ModelRoles::ROLES.include?(role) ? role : nil
  end
end

if __FILE__ == $PROGRAM_NAME
  event = HookEvent.read
  HookEvent.instrument('model_role_guard', event) { ModelRoleGuard.new(event).emit }
end
