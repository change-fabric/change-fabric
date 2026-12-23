#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'timeout'
require_relative 'hook_event'
require_relative 'skill_registry'
require_relative 'skill_store'

# SessionStart hook: deterministically fingerprints the working directory by its
# marker files and announces which auto-skills apply, once. Marker files include
# Gemfile and *.gemspec. This is the cheap, reliable counterpart to per-edit
# routing: project type is a file-presence question, not one worth an LLM call.
# Per-edit surfacing still fires on file type regardless, so a missed
# fingerprint never suppresses a skill. The same output also names the other live
# sessions in this repo (LiveSessions), at every start except after a compaction.
class SkillDetect
  EVENT = 'SessionStart'
  DETECTION_TIMEOUT = 2
  # All the time the list of other sessions may take, loading its code included.
  OTHERS_TIMEOUT = 0.9

  # The other live sessions in the event's repo, as text, or nil. The thread is
  # the outer limit: a child of claude or git that keeps its output open would
  # otherwise be waited for after the command itself has ended.
  def self.others(event, timeout: OTHERS_TIMEOUT)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    thread = Thread.new do
      Thread.current.report_on_exception = false
      require_relative 'live_sessions'
      left = timeout - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
      LiveSessions.notice(cwd: (event['cwd'] || Dir.pwd).to_s, own: event['session_id'], within: left) if left.positive?
    end
    thread.value if thread.join(timeout)
  end

  # `others` is a callable giving the text about other sessions, or nil.
  def initialize(event, skills: nil, timeout: DETECTION_TIMEOUT, level: nil, others: nil)
    @event = event
    @skills = skills
    @timeout = timeout
    @level = level
    @others = others
  end

  def emit(io = $stdout)
    # HOME is not a project, and walking it from inside a C-level directory
    # scan can outlast the timeout below, which cannot interrupt one.
    return if home?

    return resurface(io) if compaction?

    text = [ skills_line, others_text ].compact.join("\n\n")
    io.puts(JSON.generate(context(text))) unless text.empty?
  end

  private

  # A session can start in HOME or another large tree. Fingerprinting is
  # optional context; abandon the scan before it can block startup.
  def skills_line
    active = Timeout.timeout(@timeout) { registry.select { |skill| skill.surfaces_at?(level) && skill.detected?(cwd) } }
    fresh = announce(active.map(&:name))
    return if fresh.empty?

    "[cf] Auto-skills active for this project: #{fresh.join(', ')}. " \
      'Their guidance will be surfaced automatically as you change matching files.'
  rescue Timeout::Error
    nil
  end

  # Optional context as well: whatever goes wrong, the session starts as before.
  def others_text
    @others&.call
  rescue StandardError, LoadError
    nil
  end

  def registry = @skills ||= SkillRegistry.load

  # Fixed per hook process. A rubric whose min_level is stricter than the session
  # level (review-time rubrics) is never announced or surfaced while authoring.
  def level = @level ||= ModelRoles.session_doctrine(@event['session_id'], model: @event['model'])['level']

  # A compaction drops the surfaced rubric text, so SessionStart (source compact)
  # or PostCompact re-emits the body of every rubric already surfaced this
  # session. Nothing new is surfaced; per-edit routing still adds the rest.
  def compaction?
    @event['hook_event_name'] == 'PostCompact' || @event['source'] == 'compact'
  end

  def resurface(io)
    names = SkillStore.new(@event['session_id']).names
    skills = registry.select { |skill| names.include?(skill.name) && skill.surfaces_at?(level) }
    return if skills.empty?

    text = skills.map { |skill| "[cf skill: #{skill.name}] active this session.\n\n#{skill.body}" }.join("\n\n---\n\n")
    io.puts(JSON.generate(context(text)))
  end

  def cwd = (@event['cwd'] || Dir.pwd).to_s

  def home?
    File.expand_path(cwd) == File.expand_path(Dir.home)
  rescue ArgumentError
    false
  end

  def announce(names)
    store = SkillStore.new(@event['session_id'], 'skills-announced')
    fresh = store.fresh(names)
    store.mark(fresh)
    fresh
  end

  def context(text) = { hookSpecificOutput: { hookEventName: EVENT, additionalContext: text } }
end

if __FILE__ == $PROGRAM_NAME
  event = HookEvent.read
  HookEvent.instrument('skill_detect', event) { SkillDetect.new(event, others: -> { SkillDetect.others(event) }).emit }
end
