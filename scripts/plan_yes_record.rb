#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'time'
require_relative 'hook_event'

# PreToolUse and PostToolUse hook for the question `cf plan challenge` prepares.
# Before the question it notes the call, only when the call carries the stored
# question and nothing else, so an answer the model filled in is not noted.
# After it, it records a yes to the saved plan only when the person picked it in
# that noted call. It prints nothing, never answers and never denies, and on
# any doubt or error it records nothing.
class PlanYesRecord
  def initialize(event, clock: -> { Time.now.utc })
    @event = event
    @clock = clock
  end

  def run
    return unless @event['tool_name'] == 'AskUserQuestion'

    require_relative 'plan_run'
    case @event['hook_event_name']
    when 'PreToolUse' then mark
    when 'PostToolUse' then answer
    end
    nil
  rescue StandardError, ScriptError
    nil
  end

  private

  def mark
    pending = read_pending
    return unless pending && @event['tool_input'] == pending['question']

    id = @event['tool_use_id']
    PlanRun.new.save_pending_yes(@event['session_id'], pending.merge('tool_use_id' => id)) if present?(id)
  end

  # The pending file is good for one answer, so it goes before anything else.
  def answer
    pending = read_pending
    return unless pending && about?(pending)

    File.delete(@path)
    return unless yes?(pending)

    area, slug = pending['ref'].split('/', 2)
    PlanRun.new(clock: @clock).record_asked(area, slug, pending['digest'], dir: pending['dir'],
                                                                          origin: pending['origin'], host: 'claude',
                                                                          session: @event['session_id'],
                                                                          tool_use_id: pending['tool_use_id'])
  end

  def read_pending
    @path = PlanRun.pending_yes_path(@event['session_id'])
    return unless @path && File.file?(@path) && !File.symlink?(@path)

    data = JSON.parse(File.read(@path, encoding: Encoding::UTF_8))
    data if data.is_a?(Hash) && data['question'].is_a?(Hash)
  end

  def about?(pending)
    text = pending['question']['questions'].first['question']
    Array(@event.dig('tool_input', 'questions')).any? { |question| question['question'] == text }
  end

  def yes?(pending)
    asked = pending['question']['questions']
    sides = @event.values_at('tool_input', 'tool_response')
    !@event.key?('agent_id') &&
      pending['session'] == @event['session_id'] && names_its_plan?(pending) &&
      present?(pending['tool_use_id']) && pending['tool_use_id'] == @event['tool_use_id'] &&
      sides.all? { |side| picked?(side, asked) } &&
      @clock.call <= Time.iso8601(pending['expires_at'])
  end

  # The person said yes to the plan and version in the question, so those must
  # be the ones recorded.
  def names_its_plan?(pending)
    expected = PlanRun.yes_question(*pending.values_at('ref', 'digest', 'code'))
    JSON.generate(pending['question']) == JSON.generate(expected)
  end

  # A timeout, a typed reply or a note beside the pick is not a plain yes.
  def picked?(side, asked)
    side.is_a?(Hash) && side['questions'] == asked &&
      side['answers'] == { asked.first['question'] => PlanRun::YES_LABEL } &&
      !side.key?('afkTimeoutMs') && !side.key?('response') &&
      [ nil, {} ].include?(side['annotations'])
  end

  def present?(value) = value.is_a?(String) && !value.empty?
end

if __FILE__ == $PROGRAM_NAME
  event = HookEvent.read
  HookEvent.instrument('plan_yes_record', event) { PlanYesRecord.new(event).run }
end
