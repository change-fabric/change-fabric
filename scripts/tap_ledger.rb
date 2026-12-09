#!/usr/bin/env ruby
# frozen_string_literal: true

require 'date'
require 'fileutils'
require 'json'
require 'optparse'
require 'set'
require 'time'
require_relative 'approval_console/canonical'
require_relative 'cf_project_identity'

# The tap ledger: an append-only record of the console taps one repo costs, and
# the report that counts them. Writers (`approval_console.rb request` and
# `record`) call `TapLedger.append`; a ledger error never changes an exit code,
# so the report reconciles the ledger against the recorded receipts, which are
# the source of truth for what was approved.
#
#   ruby scripts/tap_ledger.rb report [--repo PATH] [--since ISO] [--until ISO]
#                                     [--by type|day|window] [--json]
#   ruby scripts/tap_ledger.rb baseline --repo-slug OWNER/REPO --from DATE --to DATE [--json]
#
# The baseline reads only the receipt stores (never ~/.claude/cf/secrets) and
# leaves override files out. The report does not re-verify proofs: it counts
# what the stores hold, and the guards verify when they read.
class TapLedger
  EVENTS = %w[requested approved denied expired obsolete covered refused ready_check_skipped].freeze
  FINAL = %w[approved denied expired obsolete].freeze
  STORES = { 'carve_outs' => 'carve-out', 'releases' => 'release', 'run-scripts' => 'run-script', 'autopilot' => 'autopilot' }.freeze
  REPO_PREFIX = 'repo:github.com/'

  Tap = Struct.new(:request_id, :type, :at, :source, :id, :expires_at, keyword_init: true)

  def self.change_dir = File.join(Dir.home, '.claude', 'cf', 'change')

  def self.repo_slug(repo_id) = repo_id.to_s.delete_prefix(REPO_PREFIX)

  # Appends one row under an exclusive lock. Raises on a failed write; the
  # callers rescue and print one stderr line. `binding` is the type's own key
  # beside the sha (script sha256, PR URL or tag), when it has one.
  def self.append(repo_id:, event:, type:, request_id: nil, sha: nil, window_id: nil, detail: nil, approved_at: nil,
                  binding: nil, now: Time.now, change_dir: self.change_dir)
    raise ArgumentError, "unknown tap event #{event}" unless EVENTS.include?(event)

    row = { 'v' => 1, 'at' => now.utc.iso8601, 'source' => 'console', 'event' => event, 'type' => type,
            'request_id' => request_id, 'repo' => repo_slug(repo_id), 'sha' => sha, 'window_id' => window_id,
            'detail' => detail.to_s[0, 240] }
    row['approved_at'] = approved_at if approved_at
    row['binding'] = binding if binding
    file = ledger_file(repo_id, change_dir)
    FileUtils.mkdir_p(File.dirname(file))
    File.open("#{file}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      File.open(file, 'a', 0o600) { |out| out.write("#{JSON.generate(row)}\n") }
    end
    row
  end

  def self.ledger_file(repo_id, change_dir = self.change_dir)
    File.join(change_dir, 'taps', "#{CfProjectIdentity.slug(repo_id)}.jsonl")
  end

  def initialize(repo_id:, change_dir: self.class.change_dir)
    @repo_id = repo_id
    @dir = change_dir
  end

  # Ledger rows, oldest first. Unparsable lines are skipped.
  def rows
    file = self.class.ledger_file(@repo_id, @dir)
    return [] unless File.file?(file)

    File.readlines(file).filter_map do |line|
      row = JSON.parse(line)
      row if row.is_a?(Hash) && row['at']
    rescue JSON::ParserError
      nil
    end
  end

  # One entry per recorded receipt of this repo: [Tap, ...].
  def receipts
    STORES.flat_map do |dir, type|
      Dir.glob(File.join(@dir, dir, '*.json')).filter_map { |file| receipt(file, type) }
    end
  end

  # The report as a hash. Taps are deduplicated by request id and dated by the
  # signed approval time.
  def report(since: nil, until_time: nil)
    all, flags = reconcile(rows, receipts)
    in_period = ->(time) { (since.nil? || time >= since) && (until_time.nil? || time <= until_time) }
    taps = all.select { |tap| in_period.call(tap.at) }
    ids = taps.map(&:request_id)
    shown = flags.merge('unlogged' => flags['unlogged'] & ids, 'unreconciled' => flags['unreconciled'] & ids)
    # Windows are counted from every tap, so a period never clips one; the
    # period only picks which windows are listed.
    { 'taps' => taps, 'flags' => shown, 'windows' => windows(all, flags).select { |w| in_period.call(Time.iso8601(w['start'])) } }
  end

  private

  def receipt(file, type)
    record = JSON.parse(File.read(file))
    return nil unless record.is_a?(Hash) && record['repo'] == @repo_id

    body = JSON.parse(record.dig('proof', 'body').to_s)
    payload = JSON.parse(record.dig('proof', 'receipt', 'payload').to_s)
    at = Time.iso8601(payload['accepted_at'] || record['recorded_at'])
    Tap.new(request_id: payload['request_id'] || body['request_id'] || File.basename(file, '.json'), type: type, at: at,
            source: :receipt, id: type == 'autopilot' ? ApprovalConsole::Canonical.body_sha256(record['proof']['body']) : nil,
            expires_at: type == 'autopilot' ? Time.iso8601(body['autopilot_expires_at']) : nil)
  rescue JSON::ParserError, SystemCallError, ArgumentError, TypeError, NoMethodError
    nil
  end

  # Merges receipts and ledger approved rows. A receipt wins (signed time);
  # a receipt with no approved row is `unlogged`, an approved row with no
  # receipt is `unreconciled`.
  def reconcile(ledger, receipts)
    by_receipt = receipts.to_h { |tap| [ tap.request_id, tap ] }
    approved = ledger.select { |row| row['event'] == 'approved' && row['request_id'] }.to_h { |row| [ row['request_id'], row ] }
    flags = { 'unlogged' => [], 'unreconciled' => [], 'no_outcome' => [] }
    taps = by_receipt.values
    flags['unlogged'] = by_receipt.keys.reject { |id| approved.key?(id) }
    approved.each do |id, row|
      next if by_receipt.key?(id)

      flags['unreconciled'] << id
      taps << Tap.new(request_id: id, type: row['type'], at: Time.iso8601(row['approved_at'] || row['at']), source: :ledger)
    end
    flags['no_outcome'] = open_requests(ledger, by_receipt)
    [ taps, flags ]
  end

  # Request ids with a `requested` row and no final outcome row.
  def open_requests(ledger, by_receipt)
    finished = ledger.select { |row| FINAL.include?(row['event']) }.to_set { |row| row['request_id'] }
    ledger.select { |row| row['event'] == 'requested' && !finished.include?(row['request_id']) }
          .map { |row| { 'request_id' => row['request_id'], 'at' => row['at'], 'receipt' => by_receipt.key?(row['request_id']) } }
          .uniq { |row| row['request_id'] }
  end

  # A window needs its signed receipt (for its end). An approved ledger row
  # with no receipt is only flagged `unreconciled`.
  def windows(taps, flags)
    first = rows.filter_map { |row| parse_time(row['at']) }.min
    taps.select { |tap| tap.type == 'autopilot' && tap.source == :receipt }.sort_by(&:at).map { |own| window(own, taps, flags, first) }
  end

  def parse_time(text)
    Time.iso8601(text.to_s)
  rescue ArgumentError
    nil
  end

  def window(own, taps, flags, first)
    stop = window_end(own)
    inside = ->(time) { time >= own.at && time <= stop }
    inner = taps.select { |tap| tap.type != 'autopilot' && inside.call(tap.at) }
    members = inner + [ own ]
    reasons = []
    reasons << 'ledger starts after the window began' if first.nil? || first > own.at
    reasons << 'unlogged receipt inside the window' if members.any? { |tap| flags['unlogged'].include?(tap.request_id) }
    reasons << 'ledger approval with no receipt inside the window' if members.any? { |tap| tap.source == :ledger }
    reasons << 'requested with no final outcome inside the window' if open_inside?(flags, inside, own)
    count = inner.size + 1
    { 'id' => own.id, 'start' => own.at.utc.iso8601, 'end' => stop.utc.iso8601, 'taps' => count,
      'incomplete' => !reasons.empty?, 'reasons' => reasons, 'count' => reasons.empty? ? count : nil }
  end

  def open_inside?(flags, inside, own)
    flags['no_outcome'].any? { |row| row['request_id'] != own.request_id && inside.call(Time.iso8601(row['at'])) }
  end

  # A window ends at its signed expiry, or at its tombstone when that is
  # earlier.
  def window_end(own)
    ended = File.join(@dir, 'autopilot', "#{own.id}.ended")
    return own.expires_at unless File.file?(ended)

    [ own.expires_at, Time.iso8601(JSON.parse(File.read(ended))['ended_at']) ].min
  rescue JSON::ParserError, SystemCallError, ArgumentError, TypeError
    own.expires_at
  end
end

# Baseline: recorded approvals of one repo in a date range, from the receipt
# stores only.
class TapBaseline
  def initialize(change_dir: TapLedger.change_dir) = @dir = change_dir

  def run(repo_slug:, from:, to:)
    repo = "#{TapLedger::REPO_PREFIX}#{repo_slug}"
    first = Date.iso8601(from)
    last = Date.iso8601(to)
    found = TapLedger::STORES.flat_map do |dir, type|
      Dir.glob(File.join(@dir, dir, '*.json')).reject { |file| file.end_with?('.override') }.filter_map do |file|
        record = JSON.parse(File.read(file))
        day = Date.iso8601(record['recorded_at'].to_s[0, 10]) if record.is_a?(Hash) && record['repo'] == repo
        [ type, day.iso8601 ] if day && day.between?(first, last)
      rescue JSON::ParserError, SystemCallError, ArgumentError
        nil
      end
    end
    { 'repo' => repo, 'from' => from, 'to' => to, 'total' => found.size,
      'by_type' => found.map(&:first).tally.sort.to_h, 'by_day' => found.map(&:last).tally.sort.to_h }
  end
end

class TapLedgerCLI
  USAGE = 'usage: tap_ledger.rb report [--repo PATH] [--since ISO] [--until ISO] [--by type|day|window] [--json] | ' \
          'baseline --repo-slug OWNER/REPO --from DATE --to DATE [--json]'

  def self.run(argv, out: $stdout, err: $stderr, change_dir: TapLedger.change_dir)
    verb, *rest = argv
    opts = { by: 'type' }
    OptionParser.new do |o|
      o.on('--repo PATH') { |v| opts[:repo] = v }
      o.on('--since ISO') { |v| opts[:since] = Time.iso8601(v) }
      o.on('--until ISO') { |v| opts[:until] = Time.iso8601(v) }
      o.on('--by KIND', %w[type day window]) { |v| opts[:by] = v }
      o.on('--json') { opts[:json] = true }
      o.on('--repo-slug SLUG') { |v| opts[:slug] = v }
      o.on('--from DATE') { |v| opts[:from] = v }
      o.on('--to DATE') { |v| opts[:to] = v }
    end.parse!(rest)
    case verb
    when 'report' then report(opts, out, change_dir)
    when 'baseline' then baseline(opts, out, err, change_dir)
    else
      err.puts USAGE
      2
    end
  rescue OptionParser::ParseError, ArgumentError => e
    err.puts "tap_ledger: #{e.message}"
    err.puts USAGE
    2
  end

  def self.report(opts, out, change_dir)
    repo_id = CfProjectIdentity.for(opts[:repo] || Dir.pwd).id
    data = TapLedger.new(repo_id: repo_id, change_dir: change_dir).report(since: opts[:since], until_time: opts[:until])
    taps = data['taps']
    groups = { 'type' => taps.map(&:type), 'day' => taps.map { |t| t.at.utc.strftime('%F') } }
    result = { 'repo' => repo_id, 'by' => opts[:by], 'total' => taps.size, 'flags' => data['flags'] }
    if opts[:by] == 'window'
      result['windows'] = data['windows']
    else
      result['counts'] = groups.fetch(opts[:by]).tally.sort.to_h
    end
    opts[:json] ? out.puts(JSON.generate(result)) : print_report(result, out)
    0
  end

  def self.print_report(result, out)
    if result['windows']
      out.puts 'no autopilot window in the period' if result['windows'].empty?
      result['windows'].each do |w|
        verdict = w['incomplete'] ? "incomplete (#{w['reasons'].join('; ')})" : w['count'].to_s
        out.puts "window #{w['id'].to_s[0, 12]} #{w['start']} to #{w['end']}: #{verdict}"
      end
    else
      result['counts'].each { |key, count| out.puts "#{key}: #{count}" }
      out.puts "total: #{result['total']}"
    end
    result['flags'].each { |name, ids| out.puts "#{name}: #{ids.size}" unless ids.empty? }
  end

  def self.baseline(opts, out, err, change_dir)
    unless opts[:slug] && opts[:from] && opts[:to]
      err.puts USAGE
      return 2
    end
    data = TapBaseline.new(change_dir: change_dir).run(repo_slug: opts[:slug], from: opts[:from], to: opts[:to])
    if opts[:json]
      out.puts JSON.pretty_generate(data)
    else
      out.puts "baseline #{data['repo']} #{data['from']} to #{data['to']}: #{data['total']} " \
               "(#{data['by_type'].map { |type, count| "#{count} #{type}" }.join(', ')})"
      data['by_day'].each { |day, count| out.puts "  #{day}: #{count}" }
    end
    0
  end
end

exit(TapLedgerCLI.run(ARGV)) if __FILE__ == $PROGRAM_NAME
