#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require_relative 'hook_event'
require_relative 'model_roles'
require_relative 'skill_store'

# SessionStart hook: injects the handful of cf tenets that hold for an ENTIRE
# session regardless of which files are open, distilled to one line each. The
# heavyweight rubrics (cf:typescript, cf:ruby, ...) stay file-gated because they
# only matter when you touch a matching file; these few are surface-anywhere, so a
# file-edit trigger surfaces them too late or not at all. This is the proactive
# complement to the guards: docker_doctrine_guard denies a violation
# after the fact, the digest states the rule up front so the work avoids it.
#
# Kept deliberately short. The whole point of the ctx-surfacing budget work is
# that standing SessionStart context is scarce, so this is a few lines, not a
# rehearsal of every rubric. Announced once per session, mirroring skill_detect.
class DoctrineDigest
  EVENT = 'SessionStart'
  MARKER = 'doctrine-digest'

  TENETS = [
    'Containerize project services (datastores, reverse proxies like Caddy/nginx, runtimes) ' \
    'in dedicated per-use-case Docker containers. Never a host or system-level daemon ' \
    '(no brew install/services for them) and never a global install.',
    'Author your own prose (commits, PRs, comments, docs) without AI-slop glyphs (no ' \
    'em-dash, bullet, ellipsis, or smart quotes). Product copy inside a downstream repo ' \
    'follows the punctuation rules of that repo.',
    'Every human gate you open (phone approval, CI wait, review request) is watched by a ' \
    'background task that ends on approve, deny or timeout and wakes you; then record and ' \
    'act. For approvals: request --no-wait, post the link, run record <id> with ' \
    'run_in_background. Never block the turn or ask the human to type approved.',
    'PR titles <= 60 chars. PR descriptions <= 640 chars, unless a bona fide reason needs ' \
    'more (a code snippet, a test-plan checklist); the core description should still stay ' \
    'inside 640 chars even then.'
  ].freeze

  # Doctrine sections by the least strict level that emits them (strict >
  # standard > lean). Safety deny hooks are not text and fire at every level.
  SECTIONS = {
    'routing' => [ 'lean', 'On each request, implement it, or say one line ("this needs a plan") and start ' \
                           'cf:plan yourself when the work is multi-PR, cross-repo, irreversible, or its intent ' \
                           'is ambiguous. Interview only when target or intent is ambiguous or the scope is ' \
                           'irreversible. Workers never interview.' ],
    'abort' => [ 'lean', 'Stop and report if the spec and the tests conflict, and log it with ' \
                         'ruby ~/.claude/cf/bin/abort_log.rb.' ],
    'verify-before-claim' => [ 'standard', 'Before claiming a result, run the check and quote its output.' ],
    'scope' => [ 'standard', 'Touch only the files the task names, in one PR.' ],
    'haiku-scope' => [ 'strict', 'Haiku agents do read-heavy, checkable work only (classify, search, summarize, ' \
                                 'format): no unattended writes, and their spawn prompt describes the sandbox.' ],
    'step-plan' => [ 'strict', 'Write a 3-line plan before editing.' ]
  }.freeze

  RISK_BUMP = 'Prod, infra, release, or autopilot work runs in a new subagent or worktree session ' \
              'started with CF_DOCTRINE_LEVEL=strict; the guard denies it here (model_role_guard/risk_bump).'

  # Only relevant while working on this toolkit itself: a client's own repo
  # mentioning its own name is normal, so this tenet would be noise (and
  # misleading, citing a file convention scoped to this repo) anywhere else.
  CF_REPO_TENET =
    'This toolkit is shared across projects: keep authored output generic, no specific ' \
    'client, customer, or downstream-project name or domain. Maintain your own flagged-term ' \
    'list in ~/.claude/cf/sensitive_terms.d/ (or ~/.claude/cf/sensitive_terms.txt for all projects).'

  CF_REPO_REMOTE = %r{[/:]change-fabric/change-fabric(?:\.git)?\b}i

  POINTER = 'File-type rubrics (TypeScript, Ruby, Rails, React, ...) auto-apply as you edit matching files.'

  def initialize(event, remote_v: -> { `git remote -v 2>/dev/null` }, level: nil)
    @event = event
    @remote_v = remote_v
    @level = level
  end

  def level = @level ||= ModelRoles.session_doctrine(@event['session_id'], model: @event['model'])['level']

  # The digest lines for the session level, in order.
  def lines
    sections = SECTIONS.values.select { |min, _| ModelRoles::LEVELS.index(level) <= ModelRoles::LEVELS.index(min) }
    extra = level == 'strict' ? [] : [ RISK_BUMP ]
    tenets + sections.map(&:last) + extra
  end

  def emit(io = $stdout)
    return unless announce?

    io.puts(JSON.generate(context))
  rescue StandardError
    nil
  end

  private

  def tenets
    cf_toolkit_repo? ? TENETS + [ CF_REPO_TENET ] : TENETS
  end

  def cf_toolkit_repo?
    @remote_v.call.to_s.lines.any? { |line| line.match?(CF_REPO_REMOTE) }
  end

  # Once per session: SessionStart also fires on resume and clear, and the tenets
  # do not change within a session, so a second injection would be pure noise.
  def announce?
    store = SkillStore.new(@event['session_id'], MARKER)
    fresh = store.fresh([ MARKER ]) == [ MARKER ]
    store.mark([ MARKER ]) if fresh
    fresh
  end

  def context
    body = lines.map { |line| "- #{line}" }.join("\n")
    text = "[cf] Session doctrine, level #{level} (applies all session, not just on matching edits):\n#{body}\n#{POINTER}"
    { hookSpecificOutput: { hookEventName: EVENT, additionalContext: text } }
  end
end

if __FILE__ == $PROGRAM_NAME
  event = HookEvent.read
  HookEvent.instrument('doctrine_digest', event) { DoctrineDigest.new(event).emit }
end
