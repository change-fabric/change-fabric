#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'time'

# The exploratory engine's bundle writer. Every way a session ends (stop, the
# watchdog, the idle reaper, recover) finalizes through `build`, which turns
# what is on disk into the bundle a human QA reader gets: handoff.md, the
# findings and the screenshots already beside it. It reads files only; it never
# touches a browser, a container or the gate store, so a crashed session can
# still be written up. Later phases extend it with the PDF, video and lenses.
#
#   cf_explore_handoff.rb build <session dir>
module CfExploreHandoff
  ACT_OPS = %w[click fill press goto back reload throttle].freeze
  CLEAN_REASONS = %w[stop].freeze
  ROW_CAP = 100

  module_function

  def read_json(path)
    JSON.parse(File.read(path))
  rescue Errno::ENOENT, JSON::ParserError
    {}
  end

  def read_jsonl(path)
    return [] unless File.file?(path)

    File.readlines(path, chomp: true).filter_map do |line|
      JSON.parse(line) unless line.strip.empty?
    rescue JSON::ParserError
      nil
    end
  end

  # Writes handoff.md into `dir` and returns its path.
  def build(dir)
    charter = read_json(File.join(dir, 'charter.json'))
    session = read_json(File.join(dir, 'session.json'))
    steps = read_jsonl(File.join(dir, 'steps.jsonl'))
    findings = read_jsonl(File.join(dir, 'findings.jsonl'))
    shots = Dir.glob(File.join(dir, 'screenshots', '*.png')).map { |path| File.basename(path) }.sort
    text = render(charter: charter, session: session, steps: steps, findings: findings, shots: shots)
    path = File.join(dir, 'handoff.md')
    tmp = "#{path}.tmp#{Process.pid}"
    File.write(tmp, text, perm: 0o600)
    File.rename(tmp, path)
    path
  end

  def render(charter:, session:, steps:, findings:, shots:)
    out = [ "# Exploratory QA handoff\n" ]
    out << header(charter, session)
    out << charter_section(charter)
    out << tested_section(steps)
    out << findings_section(findings)
    out << gaps_section(charter, session, steps, findings)
    out << evidence_section(shots)
    "#{out.join("\n")}\n"
  end

  def header(charter, session)
    "Session `#{session['id']}`, lens `#{charter['lens']}`, ended: #{end_reason(session) || session['state'] || 'unknown'}.\n"
  end

  # Why the session ended: the terminal reason the daemon (or recover) wrote,
  # else the finalization reason. A bundle built mid-finalization still has it.
  def end_reason(session)
    (session['terminal'] || {})['reason'] || session.dig('finalize', 'reason')
  end

  def charter_section(charter)
    lines = [ '## Charter', '' ]
    lines << "- Mission: #{charter['mission']}"
    lines << "- Persona: #{charter['persona']}"
    lines << "- Area: #{charter['area']}"
    lines << "- Environment: #{charter['environment']}, allowed origins: #{Array(charter['allowed_origins']).join(', ')}"
    lines << "- Timebox: #{charter['timebox_min']} minutes, step budget: #{charter['step_budget']}"
    lines << "- Off limits: #{Array(charter['off_limits']).empty? ? 'none' : Array(charter['off_limits']).join('; ')}"
    "#{lines.join("\n")}\n"
  end

  def tested_section(steps)
    acts = steps.select { |row| ACT_OPS.include?(row['op']) }
    observed = steps.count { |row| row['op'] == 'observe' }
    lines = [ '## What was tested', '', "#{acts.size} actions and #{observed} observations were recorded.", '' ]
    return "#{(lines + [ 'No actions were taken.' ]).join("\n")}\n" if acts.empty?

    lines += [ '| Step | Action | Target | Page |', '| --- | --- | --- | --- |' ]
    acts.first(ROW_CAP).each { |row| lines << step_row(row) }
    lines << '' << "And #{acts.size - ROW_CAP} more in steps.jsonl." if acts.size > ROW_CAP
    "#{lines.join("\n")}\n"
  end

  def step_row(row)
    target = row['target'] ? "#{row['target']['role']} \"#{row['target']['name']}\"" : ''
    action = [ row['op'], row['value'] ].compact.join(' ')
    "| #{row['n']} | #{cell(action)} | #{cell(target)} | #{cell(row['url'])} |"
  end

  def cell(text) = text.to_s.gsub('|', '\\|').gsub(/\s+/, ' ')

  def findings_section(findings)
    lines = [ '## Findings', '' ]
    return "#{(lines + [ 'No findings were recorded.' ]).join("\n")}\n" if findings.empty?

    findings.each do |finding|
      lines << "### #{finding['id']} [#{finding['triage']}] #{finding['title']}" << ''
      lines << "Page: #{finding['url']}" if finding['url']
      lines << "Severity: #{finding['severity']}" if finding['severity']
      lines << '' << 'Repro steps:'
      Array(finding['repro_steps']).each_with_index { |step, i| lines << "#{i + 1}. #{step}" }
      lines << '' << "Expected: #{finding['expected']}" if finding['expected']
      lines << "Actual: #{finding['actual']}" if finding['actual']
      lines << "Evidence: #{Array(finding['evidence']).join(', ')}" unless Array(finding['evidence']).empty?
      lines << ''
    end
    "#{lines.join("\n")}\n"
  end

  # Never empty: an exploratory pass always leaves something the human has to
  # judge, and a bundle that claims otherwise would invite false confidence.
  def gaps_section(charter, session, steps, findings)
    gaps = []
    reason = end_reason(session)
    gaps << "The session ended early (#{reason || session['state']}); the pass is incomplete." unless CLEAN_REASONS.include?(reason)
    spent = steps.count { |row| ACT_OPS.include?(row['op']) && !row['start'] }
    budget = charter['step_budget'].to_i
    gaps << "#{spent} of #{budget} budgeted actions were used; the rest of the area was not exercised." if budget.positive? && spent < budget
    gaps.concat(blocked_gaps(steps))
    gaps.concat(finding_gaps(findings))
    errors = steps.sum { |row| row['console_errors'].to_i }
    gaps << "#{errors} console errors were seen while observing; they are counted in steps.jsonl and were not triaged." if errors.positive?
    gaps << 'Free-text off-limits entries are guidance only; the engine could not verify they were respected.' if Array(charter['off_limits']).any? { |e| !e.match?(/\A(url|selector):/) }
    gaps << 'This was an exploratory pass bounded by the charter, not a regression suite; areas outside it were not covered.'
    "## Gaps and risks for the human\n\n#{gaps.map { |gap| "- #{gap}" }.join("\n")}\n"
  end

  def blocked_gaps(steps)
    blocked = steps.select { |row| row['op'] == 'blocked' }
    return [] if blocked.empty?

    tally = blocked.group_by { |row| row['reason'] }.map { |reason, rows| "#{reason} x#{rows.size}" }.join(', ')
    [ "The charter guard blocked #{blocked.size} request#{'s' unless blocked.size == 1} (#{tally}); whatever sat behind them was not exercised." ]
  end

  def finding_gaps(findings)
    open = findings.select { |finding| %w[needs-info cant-reproduce].include?(finding['triage']) }
    return [] if open.empty?

    [ "#{open.size} findings are unconfirmed (#{open.map { |f| f['id'] }.join(', ')}); a human should settle them." ]
  end

  def evidence_section(shots)
    lines = [ '## Evidence', '', '- findings.jsonl', '- steps.jsonl' ]
    shots.each { |name| lines << "- screenshots/#{name}" }
    "#{lines.join("\n")}\n"
  end

  def main(argv)
    if %w[CI GITHUB_ACTIONS].any? { |name| !ENV[name].to_s.empty? }
      warn 'cf_explore_handoff: exploratory QA never runs in CI'
      return 2
    end
    command, dir = argv
    unless command == 'build' && dir && File.directory?(dir)
      warn 'usage: cf_explore_handoff.rb build <session dir>'
      return 2
    end
    puts build(dir)
    0
  end
end

exit CfExploreHandoff.main(ARGV) if $PROGRAM_NAME == __FILE__
