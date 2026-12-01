#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'digest'
require 'open3'
require_relative 'hook_event'
require_relative 'skill_registry'
require_relative 'skill_store'
require_relative 'review_queue'
require_relative 'review_key'

# PostToolUse hook: after a file edit, surfaces every auto-skill whose match
# rules cover the changed file. Each cheat sheet surfaces once per session, and
# review-eligible files are queued for the Stop hook to audit. Routing is deterministic
# file-type matching; the haiku review itself is owned by skill_review.rb.
class SkillInject
  EVENT = 'PostToolUse'
  EDIT_TOOLS = %w[Edit Write MultiEdit NotebookEdit].freeze

  def initialize(event, skills: nil, level: nil)
    @event = event
    @skills = skills
    @level = level
  end

  def emit(io = $stdout)
    return unless EDIT_TOOLS.include?(@event['tool_name'])

    path = changed_path
    return unless path

    # Enqueue on the structural match (gates skipped), so a file authored before
    # its require marker still enters the queue; the require/exclude gates are
    # applied at review time against the final tree (review_scope). Surfacing
    # stays gated to the project as it stands, so a non-matching project does not
    # see the cheat sheet.
    structural = registry.select { |skill| skill.matches?(path) }
    return if structural.empty?

    enqueue_reviews(structural, path)
    root = repo_root(path)
    surface(structural.select { |skill| skill.matches?(path, root: root) && skill.surfaces_at?(level) }, io)
  end

  private

  def registry = @skills ||= SkillRegistry.load

  # Fixed per hook process; a review-time rubric (min_level strict) is queued for
  # the stage 2 review but not surfaced while authoring below that level.
  def level = @level ||= SkillRegistry.session_level(session: @event['session_id'])

  def changed_path
    input = @event['tool_input']
    return unless input.is_a?(Hash)

    input['file_path'] || input['notebook_path']
  end

  # Project root for exclusion gating, resolved from the changed file's own
  # directory so a path in another repo is judged by that repo. Any git failure
  # yields nil; matches? then skips exclusion, so an unresolved root never
  # suppresses a skill. Suppression is the aggressive action and must not fire
  # on uncertainty.
  def repo_root(path)
    out, status = capture_git(File.dirname(path), 'rev-parse', '--show-toplevel')
    status&.success? ? out.strip : nil
  end

  # Records every match so the Stop hook reviews the batch. The content hash
  # lets the queue review each distinct version once and converge. Only files git
  # would carry off the machine are enqueued; surfacing the cheat sheet still
  # happens for any edit, but a scratchpad or git-ignored file must not arm the
  # gate, since the gate exists to review what a push or PR will publish.
  def enqueue_reviews(skills, path)
    return unless trackable?(path)

    hash = content_hash(path)
    return unless hash

    queue = ReviewQueue.new(ReviewKey.for(@event, path: path))
    skills.each { |skill| queue.add(skill.name, path, hash) }
  end

  # Trackable means inside a git work tree, not in a disposable worktree, and
  # not ignored. All checks run git from the file's own directory, so a path in
  # another repo is judged by that repo. A detached linked worktree is excluded:
  # cf:resolve-threads and cf:code-review create one throwaway worktree per
  # finding, and a file edited there is deleted with the worktree and never
  # published, so it must not arm a gate whose job is to review what a push or
  # PR will publish.
  def trackable?(path)
    dir = File.dirname(path)
    inside_work_tree?(dir) && !disposable_worktree?(dir) && !ignored?(dir, path)
  end

  def inside_work_tree?(dir)
    out, status = capture_git(dir, 'rev-parse', '--is-inside-work-tree')
    status&.success? && out.strip == 'true'
  end

  # A linked worktree whose HEAD is detached. Both halves are required: linked
  # alone would also catch a developer's persistent worktree on a feature
  # branch, which does get pushed and so must stay reviewed. The tools this
  # exists for check out a bare sha (git worktree add <dir> <sha>), which is
  # always detached, while a publishable worktree is checked out on a branch.
  # Any git failure reads as false, so uncertainty tracks the file rather than
  # silently dropping it.
  def disposable_worktree?(dir)
    linked_worktree?(dir) && detached_head?(dir)
  end

  # True only when git positively reports a git dir distinct from the common
  # dir, which is exactly the linked-worktree case.
  def linked_worktree?(dir)
    git_dir, git_status = capture_git(dir, 'rev-parse', '--absolute-git-dir')
    common, common_status = capture_git(dir, 'rev-parse', '--git-common-dir')
    return false unless git_status&.success? && common_status&.success?

    File.expand_path(git_dir.strip) != File.expand_path(common.strip, dir)
  end

  # --abbrev-ref prints the literal "HEAD" when HEAD is detached and the branch
  # name otherwise, succeeding either way, so a real git failure stays
  # distinguishable from a detached HEAD (symbolic-ref cannot: it exits
  # non-zero for both). A failure reads as not-detached, so uncertainty tracks
  # the file rather than silently dropping it.
  def detached_head?(dir)
    out, status = capture_git(dir, 'rev-parse', '--abbrev-ref', 'HEAD')
    status&.success? && out.strip == 'HEAD'
  end

  def ignored?(dir, path)
    _out, status = capture_git(dir, 'check-ignore', '-q', path)
    status&.success? || false
  end

  # Any git failure (no repo, no git) fails closed: a nil status reads as false
  # in both callers, so the file is treated as not trackable.
  def capture_git(dir, *args)
    Open3.capture2e('git', '-C', dir, *args)
  rescue StandardError
    [ '', nil ]
  end

  def content_hash(path)
    Digest::SHA256.hexdigest(File.read(path))[0, 16]
  rescue StandardError
    nil
  end

  # Injects each matched skill's body at most once per session.
  def surface(skills, io)
    fresh = first_time(skills)
    return if fresh.empty?

    fresh.each do |skill|
      HookEvent.record('rubric_surfaced', session: @event['session_id'], rule_id: "rubric/#{skill.name}",
                                          rule_version: HookEvent.sha8(skill.body))
    end
    text = fresh.map { |skill| "[cf skill: #{skill.name}] active this session.\n\n#{skill.body}" }
                .join("\n\n---\n\n")
    io.puts(JSON.generate(hookSpecificOutput: { hookEventName: EVENT, additionalContext: text }))
  end

  def first_time(skills)
    store = SkillStore.new(@event['session_id'])
    fresh_names = store.fresh(skills.map(&:name))
    store.mark(fresh_names)
    skills.select { |skill| fresh_names.include?(skill.name) }
  end
end

if __FILE__ == $PROGRAM_NAME
  event = HookEvent.read
  HookEvent.debug_keys(event, 'skill_inject')
  HookEvent.instrument('skill_inject', event) { SkillInject.new(event).emit }
end
