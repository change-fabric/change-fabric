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
# fingerprint never suppresses a skill.
class SkillDetect
  EVENT = 'SessionStart'
  DETECTION_TIMEOUT = 2

  def initialize(event, skills: nil, timeout: DETECTION_TIMEOUT, level: nil)
    @event = event
    @skills = skills
    @timeout = timeout
    @level = level
  end

  def emit(io = $stdout)
    # HOME is not a project, and walking it from inside a C-level directory
    # scan can outlast the timeout below, which cannot interrupt one.
    return if home?

    return resurface(io) if compaction?

    # A session can start in HOME or another large tree. Fingerprinting is
    # optional context; abandon the scan before it can block startup.
    active = Timeout.timeout(@timeout) { registry.select { |skill| skill.surfaces_at?(level) && skill.detected?(cwd) } }
    fresh = announce(active.map(&:name))
    return if fresh.empty?

    io.puts(JSON.generate(context(fresh)))
  rescue Timeout::Error
    nil
  end

  private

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
    io.puts(JSON.generate(hookSpecificOutput: { hookEventName: EVENT, additionalContext: text }))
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

  def context(names)
    text = "[cf] Auto-skills active for this project: #{names.join(', ')}. " \
           'Their guidance will be surfaced automatically as you change matching files.'
    { hookSpecificOutput: { hookEventName: EVENT, additionalContext: text } }
  end
end

if __FILE__ == $PROGRAM_NAME
  event = HookEvent.read
  HookEvent.instrument('skill_detect', event) { SkillDetect.new(event).emit }
end
