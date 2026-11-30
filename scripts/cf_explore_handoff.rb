#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'time'
require_relative 'cf_explore_redact'
require_relative 'cf_explore_media'

# The exploratory engine's bundle writer. Every way a session ends (stop, the
# watchdog, the idle reaper, recover) finalizes through `build`, which turns
# what is on disk into the bundle a human QA reader gets:
#
#   handoff.md      the charter, what was tested and passed, the verdict for each
#                   acceptance criterion (uat lens), findings with repro steps,
#                   console errors and failed requests, and the gaps and risks
#                   left for the human (never empty)
#   screenshots/    already beside it, one per observe
#   session.webm    the screencast frames, encoded in the pinned ffmpeg container
#   handoff.pdf     handoff.md with the screenshots inline, printed by a separate
#                   browserless renderer
#
# It reads files and runs two short-lived renderer containers; it never touches
# the session's browser or the gate store, so a crashed session can still be
# written up. The evidence policy applies to every line it writes: secret field
# values, bearer tokens, cookies, headers and secret query parameters are
# removed (cf_explore_redact.rb), and nothing captured while the page matched an
# `off_limits` pattern is used. Files are 0600 and directories 0700.
#
#   cf_explore_handoff.rb build <session dir> [--no-media]
#   cf_explore_handoff.rb verdict <session dir> --json <file>
module CfExploreHandoff
  ACT_OPS = %w[click fill press goto back reload throttle].freeze
  CLEAN_REASONS = %w[stop].freeze
  VERDICTS = %w[met not-met unclear].freeze
  ROW_CAP = 100
  RECORD_CAP = 30
  FREE_TEXT_LIMIT = 2000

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

  def media_enabled? = ENV['CF_EXPLORE_MEDIA'] != '0'

  # Writes handoff.md into `dir` and returns its path. With `media: true` it
  # also encodes session.webm and prints handoff.pdf; a failure of either is a
  # note in handoff.md, never an error.
  def build(dir, media: false)
    Bundle.new(dir).write(media: media)
  end

  # Appends one acceptance-criterion verdict (uat lens) and returns the record.
  # Returns the list of problems instead when the verdict is invalid.
  def add_verdict(dir, verdict)
    charter = read_json(File.join(dir, 'charter.json'))
    errors = validate_verdict(verdict, Array(charter['criteria']).size)
    return errors unless errors.empty?

    file = File.join(dir, 'verdicts.jsonl')
    File.open(file, 'a+', 0o600) do |io|
      io.flock(File::LOCK_EX)
      record = verdict.slice('criterion', 'verdict', 'evidence', 'step_numbers', 'notes').merge('created_at' => Time.now.utc.iso8601)
      io.puts(JSON.generate(record))
      io.flush
      record
    end
  end

  def validate_verdict(verdict, criteria_count)
    return [ 'verdict must be a JSON object' ] unless verdict.is_a?(Hash)

    errors = []
    errors << "criterion must be an integer from 1 to #{criteria_count}" unless verdict['criterion'].is_a?(Integer) && verdict['criterion'].between?(1, criteria_count)
    errors << "verdict must be one of #{VERDICTS.join(', ')}" unless VERDICTS.include?(verdict['verdict'])
    evidence = Array(verdict['evidence']).any? || Array(verdict['step_numbers']).any?
    errors << 'evidence (screenshot paths) or step_numbers is required: a verdict without evidence is an opinion' unless evidence
    errors << 'evidence must be an array of strings' if verdict.key?('evidence') && !(verdict['evidence'].is_a?(Array) && verdict['evidence'].all?(String))
    errors << 'step_numbers must be an array of integers' if verdict.key?('step_numbers') && !(verdict['step_numbers'].is_a?(Array) && verdict['step_numbers'].all?(Integer))
    errors
  end

  # Owner and group get nothing more than the user: directories 0700, files 0600.
  def harden(dir)
    Dir.glob(File.join(dir, '**', '*'), File::FNM_DOTMATCH).each do |path|
      next if File.symlink?(path) || File.socket?(path) || %w[. ..].include?(File.basename(path))

      File.chmod(File.directory?(path) ? 0o700 : 0o600, path)
    end
    File.chmod(0o700, dir)
  end

  # One bundle: loads the session's files once, applies the evidence policy,
  # and renders the markdown and the media.
  class Bundle
    def initialize(dir)
      @dir = dir
      @charter = CfExploreHandoff.read_json(File.join(dir, 'charter.json'))
      @session = CfExploreHandoff.read_json(File.join(dir, 'session.json'))
      @extra = Array(@charter['redact_params'])
      @globs = Array(@charter['off_limits']).select { |entry| entry.start_with?('url:') }.map { |entry| entry.delete_prefix('url:').strip }
      all_steps = rows('steps.jsonl')
      @hidden_shots = all_steps.select { |row| row['screenshot'] && off_limits?(row['url']) }.map { |row| File.basename(row['screenshot']) }
      @steps = all_steps.reject { |row| off_limits?(row['url']) }
      @findings = rows('findings.jsonl')
      @verdicts = rows('verdicts.jsonl')
      @frames = rows('frames.jsonl').reject { |row| off_limits?(row['url']) }.select { |row| File.file?(File.join(dir, row['file'].to_s)) }
      @shots = screenshots
      @notes = []
    end

    def write(media:)
      media &&= CfExploreHandoff.media_enabled?
      make_video if media
      path = write_markdown
      if media
        _pdf, note = CfExploreMedia.pdf(@dir, File.read(path), @shots)
        @notes << note if note
        write_markdown
      end
      CfExploreHandoff.harden(@dir)
      path
    end

    private

    def rows(name) = CfExploreHandoff.read_jsonl(File.join(@dir, name))

    def existing(name) = File.file?(File.join(@dir, name)) ? File.join(@dir, name) : nil

    def make_video
      _path, note = CfExploreMedia.video(@dir, frames: @frames, shots: @shots)
      @notes << note if note
    end

    def write_markdown
      path = File.join(@dir, 'handoff.md')
      tmp = "#{path}.tmp#{Process.pid}"
      File.write(tmp, render, perm: 0o600)
      File.rename(tmp, path)
      path
    end

    # ---- the evidence policy ----------------------------------------------

    def scrub(text, limit: FREE_TEXT_LIMIT) = CfExploreRedact.text(text, extra: @extra, limit: limit)

    def off_limits?(url)
      return false if url.to_s.empty? || @globs.empty?

      normal = url.to_s.sub('host.docker.internal', 'localhost')
      @globs.any? { |glob| glob_regexp(glob).match?(normal) }
    end

    def glob_regexp(glob)
      body = Regexp.escape(glob.sub('host.docker.internal', 'localhost')).gsub('\\*', '.*').gsub('\\?', '.')
      Regexp.new("\\A#{body}\\z")
    end

    # Screenshots that were not taken on an off-limits page.
    def screenshots
      names = Dir.glob(File.join(@dir, 'screenshots', '*.png')).map { |path| File.basename(path) }.sort
      names.reject { |name| @hidden_shots.include?(name) }.map { |name| "screenshots/#{name}" }
    end

    # ---- sections ---------------------------------------------------------

    def render
      out = [ "# Exploratory QA handoff\n", header, charter_section, tested_section, passed_section ]
      out << criteria_section if uat?
      out.push(findings_section, records_section, gaps_section, evidence_section)
      out << notes_section unless @notes.empty?
      "#{out.compact.join("\n")}\n"
    end

    def uat? = @charter['lens'] == 'uat'

    def criteria = Array(@charter['criteria'])

    def header
      "Session `#{@session['id']}`, lens `#{@charter['lens']}`, ended: #{end_reason || @session['state'] || 'unknown'}.\n"
    end

    # Why the session ended: the terminal reason the daemon (or recover) wrote,
    # else the finalization reason. A bundle built mid-finalization still has it.
    def end_reason
      (@session['terminal'] || {})['reason'] || @session.dig('finalize', 'reason')
    end

    def charter_section
      off = Array(@charter['off_limits'])
      lines = [ '## Charter', '' ]
      lines << "- Mission: #{scrub(@charter['mission'])}"
      lines << "- Persona: #{scrub(@charter['persona'])}"
      lines << "- Area: #{scrub(@charter['area'])}"
      lines << "- Environment: #{@charter['environment']}, allowed origins: #{Array(@charter['allowed_origins']).join(', ')}"
      lines << "- Timebox: #{@charter['timebox_min']} minutes, step budget: #{@charter['step_budget']}"
      lines << "- Off limits: #{off.empty? ? 'none' : off.map { |entry| scrub(entry) }.join('; ')}"
      "#{lines.join("\n")}\n"
    end

    def acts = @steps.select { |row| ACT_OPS.include?(row['op']) }

    def tested_section
      observed = @steps.count { |row| row['op'] == 'observe' }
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

    def cell(text) = scrub(text, limit: 300).gsub('|', '\\|').gsub(/\s+/, ' ')

    def page_of(url) = scrub(url.to_s.sub(/[?#].*\z/, ''), limit: 300)

    # What completed with nothing open against it. Deterministic: an action
    # counts as passed unless a bug or unconfirmed finding names its step or its
    # page. It says what was exercised, not that the page is correct.
    def passed_section
      lines = [ '## Tested and passed', '' ]
      met = uat? ? criteria.each_index.select { |i| verdict_for(i + 1)&.fetch('verdict') == 'met' } : []
      met.each { |i| lines << "- Criterion #{i + 1} met: #{scrub(criteria[i], limit: 300)}" }
      pages = passed_pages
      pages.each { |page, count| lines << "- #{page}: #{count} action#{'s' unless count == 1} completed with no open finding." }
      by_design = @findings.select { |finding| finding['triage'] == 'by-design' }
      by_design.each { |finding| lines << "- #{finding['id']} behaves as designed: #{scrub(finding['title'], limit: 300)}" }
      if met.empty? && pages.empty? && by_design.empty?
        return "#{(lines + [ 'Nothing was exercised cleanly, so nothing is claimed as passed.' ]).join("\n")}\n"
      end

      lines << '' << 'This lists what was exercised without a problem. It is not proof that the pages are correct.'
      "#{lines.join("\n")}\n"
    end

    def passed_pages
      open_findings = @findings.reject { |finding| finding['triage'] == 'by-design' }
      flagged_steps = open_findings.flat_map { |finding| Array(finding['step_numbers']) }
      flagged_pages = open_findings.filter_map { |finding| page_of(finding['url']) if finding['url'] }
      clean = acts.reject { |row| row['ok'] == false || flagged_steps.include?(row['n']) || flagged_pages.include?(page_of(row['url'])) }
      clean.group_by { |row| page_of(row['url']) }.transform_values(&:size)
    end

    # The latest verdict recorded for a 1-based criterion.
    def verdict_for(number) = @verdicts.reverse.find { |row| row['criterion'] == number }

    def criteria_section
      lines = [ '## Acceptance criteria', '' ]
      return "#{(lines + [ 'The charter lists no acceptance criteria, so no verdicts could be recorded.' ]).join("\n")}\n" if criteria.empty?

      lines += [ '| # | Criterion | Verdict | Evidence |', '| --- | --- | --- | --- |' ]
      criteria.each_with_index do |text, i|
        verdict = verdict_for(i + 1)
        lines << "| #{i + 1} | #{cell(text)} | #{verdict ? verdict['verdict'] : 'not walked'} | #{cell(verdict_evidence(verdict))} |"
      end
      notes = @verdicts.select { |row| row['notes'] }.map { |row| "- Criterion #{row['criterion']}: #{scrub(row['notes'], limit: 600)}" }
      lines << '' << 'Notes:' << notes.uniq.join("\n") unless notes.empty?
      "#{lines.join("\n")}\n"
    end

    def verdict_evidence(verdict)
      return 'none' unless verdict

      items = Array(verdict['evidence']) + Array(verdict['step_numbers']).map { |n| "step #{n}" }
      items.empty? ? 'none' : items.join(', ')
    end

    def findings_section
      lines = [ '## Findings', '' ]
      return "#{(lines + [ 'No findings were recorded.' ]).join("\n")}\n" if @findings.empty?

      @findings.each do |finding|
        lines << "### #{finding['id']} [#{finding['triage']}] #{scrub(finding['title'], limit: 300)}" << ''
        lines << "Page: #{scrub(finding['url'], limit: 300)}" if finding['url']
        lines << "Severity: #{finding['severity']}" if finding['severity']
        lines << '' << 'Repro steps:'
        Array(finding['repro_steps']).each_with_index { |step, i| lines << "#{i + 1}. #{scrub(step)}" }
        lines << '' << "Expected: #{scrub(finding['expected'])}" if finding['expected']
        lines << "Actual: #{scrub(finding['actual'])}" if finding['actual']
        lines << "Evidence: #{Array(finding['evidence']).map { |item| scrub(item, limit: 300) }.join(', ')}" unless Array(finding['evidence']).empty?
        lines << ''
      end
      "#{lines.join("\n")}\n"
    end

    # The redacted console errors and failed requests the observes saw: only
    # kind, text, URL and status survive, never a header, cookie or body.
    def records_section
      console = @steps.flat_map { |row| Array(row['console_error_records']) }.map { |rec| CfExploreRedact.record(rec, extra: @extra) }.uniq
      failed = @steps.flat_map { |row| Array(row['failed_request_records']) }.map { |rec| CfExploreRedact.record(rec, extra: @extra) }.uniq
      return nil if console.empty? && failed.empty?

      lines = [ '## Console errors and failed requests', '', 'Secrets, headers, cookies and request bodies are removed from these records.', '' ]
      console.first(RECORD_CAP).each { |rec| lines << "- console #{rec['kind']}: #{cell(rec['text'])}" }
      failed.first(RECORD_CAP).each { |rec| lines << "- request #{[ rec['status'], rec['error'], rec['url'] ].compact.join(' ')}".strip }
      "#{lines.join("\n")}\n"
    end

    # Never empty: an exploratory pass always leaves something the human has to
    # judge, and a bundle that claims otherwise would invite false confidence.
    def gaps_section
      gaps = []
      reason = end_reason
      gaps << "The session ended early (#{reason || @session['state']}); the pass is incomplete." unless CLEAN_REASONS.include?(reason)
      spent = @steps.count { |row| ACT_OPS.include?(row['op']) && !row['start'] }
      budget = @charter['step_budget'].to_i
      gaps << "#{spent} of #{budget} budgeted actions were used; the rest of the area was not exercised." if budget.positive? && spent < budget
      gaps.concat(criteria_gaps) if uat?
      gaps.concat(blocked_gaps)
      gaps.concat(failed_step_gaps)
      gaps.concat(finding_gaps)
      errors = @steps.sum { |row| row['console_errors'].to_i }
      gaps << "#{errors} console errors were seen while observing; they are counted in steps.jsonl and were not triaged." if errors.positive?
      gaps << 'Free-text off-limits entries are guidance only; the engine could not verify they were respected.' if Array(@charter['off_limits']).any? { |e| !e.match?(/\A(url|selector):/) }
      gaps << 'Pages matching a url: off-limits entry were not captured, so nothing is shown for them.' if @globs.any?
      gaps << 'Secret field values are blurred and removed from the evidence; free text a page shows outside a field is not.'
      gaps << 'This was an exploratory pass bounded by the charter, not a regression suite; areas outside it were not covered.'
      "## Gaps and risks for the human\n\n#{gaps.map { |gap| "- #{gap}" }.join("\n")}\n"
    end

    def criteria_gaps
      criteria.each_with_index.filter_map do |text, i|
        verdict = verdict_for(i + 1)&.fetch('verdict')
        label = scrub(text, limit: 120)
        case verdict
        when nil then "Criterion #{i + 1} was never walked, so it has no verdict (#{label})."
        when 'not-met' then "Criterion #{i + 1} is not met (#{label}); a human should confirm and decide."
        when 'unclear' then "Criterion #{i + 1} is unclear (#{label}); it needs a product answer or access the session lacked."
        end
      end
    end

    def failed_step_gaps
      failed = acts.select { |row| row['ok'] == false }
      return [] if failed.empty?

      ops = failed.map { |row| row['op'] }.tally.map { |op, n| "#{op} x#{n}" }.join(', ')
      [ "#{failed.size} step#{'s' unless failed.size == 1} failed (#{ops}); the pages they targeted were not reached or exercised." ]
    end

    def blocked_gaps
      blocked = @steps.select { |row| row['op'] == 'blocked' }
      return [] if blocked.empty?

      tally = blocked.group_by { |row| row['reason'] }.map { |reason, rows| "#{reason} x#{rows.size}" }.join(', ')
      [ "The charter guard blocked #{blocked.size} request#{'s' unless blocked.size == 1} (#{tally}); whatever sat behind them was not exercised." ]
    end

    def finding_gaps
      open = @findings.select { |finding| %w[needs-info cant-reproduce].include?(finding['triage']) }
      return [] if open.empty?

      [ "#{open.size} findings are unconfirmed (#{open.map { |f| f['id'] }.join(', ')}); a human should settle them." ]
    end

    def evidence_section
      lines = [ '## Evidence', '', '- findings.jsonl', '- steps.jsonl' ]
      lines << '- verdicts.jsonl' unless @verdicts.empty?
      lines << '- session.webm' if existing('session.webm')
      lines << '- handoff.pdf' if existing('handoff.pdf')
      @shots.each { |name| lines << "- #{name}" }
      "#{lines.join("\n")}\n"
    end

    def notes_section
      "## Bundle notes\n\n#{@notes.map { |note| "- #{note}" }.join("\n")}\n"
    end
  end

  def main(argv)
    if %w[CI GITHUB_ACTIONS].any? { |name| !ENV[name].to_s.empty? }
      warn 'cf_explore_handoff: exploratory QA never runs in CI'
      return 2
    end
    command, dir, *rest = argv
    case command
    when 'build' then cli_build(dir, rest)
    when 'verdict' then cli_verdict(dir, rest)
    else usage
    end
  end

  def usage
    warn "usage: cf_explore_handoff.rb build <session dir> [--no-media]\n       cf_explore_handoff.rb verdict <session dir> --json <file>"
    2
  end

  def cli_build(dir, rest)
    return usage unless dir && File.directory?(dir)

    puts build(dir, media: !rest.include?('--no-media'))
    0
  end

  def cli_verdict(dir, rest)
    file = rest[rest.index('--json').to_i + 1] if rest.include?('--json')
    return usage unless dir && File.directory?(dir) && file

    result = add_verdict(dir, JSON.parse(File.read(file)))
    if result.is_a?(Array)
      puts JSON.generate({ 'ok' => false, 'error' => { 'code' => 'bad_verdict', 'message' => result.join('; ') } })
      return 1
    end
    build(dir, media: false)
    puts JSON.generate(result)
    0
  rescue Errno::ENOENT, JSON::ParserError => e
    puts JSON.generate({ 'ok' => false, 'error' => { 'code' => 'bad_verdict', 'message' => "cannot read verdict: #{e.message}" } })
    1
  end
end

exit CfExploreHandoff.main(ARGV) if $PROGRAM_NAME == __FILE__
