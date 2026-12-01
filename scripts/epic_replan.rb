#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'open3'
require 'tmpdir'
require 'yaml'
require_relative 'epic_store'
require_relative 'epic_graph'
require_relative 'epic_check'
require_relative 'plan_check'

# Proposal-based replanning for a cross-repo epic. `propose` computes the
# affected set from what changed, stores candidate files the skill session
# authored, and writes replan-<n>.md plus replan-<n>.diff for review. It never
# invents content and never touches epic.md or a plan.md. `apply` is the only
# writer: it refuses unless the caller passes the human's explicit yes, rechecks
# every recorded base and candidate hash, validates the staged result with
# plan_check and epic_check, then swaps the yes-approved bytes in, restoring the
# originals if any step fails. Nothing here runs on its own.
module EpicReplan
  Result = Data.define(:ok, :lines, :number) do
    def ok? = ok
  end

  EPIC_KEY = 'epic.md'

  def self.refuse(*lines) = Result.new(ok: false, lines: lines.flatten, number: nil)

  def self.sha(path) = Digest::SHA256.file(path).hexdigest

  def self.epic_dir(epic) = File.dirname(epic.path)

  def self.lock(epic, &)
    FileUtils.mkdir_p(epic_dir(epic))
    File.open(File.join(epic_dir(epic), '.replan.lock'), File::RDWR | File::CREAT) do |file|
      file.flock(File::LOCK_EX)
      yield
    end
  end

  def self.proposal_numbers(dir)
    Dir.children(dir).filter_map { |name| name[/\Areplan-(\d+)(?:\.md)?\z/, 1]&.to_i }
  end

  # Target key (as stored in the proposal) to the live file it replaces.
  def self.target_path(epic, key) = key == EPIC_KEY ? epic.path : File.join(epic.plans_root, key)

  def self.plan_key(plan) = File.join(plan['dir'].to_s, 'plan.md')

  # Plan ids whose plan.md no longer matches the digest recorded at the last
  # accepted revision. A plan with no recorded digest is not called stale.
  def self.stale_plans(epic)
    epic.plans.filter_map do |plan|
      path = EpicStore.plan_md_path(epic, plan)
      recorded = epic.digests[plan['id']]
      plan['id'].to_s if recorded && File.file?(path) && sha(path) != recorded.to_s
    end
  end

  # Every plan id touched by the changed refs plus everything downstream of
  # them. A ref is a plan id (all its phases) or a `<plan_id>#Phase N` node.
  def self.affected_plans(epic, refs)
    graph = EpicGraph.build(epic)
    ids = epic.plans.map { |plan| plan['id'].to_s }
    problems = []
    nodes = refs.flat_map do |ref|
      if ids.include?(ref)
        graph.nodes.select { |node| node.start_with?("#{ref}#Phase ") }
      elsif graph.nodes.include?(EpicGraph.canonical(ref))
        [ EpicGraph.canonical(ref) ]
      else
        problems << "unknown_change: #{ref} is neither a plan id nor a phase node of this epic"
        []
      end
    end
    reach = nodes.flat_map { |node| [ node ] + graph.downstream(node) }
    [ reach.map { |node| EpicGraph::NODE.match(node)[:plan] }.uniq.sort, problems ]
  end

  # candidates: { 'epic' => path or nil, 'plans' => { plan_id => path } }
  def self.propose(epic, reason:, changed:, candidates:)
    return refuse(epic.problems.map { |line| "invalid_epic: #{line}" }) unless epic.problems.empty?
    return refuse('reason: a non-empty reason is required') if reason.to_s.strip.empty?

    refs = changed.empty? ? stale_plans(epic) : changed.uniq
    return refuse('changed: nothing changed; pass a changed input or fix a stale digest') if refs.empty?

    affected, problems = affected_plans(epic, refs)
    files, file_problems = candidate_files(epic, affected, candidates)
    problems += file_problems
    return refuse(problems) unless problems.empty?

    lock(epic) { write_proposal(epic, reason:, refs:, affected:, files:) }
  end

  # key => candidate source path, for the epic and each affected plan.
  def self.candidate_files(epic, affected, candidates)
    problems = []
    files = {}
    files[EPIC_KEY] = candidates['epic'] if candidates['epic']
    by_id = epic.plans.to_h { |plan| [ plan['id'].to_s, plan ] }
    candidates['plans'].each do |id, path|
      if affected.include?(id)
        files[plan_key(by_id[id])] = path
      else
        problems << "out_of_scope_candidate: #{id} is not in the affected set (#{affected.join(', ')})"
      end
    end
    files.each do |key, path|
      problems << "candidate: #{path} for #{key} is missing or empty" unless File.file?(path) && !File.zero?(path)
    end
    problems << 'candidate: no candidate file supplied' if files.empty?
    [ files, problems ]
  end

  def self.write_proposal(epic, reason:, refs:, affected:, files:)
    number = (proposal_numbers(epic_dir(epic)).max || 0) + 1
    stem = File.join(epic_dir(epic), "replan-#{number}")
    return refuse('candidate: a target file does not exist on disk') unless files.keys.all? do |key|
      File.file?(target_path(epic, key))
    end

    base = { EPIC_KEY => sha(epic.path) }
    cands = {}
    diffs = files.sort.map do |key, source|
      live = target_path(epic, key)
      kept = File.join(stem, 'candidates', key)
      FileUtils.mkdir_p(File.dirname(kept))
      FileUtils.cp(source, kept)
      base[key] = sha(live)
      cands[key] = sha(kept)
      unified_diff(live, kept, key)
    end
    base.merge!(added_plan_bases(epic, files)) { |_key, mine, _theirs| mine }
    if diffs.all?(&:empty?)
      FileUtils.rm_rf(stem)
      return refuse('candidate: every candidate is identical to its base file; nothing to propose')
    end

    diff = diffs.join
    meta = { 'epic' => File.basename(epic_dir(epic)), 'number' => number, 'applied' => false, 'reason' => reason,
             'changed' => refs, 'affected' => affected, 'base' => base, 'candidates' => cands }
    EpicStore.write_atomic("#{stem}.diff", diff)
    EpicStore.write_atomic("#{stem}.md", proposal_text(meta, diff))
    Result.new(ok: true, number:, lines: [ "#{stem}.md", "#{stem}.diff" ])
  end

  # Proposal-time digest of each existing plan the candidate epic newly
  # references, so an edit to it before apply reads as stale_base.
  def self.added_plan_bases(epic, files)
    source = files[EPIC_KEY]
    return {} unless source

    EpicStore.load(source, plans_root: epic.plans_root).plans.each_with_object({}) do |plan, found|
      path = File.join(epic.plans_root, plan_key(plan))
      next if epic.plans.any? { |live| live['dir'].to_s == plan['dir'].to_s } || !File.file?(path)

      found[plan_key(plan)] = sha(path)
    end
  end

  # Base keys the apply rewrites: the epic and every plan with a candidate.
  # Base-only keys (newly referenced plans) are verified, never rewritten.
  def self.written_keys(meta) = meta['base'].keys.select { |key| key == EPIC_KEY || meta['candidates'].key?(key) }

  def self.proposal_text(meta, diff)
    fence = '~' * ([ 3, *diff.scan(/^~+/).map(&:size) ].max + 1)
    "#{meta.to_yaml}---\nProposal for review only. Nothing changes until a human approves it.\n\n" \
      "Reason: #{meta['reason']}\n\nAffected plans: #{meta['affected'].join(', ')}\n\n#{fence}diff\n#{diff}#{fence}\n"
  end

  def self.unified_diff(live, kept, key)
    out, err, status = Open3.capture3('diff', '-u', '--label', "a/#{key}", '--label', "b/#{key}", live, kept)
    raise "diff failed: #{err}" unless [ 0, 1 ].include?(status.exitstatus)

    out
  end

  def self.read_proposal(epic, number)
    path = File.join(epic_dir(epic), "replan-#{number}.md")
    return nil unless File.file?(path)

    match = EpicStore::FRONTMATTER.match(File.read(path))
    data = match && YAML.safe_load(match[1], permitted_classes: [])
    data.is_a?(Hash) ? [ path, data ] : nil
  rescue Psych::Exception
    nil
  end

  # Records the current plan.md digest of every plan that has none yet, so
  # stale-plan detection has a baseline. Never overwrites a recorded digest.
  def self.baseline(epic)
    return refuse(epic.problems.map { |line| "invalid_epic: #{line}" }) unless epic.problems.empty?

    found = epic.plans.each_with_object({}) do |plan, digests|
      path = EpicStore.plan_md_path(epic, plan)
      digests[plan['id'].to_s] = sha(path) if File.file?(path) && !epic.digests.key?(plan['id'])
    end
    return Result.new(ok: true, number: nil, lines: [ 'baseline: every plan already has a digest' ]) if found.empty?

    lock(epic) do
      match = EpicStore::FRONTMATTER.match(File.read(epic.path))
      EpicStore.write_atomic(epic.path, "---\n#{set_digests(match[1], found)}\n---\n#{match[2]}")
    end
    Result.new(ok: true, number: nil, lines: [ "baseline: recorded #{found.keys.join(', ')}" ])
  end

  # `confirmed` is true only when the human said yes to this proposal.
  def self.apply(epic, number, confirmed: false, writer: EpicStore.method(:write_atomic))
    return refuse('not_confirmed: apply needs the human yes (--approved); nothing was changed') unless confirmed

    path, meta = read_proposal(epic, number)
    return refuse("missing_proposal: no readable replan-#{number}.md next to #{epic.path}") unless path
    return refuse("already_applied: replan-#{number}") if meta['applied']

    lock(epic) { apply_locked(epic, number, path, meta, writer) }
  end

  def self.apply_locked(epic, number, path, meta, writer)
    stem = File.join(epic_dir(epic), "replan-#{number}")
    problems = hash_problems(epic, stem, meta)
    return refuse(problems) unless problems.empty?

    Dir.mktmpdir('epic-replan') do |tmp|
      staged = stage(epic, stem, meta, tmp)
      problems = validation_problems(epic, staged, meta)
      return refuse(problems) unless problems.empty?

      return refuse('write_failed: a write failed; every original was restored') unless swap(epic, staged, writer)
    end
    EpicStore.write_atomic(path, File.read(path).sub(/^applied: false$/, 'applied: true'))
    Result.new(ok: true, number:, lines: [ "applied replan-#{number}: #{meta['base'].keys.join(', ')}" ])
  end

  def self.hash_problems(epic, stem, meta)
    meta['base'].flat_map do |key, recorded|
      live = target_path(epic, key)
      kept = File.join(stem, 'candidates', key)
      list = []
      unless File.file?(live) && sha(live) == recorded
        list << "stale_base: #{key} changed since the proposal; regenerate and reconfirm"
      end
      unless meta['candidates'][key].nil? || (File.file?(kept) && sha(kept) == meta['candidates'][key])
        list << "stale_candidate: #{key} candidate changed since the proposal; regenerate and reconfirm"
      end
      list
    end
  end

  # A temp copy of the epic and every plan dir with the candidates laid over
  # it, plus the epic_rev and digest bump. Returns { key => staged path }.
  def self.stage(epic, stem, meta, tmp)
    root = File.join(tmp, 'plans')
    FileUtils.mkdir_p(root)
    staged_plans(epic, stem).each do |plan|
      source = File.join(epic.plans_root, plan['dir'].to_s)
      next unless File.directory?(source)

      FileUtils.mkdir_p(File.dirname(File.join(root, plan['dir'].to_s)))
      FileUtils.cp_r(source, File.join(root, plan['dir'].to_s))
    end
    keys = (written_keys(meta) + [ EPIC_KEY ]).uniq
    keys.to_h do |key|
      target = key == EPIC_KEY ? File.join(tmp, EPIC_KEY) : File.join(root, key)
      kept = File.join(stem, 'candidates', key)
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(File.file?(kept) ? kept : target_path(epic, key), target)
      [ key, target ]
    end.tap { |staged| bump(epic, staged, staged_plans(epic, stem), root) }
  end

  # Plans of the live epic plus any the candidate epic newly references, so a
  # candidate that adds an existing plan validates against its real directory.
  def self.staged_plans(epic, stem)
    kept = File.join(stem, 'candidates', EPIC_KEY)
    added = File.file?(kept) ? EpicStore.load(kept, plans_root: epic.plans_root).plans : []
    (epic.plans + added).uniq { |plan| plan['dir'].to_s }
  end

  # Raises the epic_rev by one and refreshes the digest of every touched plan.
  # A plan the candidate epic newly references, with no recorded digest, gets
  # its baseline from the staged copy so stale detection covers it too.
  def self.bump(epic, staged, plans, root)
    match = EpicStore::FRONTMATTER.match(File.read(staged[EPIC_KEY]))
    recorded = EpicStore.load(staged[EPIC_KEY], plans_root: root).digests
    front = match[1]
    rev = epic.epic_rev.to_i + 1
    front = front.match?(/^epic_rev:/) ? front.sub(/^epic_rev:.*$/, "epic_rev: #{rev}") : "#{front}\nepic_rev: #{rev}"
    digests = plans.each_with_object({}) do |plan, found|
      key = plan_key(plan)
      path = staged[key] || (File.join(root, key) unless recorded.key?(plan['id']))
      found[plan['id'].to_s] = sha(path) if path && File.file?(path)
    end
    File.write(staged[EPIC_KEY], "---\n#{set_digests(front, digests)}\n---\n#{match[2]}")
  end

  def self.set_digests(front, digests)
    return front if digests.empty?

    if front.match?(/^digests:\s*\{.*\}\s*$/)
      current = YAML.safe_load(front[/^digests:\s*(\{.*\})\s*$/, 1], permitted_classes: [])
      merged = current.merge(digests).map { |id, hash| "#{id}: #{hash}" }.join(', ')
      return front.sub(/^digests:.*$/) { "digests: {#{merged}}" }
    end

    start = front.match?(/^digests:\s*$/) ? front : "#{front}\ndigests:"
    digests.reduce(start) do |text, (id, hash)|
      line = "  #{id}: #{hash}"
      if text.match?(/^  #{Regexp.escape(id)}:.*$/)
        text.sub(/^  #{Regexp.escape(id)}:.*$/) { line }
      else
        text.sub(/^digests:\s*$/) { "digests:\n#{line}" }
      end
    end
  end

  # Problems the staged set adds. The epic's own existing problems do not
  # block a replan, since fixing them is what a replan is for.
  def self.validation_problems(epic, staged, meta)
    root = File.join(File.dirname(staged[EPIC_KEY]), 'plans')
    candidate = EpicStore.load(staged[EPIC_KEY], plans_root: root)
    list = (EpicCheck.run(candidate).problems - EpicCheck.run(epic).problems).map { |line| "epic_check: #{line}" }
    list << 'epic_rev: the staged epic did not take the bumped epic_rev' unless
      candidate.epic_rev == epic.epic_rev.to_i + 1
    written_keys(meta).each { |key| list.concat(plan_problems(staged[key], key)) unless key == EPIC_KEY }
    list
  end

  # plan_check needs goal.md and friends, which a bare plan dir may not have;
  # without a goal.md only the glyph rule can be checked.
  def self.plan_problems(plan_md, key)
    dir = File.dirname(plan_md)
    goal = File.join(dir, 'goal.md')
    unless File.file?(goal)
      return PlanCheck.check_glyphs(plan_md, key, []) ? [] : [ "plan_check: #{key} contains a banned glyph" ]
    end

    flow = File.join(dir, 'workflow.js')
    result = PlanCheck.run(goal, plan_md, (flow if File.file?(flow)))
    result.ok? ? [] : result.lines.reject { |line| line.match?(/present|OK|no banned/) }.map { |l| "plan_check: #{key}: #{l}" }
  end

  # Writes each staged file over its live file; on any failure puts every
  # original back. Returns true when every write landed.
  def self.swap(epic, staged, writer)
    backups = staged.keys.to_h { |key| [ key, File.read(target_path(epic, key), mode: 'rb') ] }
    staged.each { |key, source| writer.call(target_path(epic, key), File.read(source, mode: 'rb')) }
    true
  rescue StandardError
    backups.each { |key, bytes| EpicStore.write_atomic(target_path(epic, key), bytes) }
    false
  end

  # Usage:
  #   epic_replan.rb propose [--plans-root DIR] --reason TEXT [--changed REF]...
  #                  [--candidate-epic FILE] [--candidate-plan ID=FILE]... <slug|path>
  #   epic_replan.rb apply [--plans-root DIR] --approved <slug|path> <n>
  #   epic_replan.rb baseline [--plans-root DIR] <slug|path>
  module CLI
    USAGE = 'usage: epic_replan.rb propose --reason TEXT [--changed REF]... [--candidate-epic FILE] ' \
            '[--candidate-plan ID=FILE]... <slug|path> | apply --approved <slug|path> <n>'

    def self.run(argv, out: $stdout, err: $stderr)
      verb, flags = parse(argv.dup)
      path = flags && EpicCheck::CLI.resolve(flags[:target], flags[:plans_root])
      return usage(err, flags && flags[:target]) unless path

      epic = EpicStore.load(path, plans_root: flags[:plans_root] || PlanPaths.root)
      result = dispatch(verb, epic, flags) or return usage(err, nil)
      result.lines.each { |line| out.puts(line) }
      result.ok? ? 0 : 1
    end

    def self.dispatch(verb, epic, flags)
      case verb
      when 'propose'
        EpicReplan.propose(epic, reason: flags[:reason], changed: flags[:changed],
                                 candidates: { 'epic' => flags[:epic_candidate], 'plans' => flags[:plans] })
      when 'apply'
        EpicReplan.apply(epic, flags[:number], confirmed: flags[:confirmed]) if flags[:number]
      when 'baseline' then EpicReplan.baseline(epic)
      end
    end

    def self.usage(err, target)
      err.puts(target ? "epic_replan: no epic at #{target}" : USAGE)
      2
    end

    def self.parse(args)
      verb = args.shift
      return [ nil, nil ] unless %w[propose apply baseline].include?(verb)

      flags = { changed: [], plans: {} }
      until args.empty?
        token = args.shift
        return [ verb, nil ] unless take(token, args, flags)
      end
      [ verb, flags ]
    end

    def self.take(token, args, flags)
      case token
      when '--approved' then flags[:confirmed] = true
      when '--plans-root' then flags[:plans_root] = args.shift
      when '--reason' then flags[:reason] = args.shift
      when '--changed' then flags[:changed] << args.shift.to_s
      when '--candidate-epic' then flags[:epic_candidate] = args.shift
      when '--candidate-plan' then plan_flag(args.shift.to_s, flags)
      when /\A--/ then false
      else positional(token, flags)
      end
    end

    def self.plan_flag(value, flags)
      id, file = value.split('=', 2)
      return false unless file

      flags[:plans][id] = file
      true
    end

    def self.positional(token, flags)
      if flags[:target].nil? then flags[:target] = token
      elsif flags[:number].nil? && token.match?(/\A\d+\z/) then flags[:number] = token.to_i
      else return false
      end
      true
    end
  end
end

exit(EpicReplan::CLI.run(ARGV)) if __FILE__ == $PROGRAM_NAME
