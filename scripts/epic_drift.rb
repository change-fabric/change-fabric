#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'digest'
require_relative 'epic_store'
require_relative 'epic_graph'
require_relative 'epic_check'
require_relative 'epic_gh'
require_relative 'epic_status'
require_relative 'skill_registry'

# Deterministic drift and violation checks over an epic, from the same
# evidence epic_status uses: plan files on disk, stack_store records, and gh PR
# data. Every check is its own method returning `"<kind>: <detail>"` lines;
# none calls a model. Evidence that cannot be read (a gh error, an ambiguous
# link) is never guessed at: it is reported as `unknown_evidence` and the
# checks that needed it stay quiet about that node.
#
# Discovery covers only PRs linked to a node, through a stack record or a
# `Plan-Phase:` trailer. A PR that was never linked is invisible here.
module EpicDrift
  NOTE = 'Discovery covers only PRs linked to a plan phase (stack record or Plan-Phase trailer).'
  STATUS_LINE = /^[ \t]*Status:[ \t]*done[ \t]*$/i

  Result = Data.define(:findings, :unknown) do
    def ok? = findings.empty? && unknown.empty?
  end

  # state is one of :merged, :open, :none, :unknown. A closed unmerged PR
  # counts as no PR, as in epic_status.
  Evidence = Data.define(:state, :merged_at, :files, :number, :note)

  def self.run(epic, gh)
    graph = EpicGraph.build(epic)
    evidence = collect(epic, graph, gh)
    unknown = evidence.select { |_, ev| ev.state == :unknown }.map { |node, ev| "unknown_evidence: #{node} (#{ev.note})" }
    findings = out_of_scope_repo(epic) + merged_without_pr(epic, evidence) + stale_digest(epic) +
               orphan_criterion(epic) + edge_violated(graph, evidence) + path_overlap(epic, evidence) +
               missing_work(graph, evidence)
    Result.new(findings:, unknown: unknown.sort)
  end

  # --- evidence ---------------------------------------------------------

  def self.plan_for(epic, node)
    match = EpicGraph::NODE.match(node)
    plan = match && epic.plans.find { |entry| entry['id'].to_s == match[:plan] }
    [ plan, match && match[:phase].to_i ]
  end

  def self.collect(epic, graph, gh)
    graph.nodes.to_h do |node|
      plan, phase = plan_for(epic, node)
      [ node, evidence_for(gh, plan['repo'].to_s, "#{plan['dir']}#Phase #{phase}") ]
    end
  end

  def self.evidence_for(gh, repo, ref)
    resolved = EpicStatus.resolve_pr(gh, repo, ref)
    return unavailable("gh: #{resolved[:error]}") if resolved[:error]
    return unavailable("ambiguous: PRs #{resolved[:numbers].join(', ')}") if resolved[:numbers].size > 1
    return Evidence.new(state: :none, merged_at: nil, files: [], number: nil, note: nil) if resolved[:numbers].empty?

    view = gh.pr_view(repo, resolved[:numbers].first)
    state = { 'MERGED' => :merged, 'OPEN' => :open }.fetch(view['state'], :none)
    files = Array(view['files']).map { |file| file.is_a?(Hash) ? file['path'] : file }.compact
    Evidence.new(state:, merged_at: view['mergedAt'], files:, number: view['number'], note: nil)
  rescue EpicGh::Error => e
    unavailable("gh: #{e.message}")
  end

  def self.unavailable(note) = Evidence.new(state: :unknown, merged_at: nil, files: [], number: nil, note:)

  # --- checks -----------------------------------------------------------

  # A stack record links a plan phase to a PR in a repo the epic does not
  # list. Scans every repo's stack records, since the wrong repo is exactly
  # the one the epic would never ask about.
  def self.out_of_scope_repo(epic)
    dirs = epic.plans.map { |plan| plan['dir'].to_s }
    Dir.glob(File.join(StackStore.root, '*', '*.json')).sort.flat_map do |file|
      record = JSON.parse(File.read(file))
      repo = record['repo'].to_s.delete_prefix('github.com/').delete_suffix('.git')
      next [] if repo.empty? || epic.repos.include?(repo)

      Array(record['prs']).filter_map do |pr|
        ref = pr['phase'].to_s
        next unless dirs.include?(ref.split('#').first)

        "out_of_scope_repo: PR #{pr['number']} in #{repo} is linked to #{ref} but #{repo} is not in repos"
      end
    rescue JSON::ParserError, SystemCallError
      []
    end
  end

  # plan.md says a phase is done (a `Status: done` line under its heading)
  # but no PR is linked. Only consulted when the line is present.
  def self.merged_without_pr(epic, evidence)
    epic.plans.flat_map do |plan|
      path = EpicStore.plan_md_path(epic, plan)
      next [] unless File.file?(path)

      done_phases(File.read(path)).filter_map do |phase|
        node = EpicGraph.node_id(plan['id'], phase)
        next unless evidence[node]&.state == :none

        "merged_without_pr: #{node} is marked Status: done in plan.md but has no linked PR"
      end
    end
  end

  # Phase numbers whose section (heading to the next heading) holds a
  # `Status: done` line.
  def self.done_phases(plan_md)
    phase = nil
    plan_md.each_line.with_object([]) do |line, done|
      heading = EpicStore::PHASE_HEADING.match(line.chomp)
      phase = heading[1].to_i if heading
      phase = nil if line.start_with?('#') && !heading
      done << phase if phase && STATUS_LINE.match?(line)
    end.uniq
  end

  def self.stale_digest(epic)
    epic.plans.filter_map do |plan|
      path = EpicStore.plan_md_path(epic, plan)
      recorded = epic.digests[plan['id'].to_s]
      next unless recorded && File.file?(path)

      actual = Digest::SHA256.file(path).hexdigest
      "stale_digest: #{plan['id']} plan.md changed since the epic was agreed" if actual != recorded.to_s
    end
  end

  # Shared with epic_check: criteria with no owner or an owner outside the
  # epic's plans.
  def self.orphan_criterion(epic)
    problems = []
    EpicCheck.check_criteria(epic, problems)
    problems.grep(/\Aorphan_criterion:/)
  end

  # The dependent landed before its prerequisite: it is merged while the
  # prerequisite is known not merged, or both merged with the dependent first.
  # Covers declared and implicit (intra-plan) edges. A prerequisite whose
  # evidence is unavailable is left to the `unknown` list.
  def self.edge_violated(graph, evidence)
    graph.nodes.flat_map do |from|
      graph.successors(from).filter_map { |to| edge_finding(from, to, evidence[from], evidence[to]) }
    end
  end

  def self.edge_finding(from, to, before, after)
    return unless after.state == :merged

    case before.state
    when :none, :open
      "edge_violated: #{to} is merged but its prerequisite #{from} is not"
    when :merged
      return unless after.merged_at.to_s < before.merged_at.to_s

      "edge_violated: #{to} merged (#{after.merged_at}) before its prerequisite #{from} (#{before.merged_at})"
    end
  end

  # Two plans in one repo whose `paths:` globs both match a file in either
  # plan's linked PR diffs.
  def self.path_overlap(epic, evidence)
    scoped = epic.plans.select { |plan| plan['paths'].is_a?(Array) && !plan['paths'].empty? }
    scoped.combination(2).flat_map do |one, two|
      next [] unless one['repo'] == two['repo']

      files = (plan_files(one, evidence) + plan_files(two, evidence)).uniq.sort
      files.select { |file| matches?(one['paths'], file) && matches?(two['paths'], file) }.map do |file|
        "path_overlap: #{one['id']} and #{two['id']} in #{one['repo']} both claim #{file}"
      end
    end
  end

  def self.plan_files(plan, evidence)
    evidence.select { |node, _| node.start_with?("#{plan['id']}#Phase ") }.values.flat_map(&:files)
  end

  def self.matches?(globs, file)
    globs.any? do |glob|
      candidates = [ glob, "**/#{glob}", glob.sub(%r{/\*\*\z}, '/**/*') ].uniq
      candidates.any? { |candidate| File.fnmatch?(candidate, file, SkillRegistry::PATH_FLAGS) }
    end
  end

  # Work skipped: a node with no linked PR while a direct successor is
  # already merged. An untouched leaf, or a whole untouched epic, is quiet.
  def self.missing_work(graph, evidence)
    graph.nodes.filter_map do |node|
      next unless evidence[node].state == :none

      done = graph.successors(node).select { |to| evidence[to].state == :merged }
      "missing_work: #{node} has no PR but #{done.join(', ')} already merged" unless done.empty?
    end
  end

  # Usage: epic_drift.rb [--json] [--fake-gh DIR] [--plans-root DIR] <slug|path>
  module CLI
    USAGE = 'usage: epic_drift.rb [--json] [--fake-gh DIR] [--plans-root DIR] <slug|path/to/epic.md>'

    def self.run(argv, out: $stdout, err: $stderr)
      flags = parse(argv.dup)
      path = flags && EpicCheck::CLI.resolve(flags[:target], flags[:plans_root])
      return usage(err, flags && flags[:target]) unless path

      epic = EpicStore.load(path, plans_root: flags[:plans_root] || PlanPaths.root)
      gh = flags[:fake_gh] ? EpicGh::Fake.new(flags[:fake_gh]) : EpicGh::Cli.new
      result = EpicDrift.run(epic, gh)
      flags[:json] ? out.puts(JSON.generate(json(result))) : text(result, out)
      result.ok? ? 0 : 1
    end

    def self.json(result) = { 'findings' => result.findings, 'unknown' => result.unknown, 'note' => NOTE }

    def self.text(result, out)
      (result.findings + result.unknown).each { |line| out.puts(line) }
      out.puts('epic_drift: clean') if result.ok?
      out.puts(NOTE)
    end

    def self.usage(err, target)
      err.puts(target ? "epic_drift: no epic at #{target}" : USAGE)
      2
    end

    def self.parse(args)
      flags = {}
      until args.empty?
        token = args.shift
        case token
        when '--json' then flags[:json] = true
        when '--fake-gh' then flags[:fake_gh] = args.shift or return nil
        when '--plans-root' then flags[:plans_root] = args.shift or return nil
        when /\A--/ then return nil
        else
          return nil if flags[:target]

          flags[:target] = token
        end
      end
      flags
    end
  end
end

exit(EpicDrift::CLI.run(ARGV)) if __FILE__ == $PROGRAM_NAME
