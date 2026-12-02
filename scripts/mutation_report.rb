#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'

# Advisory reader for paired mutation-testing runs. Takes the JSON reports of a
# full run (real tests) and a stripped run (the same tests with assertions
# removed), matches mutants across the two by a key built from the report, and
# separates mutants that die from a crash alone from mutants an assertion
# catches. It prints a report and always exits 0: there is no threshold flag
# and no failing mode. A threshold arrives only in a promotion PR backed by the
# experiment.
#
# Reports follow the Stryker JSON schema (mutation-testing-report-schema 3.8.4,
# the version @stryker-mutator/core 10.1.1 depends on). It is read with the
# Ruby standard library only. A kill is never classified from a failure
# message; the only evidence is the second, stripped run. Where the evidence is
# missing the adjusted score is printed as "unavailable" with the reason, never
# estimated.
module MutationReport
  VERSION = 1
  # More than this share of mutants excluded as unmatched or flaky makes the
  # classification unavailable. A plan choice, not a finding.
  EXCLUDE_LIMIT = 0.02
  UNAVAILABLE = 'unavailable'
  STATUS_CLASS = {
    'Killed' => :killed, 'Survived' => :survived, 'NoCoverage' => :survived,
    'Timeout' => :timeout, 'CompileError' => :error, 'RuntimeError' => :error,
    'Ignored' => :ignored, 'Pending' => :pending
  }.freeze
  EXCLUSION_REASONS = %i[unmatched flaky timeout error ignored pending excluded_file].freeze
  USAGE = 'usage: mutation_report.rb report --full a.json[,b.json] --stripped a.json[,b.json] ' \
          '[--real-baseline pass|fail] [--stripped-baseline pass|fail] [--exclude-files f1,f2] [--json]'

  # One mutation run: one or more executions of the same mutation tool.
  class Run
    attr_reader :executions, :notes, :incomplete

    def initialize(paths)
      @notes = []
      @incomplete = nil
      @executions = paths.map { |path| load(path) }.compact
    end

    def empty?
      executions.empty?
    end

    # key => { state: :ok, status: sym } | { state: :flaky } | { state: :unmatched }
    def resolve
      keys = executions.flat_map { |ex| ex.keys }.uniq
      keys.to_h { |key| [ key, resolve_key(key) ] }
    end

    private

    def resolve_key(key)
      cells = executions.map { |ex| ex[key] }
      return { state: :unmatched } if cells.any? { |cell| cell.nil? || cell == :duplicate }

      cells.uniq.size == 1 ? { state: :ok, status: cells.first } : { state: :flaky }
    end

    def load(path)
      data = JSON.parse(File.read(path))
      parse(data)
    rescue Errno::ENOENT, Errno::EACCES, JSON::ParserError, TypeError => e
      @notes << "#{path}: unreadable (#{e.class})"
      nil
    end

    def parse(data)
      cells = {}
      (data['files'] || {}).each do |path, file|
        (file['mutants'] || []).each do |mutant|
          key = key_for(path, mutant)
          @incomplete ||= "a mutant in #{path} lacks location, mutatorName or replacement" unless key
          key ||= [ path, :no_key, mutant['id'] ]
          cells[key] = cells.key?(key) ? :duplicate : STATUS_CLASS.fetch(mutant['status'], :pending)
        end
      end
      cells
    end

    def key_for(path, mutant)
      loc = mutant['location']
      return nil unless loc.is_a?(Hash) && mutant['mutatorName'] && mutant.key?('replacement')

      start = loc['start']
      stop = loc['end']
      return nil unless start && stop

      [ path, start['line'], start['column'], stop['line'], stop['column'], mutant['mutatorName'], mutant['replacement'] ]
    end
  end

  # Counts for one file, or for the whole report.
  class Tally
    attr_reader :mutants, :excluded, :killed, :survived, :crash, :assertion

    def initialize
      @mutants = 0
      @excluded = Hash.new(0)
      @killed = 0
      @survived = 0
      @crash = 0
      @assertion = 0
    end

    def count
      @mutants += 1
    end

    def exclude(reason)
      @excluded[reason] += 1
    end

    def included
      killed + survived
    end

    def add_full(status)
      status == :killed ? @killed += 1 : @survived += 1
    end

    def add_pair(full, stripped)
      add_full(full)
      return unless full == :killed

      stripped == :killed ? @crash += 1 : @assertion += 1
    end

    def raw
      included.zero? ? nil : killed.to_f / included
    end

    def adjusted_denominator
      included - crash
    end

    def adjusted
      adjusted_denominator.zero? ? nil : assertion.to_f / adjusted_denominator
    end
  end

  # Builds the report data from the parsed runs and the options.
  class Analysis
    attr_reader :unavailable_reason, :notes, :files, :total, :survivors

    def initialize(full:, stripped:, options:)
      @full = full
      @stripped = stripped
      @options = options
      @notes = full.notes + stripped.notes
      @unavailable_reason = nil
      @files = {}
      @total = Tally.new
      @survivors = []
      run
    end

    def classified?
      @unavailable_reason.nil?
    end

    private

    def run
      @unavailable_reason = classification_blocker
      tally(paired: classified?)
      return unless classified? && over_limit?

      @unavailable_reason = "key sets differ: #{excluded_share} mutants unmatched or flaky, over the " \
                            "#{(EXCLUDE_LIMIT * 100).round} percent limit"
      reset
      tally(paired: false)
    end

    def reset
      @files = {}
      @total = Tally.new
      @survivors = []
    end

    def classification_blocker
      return 'no stripped report was given' if @stripped.empty?
      return 'no full report was given' if @full.empty?

      baseline_blocker || incomplete_blocker
    end

    def baseline_blocker
      %i[real_baseline stripped_baseline].each do |name|
        value = @options[name]
        label = name.to_s.tr('_', ' ')
        return "#{label} was not reported" if value.nil?
        return "#{label} failed" if value == 'fail'
        return "#{label} must be pass or fail, got #{value}" unless value == 'pass'
      end
      nil
    end

    def incomplete_blocker
      reason = @full.incomplete || @stripped.incomplete
      reason && "the report does not expose what the match key needs (#{reason})"
    end

    def full_resolved
      @full_resolved ||= @full.resolve
    end

    def stripped_resolved
      @stripped_resolved ||= @stripped.resolve
    end

    def keys(paired)
      paired ? (full_resolved.keys | stripped_resolved.keys) : full_resolved.keys
    end

    def tally(paired:)
      excluded_files = @options.fetch(:exclude_files, [])
      keys(paired).each do |key|
        path = key.first
        tally = (@files[path] ||= Tally.new)
        tally.count
        @total.count
        reason = exclusion(key, paired, excluded_files)
        if reason.is_a?(Symbol)
          tally.exclude(reason)
          @total.exclude(reason)
        else
          record(tally, key, *reason)
        end
      end
      @survivors.sort_by! { |s| [ s[:path], s[:line], s[:column], s[:mutator] ] }
    end

    def record(tally, key, full, stripped)
      [ tally, @total ].each { |t| paired_record(t, full, stripped) }
      return unless full == :survived

      @survivors << { path: key[0], line: key[1].to_i, column: key[2].to_i, mutator: key[5].to_s, replacement: key[6] }
    end

    def paired_record(tally, full, stripped)
      stripped ? tally.add_pair(full, stripped) : tally.add_full(full)
    end

    # A Symbol is an exclusion reason; an Array is [full status, stripped status].
    def exclusion(key, paired, excluded_files)
      return :excluded_file if excluded_files.include?(key.first)

      cells = paired ? [ full_resolved[key], stripped_resolved[key] ] : [ full_resolved[key] ]
      return :unmatched if cells.any? { |c| c.nil? || c[:state] == :unmatched }
      return :flaky if cells.any? { |c| c[:state] == :flaky }

      statuses = cells.map { |c| c[:status] }
      bad = statuses.find { |s| %i[timeout error ignored pending].include?(s) }
      return bad if bad

      paired ? statuses : [ statuses.first, nil ]
    end

    def over_limit?
      return false unless classified?

      keys_total = @total.mutants
      keys_total.positive? && (@total.excluded[:unmatched] + @total.excluded[:flaky]).fdiv(keys_total) > EXCLUDE_LIMIT
    end

    def excluded_share
      "#{@total.excluded[:unmatched] + @total.excluded[:flaky]} of #{@total.mutants}"
    end
  end

  # Turns an Analysis into the JSON structure and the text report.
  module Render
    module_function

    def ratio(value)
      value&.round(4)
    end

    def tally_hash(tally, classified)
      adjusted_reason = adjusted_unavailable(tally, classified)
      {
        mutants: tally.mutants, included: tally.included,
        excluded: EXCLUSION_REASONS.to_h { |r| [ r.to_s, tally.excluded[r] ] }.reject { |_, v| v.zero? },
        killed: tally.killed, survived: tally.survived,
        crash_kills: classified ? tally.crash : nil,
        assertion_kills: classified ? tally.assertion : nil,
        raw_score: ratio(tally.raw),
        adjusted_score: adjusted_reason ? nil : ratio(tally.adjusted),
        adjusted_unavailable: adjusted_reason
      }
    end

    def adjusted_unavailable(tally, classified)
      return nil if classified && tally.adjusted_denominator.positive?
      return 'classification unavailable' unless classified

      'zero mutants left after removing crash kills'
    end

    def to_h(analysis)
      classified = analysis.classified?
      {
        version: VERSION,
        crash_classification: classified ? 'available' : UNAVAILABLE,
        unavailable_reason: analysis.unavailable_reason,
        overall: tally_hash(analysis.total, classified),
        files: analysis.files.sort.to_h { |path, t| [ path, tally_hash(t, classified) ] },
        survivors: analysis.survivors,
        notes: analysis.notes
      }
    end

    def pct(value)
      value.nil? ? UNAVAILABLE : format('%.1f%%', value * 100)
    end

    def block(name, data, indent)
      pad = ' ' * indent
      adjusted = data[:adjusted_score].nil? ? UNAVAILABLE : pct(data[:adjusted_score])
      [ "#{pad}#{name}",
                "#{pad}  mutants: #{data[:mutants]}, included: #{data[:included]}",
                "#{pad}  excluded: #{excluded_text(data[:excluded])}",
                "#{pad}  killed: #{data[:killed]}, survived: #{data[:survived]}",
                "#{pad}  crash kills: #{data[:crash_kills] || UNAVAILABLE}",
                "#{pad}  assertion kills: #{data[:assertion_kills] || UNAVAILABLE}",
                "#{pad}  raw score: #{pct(data[:raw_score])}",
                "#{pad}  adjusted score: #{adjusted}" ]
    end

    def excluded_text(excluded)
      excluded.empty? ? 'none' : excluded.map { |reason, n| "#{reason} #{n}" }.join(', ')
    end

    def text(analysis)
      data = to_h(analysis)
      lines = [ 'mutation report (advisory, report-only)' ]
      lines << if analysis.classified?
                 'crash classification: available (paired run)'
      else
        "crash classification: #{UNAVAILABLE} (#{data[:unavailable_reason]})"
      end
      lines.concat(block('overall', data[:overall], 0))
      data[:files].each { |path, file| lines.concat(block(path, file, 2)) }
      lines << 'surviving mutants:'
      lines.concat(data[:survivors].empty? ? [ '  none' ] : data[:survivors].map { |s| survivor_line(s) })
      data[:notes].each { |note| lines << "note: #{note}" }
      "#{lines.join("\n")}\n"
    end

    def survivor_line(survivor)
      "  #{survivor[:path]}:#{survivor[:line]}:#{survivor[:column]} #{survivor[:mutator]} replacement #{survivor[:replacement].inspect}"
    end
  end

  # Command line. Every path exits 0: this is a report, never a gate.
  module CLI
    module_function

    def run(argv, out: $stdout)
      command = argv.first
      unless command == 'report'
        out.puts USAGE
        return 0
      end

      options = parse(argv.drop(1))
      analysis = Analysis.new(full: Run.new(options[:full]), stripped: Run.new(options[:stripped]), options: options)
      out.puts(options[:json] ? JSON.pretty_generate(Render.to_h(analysis)) : Render.text(analysis))
      0
    end

    def list(value)
      value.to_s.split(',').map(&:strip).reject(&:empty?)
    end

    def parse(args)
      options = { full: [], stripped: [], exclude_files: [], json: false }
      until args.empty?
        flag = args.shift
        case flag
        when '--json' then options[:json] = true
        when '--full' then options[:full] = list(args.shift)
        when '--stripped' then options[:stripped] = list(args.shift)
        when '--exclude-files' then options[:exclude_files] = list(args.shift)
        when '--real-baseline' then options[:real_baseline] = args.shift
        when '--stripped-baseline' then options[:stripped_baseline] = args.shift
        end
      end
      options
    end
  end
end

exit MutationReport::CLI.run(ARGV) if __FILE__ == $PROGRAM_NAME
