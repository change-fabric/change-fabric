#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require_relative 'ctx_paths'
require_relative 'plan_visuals'
require_relative 'resource_gate_lint'
require_relative 'walkthrough_story'
require_relative 'roast_response'

# Mechanically verifies a landed cf:plan triple: plan.md, goal.md, and the
# workflow.js that operationalizes the plan. Every file must exist and be
# non-empty, goal.md must be at or under the 4000-character hard cap, no file
# may carry an AI-slop glyph or a literal absolute home path, and workflow.js
# must satisfy the Workflow tool's authoring contract as far as a text check
# can reach it. Every check runs and reports (not fail-fast), so a single
# invocation names everything wrong at once rather than making the writing
# agent fix one thing and re-run to discover the next. The glyph check owns its
# pattern: em-dash, bullet, ellipsis, and smart quotes.
module PlanCheck
  GOAL_CAP = 4000
  GLYPHS = /[\u2014\u2022\u2026\u201C\u201D\u2018\u2019]/
  THIN_PLAN_LINES = 60

  # The Workflow tool re-executes a script's prelude on resume, so a value that
  # differs between executions silently changes the run. There is no way to
  # observe that from outside, which is what makes a grep worth having.
  NONDETERMINISM = { 'Date.now(' => 'Date.now()', 'Math.random(' => 'Math.random()',
                     'new Date(' => 'new Date()' }.freeze

  Result = Data.define(:lines, :warnings, :ok?)

  def self.run(goal_path, plan_path, workflow_path = nil, gate: true)
    lines = []
    ok = true

    ok &= check_non_empty(plan_path, 'plan.md', lines)
    ok &= check_non_empty(goal_path, 'goal.md', lines)
    ok &= check_goal_cap(goal_path, lines)
    ok &= check_glyphs(goal_path, 'goal.md', lines)
    ok &= check_glyphs(plan_path, 'plan.md', lines)
    ok &= check_absolute_home_paths(goal_path, 'goal.md', lines)
    ok &= check_absolute_home_paths(plan_path, 'plan.md', lines)
    ok &= check_workflow(workflow_path, lines, gate:) if workflow_path
    ok &= check_visuals(File.dirname(plan_path), lines)
    ok &= check_stories(File.dirname(plan_path), lines)

    warnings = plan_warnings(plan_path)
    Result.new(lines:, warnings:, ok?: ok)
  end

  WALKTHROUGH_LINE = /^walkthrough:[ \t]*(\S*)[ \t]*$/

  # Walkthrough stories: each `walkthrough: <slug>` line in plan.md declares a
  # video, and its story file must exist (story.json for a single walkthrough,
  # story/<slug>.json for several). Every story file on disk, declared or not,
  # must parse and pass story-only validation. Plans with neither are skipped.
  def self.check_stories(plan_dir, lines)
    slugs = declared_slugs(File.join(plan_dir, 'plan.md'))
    files = Dir.glob(File.join(plan_dir, 'story.json')) + Dir.glob(File.join(plan_dir, 'story', '*.json')).sort
    ok = slugs.map { |slug| check_story_declared(plan_dir, slug, slugs.size, lines) }.all?
    files.each { |file| ok &= check_story_file(file, plan_dir, lines) }
    ok
  end

  def self.declared_slugs(plan_path)
    return [] unless File.exist?(plan_path)

    File.read(plan_path).scan(WALKTHROUGH_LINE).flatten.uniq
  end

  def self.story_rel(slug, count) = count > 1 ? "story/#{slug}.json" : 'story.json'

  def self.check_story_declared(plan_dir, slug, count, lines)
    rel = story_rel(slug, count)
    if slug.match?(/\A[a-z0-9][a-z0-9-]*\z/) && File.exist?(File.join(plan_dir, rel))
      lines << "walkthrough #{slug}: #{rel} present"
      true
    else
      lines << "walkthrough #{slug.inspect}: #{rel} is MISSING (run the walkthrough interview round) or the slug is not [a-z0-9-]"
      false
    end
  end

  def self.check_story_file(path, plan_dir, lines)
    label = path.delete_prefix("#{plan_dir}/")
    errs = WalkthroughStory.errors(WalkthroughStory.story_of(JSON.parse(File.read(path))), mode: :story)
    if errs.empty?
      lines << "#{label}: story valid"
      true
    else
      errs.each { |e| lines << "#{label}: #{e}" }
      false
    end
  rescue JSON::ParserError => e
    lines << "#{label}: does NOT parse (#{e.message.lines.first&.strip})"
    false
  end

  VISUAL_TYPE = /data-(?:diagram|chart)-type=/
  VISUALS_HEADING = /^## Visuals\s*$/

  # The visuals a plan carries are illustrative, so this checks only what a
  # text read can settle: every SVG the plan names exists, none leaks a glyph
  # or a home path, each declares its type, and every roast round sent has a
  # response beside it. No lint, no Docker. It runs only when the plan has a
  # diagrams/ directory or a ## Visuals section, and reports every problem.
  def self.check_visuals(plan_dir, lines)
    plan_path = File.join(plan_dir, 'plan.md')
    section = visuals_section(plan_path)
    diagrams = File.join(plan_dir, 'diagrams')
    return true unless section || Dir.exist?(diagrams)

    ok = true
    ok &= check_listed_visuals(plan_dir, section, lines) if section
    ok &= check_manifest(plan_dir, section, lines) if section && !deferred?(section) && File.exist?(File.join(diagrams, 'manifest.json'))
    Dir.glob(File.join(diagrams, '*.svg')).sort.each { |svg| ok &= check_svg(svg, plan_dir, lines) }
    ok &= check_roast_rounds(File.join(plan_dir, 'roast'), lines)
    ok
  end

  def self.visuals_section(plan_path)
    return nil unless File.exist?(plan_path)

    body = File.read(plan_path).split(/^(?=## )/).find { |part| part.match?(VISUALS_HEADING) }
    body&.sub(VISUALS_HEADING, '')
  end

  # A line carrying `(pending)` is a visual listed at step 7 and not drawn yet,
  # so its path is not checked. A `visuals deferred: <reason>` line settles
  # the whole section without drawing anything.
  PENDING = /\(pending\)/
  DEFERRED = /^visuals deferred:(.*)$/i

  def self.deferred?(section) = section&.match?(DEFERRED)

  def self.check_listed_visuals(plan_dir, section, lines)
    return check_deferred(section, lines) if deferred?(section)

    pending, drawn = section.lines.select { |l| l.match?(%r{[\w./-]+\.svg}) }.partition { |l| l.match?(PENDING) }
    pending.each { |l| lines << "visuals: #{l[%r{[\w./-]+\.svg}]} pending, not drawn yet" }
    drawn.join.scan(%r{[\w./-]+\.svg}).uniq.map do |rel|
      path = File.join(plan_dir, rel)
      if File.exist?(path) && !File.read(path).strip.empty?
        lines << "visuals: #{rel} present"
        true
      else
        lines << "visuals: #{rel} named in ## Visuals is MISSING or empty"
        false
      end
    end.all?
  end

  def self.check_deferred(section, lines)
    reason = section[DEFERRED, 1].strip
    if reason.empty?
      lines << 'visuals: deferred needs a reason (visuals deferred: <reason>)'
      false
    else
      lines << "visuals: deferred (#{reason})"
      true
    end
  end

  # Only a plan whose diagrams carry a manifest is held to phase tags, so a
  # plan landed before tags existed keeps passing. The manifest must parse and
  # name every listed SVG; each listed line carries exactly one tag, and no
  # tagged phase exceeds the count `plan_visuals.rb check` itself uses.
  def self.check_manifest(plan_dir, section, lines)
    data = JSON.parse(File.read(File.join(plan_dir, 'diagrams', 'manifest.json')))
    entries = data.is_a?(Hash) ? data.fetch('visuals', {}) : nil
    raise TypeError, 'no object of visuals' unless entries.is_a?(Hash)

    total = PlanVisuals.workflow_phase_count(plan_dir)
    section.lines.select { |line| line.match?(%r{[\w./-]+\.svg}) && !line.match?(PENDING) }
           .map { |line| check_tagged_line(line, entries, total, lines) }.all?
  rescue JSON::ParserError, TypeError => e
    lines << "visuals: diagrams/manifest.json does NOT parse (#{e.message.lines.first&.strip})"
    false
  end

  def self.check_tagged_line(line, entries, total, lines)
    rel = line[%r{[\w./-]+\.svg}]
    problem = tag_problem(line, total) || ("not in diagrams/manifest.json" unless entries.key?(File.basename(rel, '.svg')))
    if problem
      lines << "visuals: #{rel} #{problem}"
      false
    else
      lines << "visuals: #{rel} tagged #{line[PlanVisuals::PHASE_TAG]}"
      true
    end
  end

  def self.tag_problem(line, total)
    tags = line.scan(PlanVisuals::PHASE_TAG).flatten
    return "needs exactly one (phases: all) or (phases: N[,N]) tag, has #{tags.size}" unless tags.size == 1

    over = tags.first.split(',').map(&:to_i).select { |n| n < 1 || n > total } unless tags.first == 'all'
    "tags phase #{over.join(',')} but workflow.js has #{total} phases" if over&.any?
  end

  def self.check_svg(path, plan_dir, lines)
    label = path.delete_prefix("#{plan_dir}/")
    ok = check_glyphs(path, label, lines)
    ok &= check_absolute_home_paths(path, label, lines)
    if File.read(path).match?(VISUAL_TYPE)
      lines << "#{label}: type attribute present"
    else
      lines << "#{label}: MISSING data-diagram-type or data-chart-type"
      ok = false
    end
    ok
  end

  def self.check_roast_rounds(roast_dir, lines)
    rounds = Dir.glob(File.join(roast_dir, 'round-*.json')).sort
    rounds.select { |round| File.basename(round).match?(/\Around-\d+\.json\z/) }.map do |round|
      response = round.sub(/\.json\z/, '.response.json')
      name = File.basename(round)
      if File.exist?(response)
        check_response(round, response, lines)
      else
        lines << "roast/#{name}: MISSING #{File.basename(response)}"
        false
      end
    end.all?
  end

  # The response must hold the canonical shape (see roast_response.rb), one
  # row per issue in its round.
  def self.check_response(round, response, lines)
    found = begin
      RoastResponse.problems(JSON.parse(File.read(response)), JSON.parse(File.read(round)))
    rescue JSON::ParserError => e
      [ "does not parse (#{e.message.lines.first&.strip})" ]
    end
    if found.empty?
      lines << "roast/#{File.basename(round)}: response present"
      true
    else
      lines << "roast/#{File.basename(response)}: INVALID: #{found.join('; ')}"
      false
    end
  end

  # The Workflow script is checked by grep, not by parsing: the checker has no
  # JS engine and the tool itself is the real validator. These are the failures
  # that survive a valid parse and only surface at run time, when the plan is
  # already being executed by someone else.
  def self.check_workflow(path, lines, gate: true)
    ok = check_non_empty(path, 'workflow.js', lines)
    return false unless ok

    ok &= check_glyphs(path, 'workflow.js', lines)
    ok &= check_absolute_home_paths(path, 'workflow.js', lines)
    text = File.read(path)
    ok &= require_marker(text, /^export const meta = \{/, 'export const meta = { literal header', lines)
    ok &= require_marker(text, /\bphase\(/, 'at least one phase() call', lines)
    ok &= check_determinism(text, lines)
    ok &= check_resource_gate(text, lines) if gate
    ok
  end

  # The resource gate marker: structural rules live in resource_gate_lint.rb.
  def self.check_resource_gate(text, lines)
    problems = ResourceGateLint.check(text)
    if problems.empty?
      lines << 'workflow.js: resource gate present (Phase 0, PHASES loop, before parallel)'
      true
    else
      problems.each { |problem| lines << "workflow.js: resource gate MISSING or misplaced (#{problem})" }
      false
    end
  end

  # A path that survives to another machine only if it never carried the
  # literal home directory in the first place: rsyncing a repo does not carry
  # the source machine's /Users/pxt or /home/exe along with it. A landed file
  # must spell any such path as '~' instead, per PlanPaths.tildeize.
  def self.check_absolute_home_paths(path, label, lines)
    return false unless File.exist?(path)

    home = CtxPaths.expected_home
    if File.read(path).include?(home)
      lines << "#{label}: contains a literal absolute home path (#{home}); use ~ instead"
      false
    else
      lines << "#{label}: no literal absolute home paths"
      true
    end
  end

  def self.require_marker(text, pattern, label, lines)
    if text.match?(pattern)
      lines << "workflow.js: #{label} present"
      true
    else
      lines << "workflow.js: MISSING #{label}"
      false
    end
  end

  def self.check_determinism(text, lines)
    found = NONDETERMINISM.select { |needle, _| text.include?(needle) }.values
    if found.empty?
      lines << 'workflow.js: no nondeterministic calls'
      true
    else
      lines << "workflow.js: nondeterministic call(s) #{found.join(', ')}"
      false
    end
  end

  def self.check_non_empty(path, label, lines)
    if File.exist?(path) && !File.read(path).strip.empty?
      lines << "#{label}: present"
      true
    else
      lines << "#{label}: MISSING or empty (#{path})"
      false
    end
  end

  def self.check_goal_cap(path, lines)
    return false unless File.exist?(path)

    count = File.read(path, encoding: 'UTF-8').length
    if count <= GOAL_CAP
      lines << "goal.md: #{count}/#{GOAL_CAP} characters OK"
      true
    else
      lines << "goal.md: #{count}/#{GOAL_CAP} characters OVER CAP"
      false
    end
  end

  def self.check_glyphs(path, label, lines)
    return false unless File.exist?(path)

    text = File.read(path)
    if text.match?(GLYPHS)
      lines << "#{label}: contains a banned AI-slop glyph"
      false
    else
      lines << "#{label}: no banned glyphs"
      true
    end
  end

  # Advisory only: a thin plan.md is a signal, not a fact a script can settle,
  # so it never fails the run.
  def self.plan_warnings(path)
    return [] unless File.exist?(path)

    text = File.read(path)
    warnings = []
    warnings << "plan.md: under #{THIN_PLAN_LINES} lines" if text.lines.count < THIN_PLAN_LINES
    warnings << 'plan.md: no "## " heading found' unless text.match?(/^## /)
    warnings
  end

  module CLI
    def self.run(argv, out: $stdout)
      goal_path, plan_path, workflow_path = paths_for(argv)
      unless goal_path && plan_path
        out.puts('usage: plan_check.rb <plan_dir> | --goal <path> --plan <path> [--workflow <path>]')
        exit 2
      end

      result = PlanCheck.run(goal_path, plan_path, workflow_path)
      out.puts(result.lines)
      result.warnings.each { |w| out.puts("warning: #{w}") }
      exit(result.ok? ? 0 : 1)
    end

    # Directory mode checks the workflow script too, since a plan directory is
    # only complete with one. Flag mode checks it only when named, so a writing
    # agent mid-run can verify the pair before the script exists.
    def self.paths_for(argv)
      if argv.first && !argv.first.start_with?('--')
        dir = argv.first
        [ File.join(dir, 'goal.md'), File.join(dir, 'plan.md'), File.join(dir, 'workflow.js') ]
      else
        flags = parse(argv)
        return nil unless flags['goal'] && flags['plan']

        [ flags['goal'], flags['plan'], flags['workflow'] ]
      end
    end

    def self.parse(args)
      flags = {}
      until args.empty?
        token = args.shift
        key = token.start_with?('--') && token.delete_prefix('--')
        flags[key] = args.shift if key
      end
      flags
    end
  end
end

PlanCheck::CLI.run(ARGV) if __FILE__ == $PROGRAM_NAME
