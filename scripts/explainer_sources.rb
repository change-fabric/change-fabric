#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'optparse'
require_relative 'plan_visuals'

# cf:explain's provenance manifest. Reads a cf:plan directory and writes
# sources.json: every heading of plan.md with its slug (a GitHub anchor) and
# line span, which headings are the Decisions and Phases sections, the plan's
# diagrams and charts with their phase tags and digests, and the plan digest.
# It carries no prose of its own; the authoring agent reads it, and
# explainer_check.rb accepts a trace only when it lands inside a span listed
# here. A PR or commit-range source lists the files and diff spans instead:
# a trace `path:line@sha` is allowed only inside an added span at the head sha
# or a deleted span at the base sha (the merge base for a PR).
module ExplainerSources
  SCHEMA = 1
  FILE = 'sources.json'
  HEADING = /\A(\#{1,6})\s+(.+?)\s*#*\s*\z/
  FENCE = /\A\s*(```|~~~)/

  Error = Class.new(StandardError)

  module_function

  # The sources.json hash for a plan directory.
  def for_plan(plan_dir)
    root = File.expand_path(plan_dir)
    plan = File.join(root, 'plan.md')
    raise Error, "no plan.md in #{plan_dir}" unless File.file?(plan)

    lines = File.read(plan).lines
    found = headings(lines)
    {
      'schema' => SCHEMA,
      'source' => { 'kind' => 'plan', 'plan_dir' => tilde(root), 'plan_digest' => "sha256:#{PlanVisuals.plan_digest(plan)}" },
      'line_count' => lines.size,
      'headings' => found,
      'sections' => { 'decisions' => section_slug(found, /\Adecisions\b/i), 'phases' => section_slug(found, /\Aphases\b/i) },
      'visuals' => visuals(root)
    }
  end

  # Default runner: [stdout, success] for an argv run inside dir.
  RUNNER = lambda do |argv, dir|
    out, status = Open3.capture2(*argv, chdir: dir, err: File::NULL)
    [ out, status.success? ]
  rescue SystemCallError
    [ '', false ]
  end

  HUNK = /\A@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/

  # sources.json for a PR: shas from gh, fetched when missing, diffed from the
  # merge base to the head so target-only changes never show as reversals.
  def for_pr(number, repo: Dir.pwd, runner: RUNNER)
    repo = File.expand_path(repo)
    json = JSON.parse(run(runner, repo, %W[gh pr view #{number} --json number,title,body,baseRefOid,headRefOid,files]))
    base = json['baseRefOid'].to_s
    head = json['headRefOid'].to_s
    raise Error, "gh gave no base or head for PR #{number}" if base.empty? || head.empty?

    ensure_objects(runner, repo, base, head)
    merge_base = run(runner, repo, %W[git merge-base #{base} #{head}]).strip
    code_sources('pr', repo, merge_base, head, runner).tap { |h| h['source'].merge!('number' => json['number'], 'title' => json['title']) }
  rescue JSON::ParserError
    raise Error, "gh returned bad JSON for PR #{number}"
  end

  # sources.json for BASE..HEAD, both resolved with git rev-parse.
  def for_range(range, repo: Dir.pwd, runner: RUNNER)
    repo = File.expand_path(repo)
    first, last = range.to_s.split('..', 2)
    raise Error, "range must look like A..B, got #{range.inspect}" if first.to_s.empty? || last.to_s.empty? || range.include?('...')

    base, head = [ first, last ].map { |ref| run(runner, repo, %W[git rev-parse --verify #{ref}^{commit}]).strip }
    code_sources('range', repo, base, head, runner)
  end

  def code_sources(kind, repo, base, head, runner)
    diff = run(runner, repo, %W[git diff -M --unified=0 --no-color #{base} #{head}])
    {
      'schema' => SCHEMA,
      'source' => { 'kind' => kind, 'repo' => repo_identity(runner, repo), 'root' => tilde(repo), 'base' => base, 'head' => head },
      'headings' => [],
      'sections' => {},
      'visuals' => [],
      'files' => parse_diff(diff)
    }
  end

  def run(runner, dir, argv)
    out, ok = runner.call(argv, dir)
    raise Error, "#{argv.first(3).join(' ')} failed" unless ok

    out
  end

  def ensure_objects(runner, repo, *shas)
    missing = shas.reject { |sha| runner.call(%W[git cat-file -e #{sha}^{commit}], repo).last }
    return if missing.empty?

    run(runner, repo, %w[git fetch origin] + missing)
  end

  # nameWithOwner from gh, else the directory name.
  def repo_identity(runner, repo)
    out, ok = runner.call(%w[gh repo view --json nameWithOwner --jq .nameWithOwner], repo)
    ok && !out.strip.empty? ? out.strip : File.basename(repo)
  end

  # One entry per file: path (new), old_path, and the line spans a trace may
  # cite: added spans at the head sha, deleted spans at the base sha.
  def parse_diff(diff)
    files = []
    diff.each_line do |line|
      line = line.chomp
      if line.start_with?('diff --git ')
        files << { 'path' => nil, 'old_path' => nil, 'added' => [], 'deleted' => [] }
      elsif files.any?
        parse_diff_line(files.last, line)
      end
    end
    files.each { |f| f['path'] ||= f['old_path'] }
    files.reject { |f| f['path'].nil? }
  end

  def parse_diff_line(file, line)
    case line
    when %r{\A--- (?:a/(.+)|/dev/null)\z} then file['old_path'] = Regexp.last_match(1)
    when %r{\A\+\+\+ (?:b/(.+)|/dev/null)\z} then file['path'] = Regexp.last_match(1)
    when /\Arename from (.+)\z/ then file['old_path'] ||= Regexp.last_match(1)
    when /\Arename to (.+)\z/ then file['path'] ||= Regexp.last_match(1)
    when HUNK then add_spans(file, Regexp.last_match)
    end
  end

  def add_spans(file, match)
    old_count = (match[2] || 1).to_i
    new_count = (match[4] || 1).to_i
    file['deleted'] << [ match[1].to_i, match[1].to_i + old_count - 1 ] if old_count.positive?
    file['added'] << [ match[3].to_i, match[3].to_i + new_count - 1 ] if new_count.positive?
  end

  # Where a run's files land: the plan's own explainer dir, else a scratch dir
  # keyed by repo slug and PR number or range.
  def scratch_dir(sources)
    source = sources['source']
    slug = source['repo'].to_s.tr('/', '-')
    leaf = source['kind'] == 'pr' ? "pr-#{source['number']}" : "range-#{source['base'][0, 8]}-#{source['head'][0, 8]}"
    File.join(Dir.home, '.claude', 'cf', 'explainers', slug, leaf)
  end

  # Each heading outside a code fence, with its GitHub anchor slug and the
  # span from its own line to the line before the next heading at its level
  # or above. A repeated slug gets -1, -2, as GitHub numbers them.
  def headings(lines)
    seen = Hash.new(0)
    fenced = false
    found = []
    lines.each_with_index do |line, index|
      fenced = !fenced if line.match?(FENCE)
      next if fenced

      match = line.chomp.match(HEADING)
      next unless match

      base = slug(match[2])
      count = seen[base]
      seen[base] += 1
      found << { 'slug' => count.zero? ? base : "#{base}-#{count}", 'title' => match[2], 'level' => match[1].size, 'start' => index + 1 }
    end
    close_spans(found, lines.size)
  end

  def close_spans(found, last_line)
    found.each_with_index.map do |heading, index|
      after = found[(index + 1)..].find { |other| other['level'] <= heading['level'] }
      heading.merge('end' => after ? after['start'] - 1 : last_line)
    end
  end

  # GitHub's anchor rule: lower case, drop punctuation, spaces become hyphens.
  def slug(title)
    title.gsub(/`([^`]*)`/, '\1').downcase.gsub(/[^\p{Word}\- ]/, '').tr(' ', '-')
  end

  def section_slug(found, pattern)
    found.find { |heading| heading['level'] == 2 && heading['title'].match?(pattern) }&.fetch('slug')
  end

  # Every SVG under diagrams/ and charts/, tagged with its phases from the
  # plan's Visuals section (untagged counts as all).
  def visuals(root)
    tags = PlanVisuals.visuals(root).to_h { |visual| [ File.expand_path(visual.svg), visual.phases ] }
    Dir.glob(File.join(root, '{diagrams,charts}', '*.svg')).sort.map do |svg|
      {
        'path' => svg.delete_prefix("#{root}/"),
        'type' => PlanVisuals.svg_type(svg),
        'phases' => tags.fetch(File.expand_path(svg), 'all'),
        'sha256' => Digest::SHA256.file(svg).hexdigest
      }
    end
  end

  def tilde(path)
    home = Dir.home
    path.start_with?("#{home}/") ? "~#{path.delete_prefix(home)}" : path
  end

  def write(hash, out_dir)
    FileUtils.mkdir_p(out_dir)
    path = File.join(out_dir, FILE)
    File.write(path, "#{JSON.pretty_generate(hash)}\n")
    path
  end

  def main(argv, runner: RUNNER)
    opts = {}
    parser = OptionParser.new do |o|
      o.banner = 'usage: explainer_sources.rb (--plan DIR | --pr N | --range BASE..HEAD) [--repo DIR] [--out DIR]'
      o.on('--plan DIR') { |v| opts[:plan] = v }
      o.on('--pr N') { |v| opts[:pr] = v }
      o.on('--range RANGE') { |v| opts[:range] = v }
      o.on('--repo DIR', 'for --pr and --range; default: cwd') { |v| opts[:repo] = v }
      o.on('--out DIR', 'default: <plan>/explainer, or a scratch dir for --pr and --range') { |v| opts[:out] = v }
    end
    parser.parse!(argv)
    unless opts.values_at(:plan, :pr, :range).compact.size == 1
      warn parser.banner
      return 2
    end
    repo = opts[:repo] || Dir.pwd
    sources = if opts[:plan] then for_plan(opts[:plan])
    elsif opts[:pr] then for_pr(Integer(opts[:pr]), repo:, runner:)
    else for_range(opts[:range], repo:, runner:)
    end
    out = opts[:out] || (opts[:plan] ? File.join(File.expand_path(opts[:plan]), 'explainer') : scratch_dir(sources))
    puts write(sources, out)
    0
  rescue Error, OptionParser::ParseError, ArgumentError => e
    warn e.message
    2
  end
end

exit ExplainerSources.main(ARGV) if $PROGRAM_NAME == __FILE__
