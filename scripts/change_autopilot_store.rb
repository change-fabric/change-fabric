#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'time'
require_relative 'approval_console/canonical'
require_relative 'change_receipt_store'

# Phone-approved autopilot receipts, keyed by repo and the SHA-256 of the
# signed body (the autopilot id), under ~/.claude/cf/change/autopilot/.
# ApprovalConsole::Recorder is the only writer of a receipt; change_autopilot.rb
# reads every record with `all` and re-verifies each proof, so a file placed
# here by anything else never counts. Beside each receipt live the tombstone
# (<id>.ended, written by `autopilot end`) and the ledger of waivers taken
# (<id>.jsonl). A tombstone only narrows: nothing here extends an autopilot.
#
# The ledger is hash-chained: each row carries `prev` (SHA-256 of the previous
# line's bytes, without its newline, or GENESIS for the first) and
# `row_sha256` (SHA-256 of the canonical JSON of the row without that field).
# Rows written before the chain existed have no `prev`; they form an unchained
# prefix. After every append, the last row_sha256 and the row count go to
# checkpoints/<id>.json, so a deleted tail or a deleted file is caught too,
# which the chain alone cannot. Tamper-evident, not tamper-proof: anyone who
# can rewrite both files can forge both.
class ChangeAutopilotStore < ChangeReceiptStore
  DIR = 'autopilot'
  ID = /\A[0-9a-f]{64}\z/
  GENESIS = '0' * 64
  CHECKPOINTS = 'checkpoints'
  TORN_TAIL = 'unterminated last line, recoverable on next append'

  # Raised by append_ledger when the ledger does not verify before the append.
  class LedgerBroken < StandardError; end

  # The outcome of verifying one ledger. `broken_line` is 1-based, or nil when
  # the chain holds and only the checkpoint failed.
  Verdict = Struct.new(:ok, :rows, :unchained, :broken_line, :reason, :last_row_sha256, keyword_init: true)

  # Verifies ledger lines (each with its newline) against a checkpoint, which
  # is nil when none exists or :unreadable. Pure: no file access.
  def self.verify_lines(lines, checkpoint)
    if lines.last && !lines.last.end_with?("\n") && verify_lines(lines[0...-1], checkpoint).ok
      # A torn append past the checkpoint: never counted, safe to trim.
      return Verdict.new(ok: false, rows: lines.size, broken_line: lines.size, reason: TORN_TAIL)
    end

    shas = []
    previous = nil
    lines.each_with_index do |raw, index|
      problem = line_problem(raw, previous, shas)
      return Verdict.new(ok: false, rows: lines.size, unchained: shas.count(nil), broken_line: index + 1, reason: problem) if problem

      previous = raw.chomp
    end
    verdict = Verdict.new(ok: true, rows: lines.size, unchained: shas.count(nil), last_row_sha256: shas.last)
    problem = checkpoint_problem(shas, checkpoint)
    problem ? verdict.tap { |v| v.ok = false; v.reason = problem } : verdict
  end

  # Why one line breaks the chain, or nil; appends its row_sha256 (nil for a
  # row of the unchained prefix) to `shas`.
  def self.line_problem(raw, previous, shas)
    return 'unterminated line' unless raw.end_with?("\n")

    row = parse_row(raw.chomp) or return 'unparsable line'
    if shas.compact.empty? && !row.key?('prev')
      shas << nil
      return nil
    end
    return 'prev does not match the previous line' unless row['prev'] == line_sha256(previous)
    return 'row_sha256 does not match the row' unless row['row_sha256'] == row_sha256(row)

    shas << row['row_sha256']
    nil
  end

  def self.checkpoint_problem(shas, checkpoint)
    return nil if checkpoint.nil?
    return 'checkpoint unreadable' if checkpoint == :unreadable
    return "checkpoint mismatch: #{shas.size} rows, the checkpoint expects at least #{checkpoint['rows']}" if shas.size < checkpoint['rows']
    return nil if shas[checkpoint['rows'] - 1] == checkpoint['row_sha256']

    "checkpoint mismatch: line #{checkpoint['rows']} is not the checkpointed row"
  end

  def self.parse_row(text)
    row = JSON.parse(text)
    row.is_a?(Hash) ? row : nil
  rescue JSON::ParserError
    nil
  end

  def self.line_sha256(text) = text.nil? ? GENESIS : Digest::SHA256.hexdigest(text.b)

  def self.row_sha256(row) = Digest::SHA256.hexdigest(ApprovalConsole::Canonical.serialize(row.except('row_sha256')).b)

  # The row as written: `prev` links it to `previous` (the last line's text).
  def self.chain(row, previous)
    linked = row.except('prev', 'row_sha256').merge('prev' => line_sha256(previous))
    linked.merge('row_sha256' => row_sha256(linked))
  end

  # The directory the per-type stores share (~/.claude/cf/change).
  def change_dir = File.dirname(@root)

  def record(repo:, autopilot_id:, proof:, policy_sha:, recorded_by:, approver: nil)
    write({ repo: repo, autopilot_id: autopilot_id }, proof: proof, policy_sha: policy_sha, recorded_by: recorded_by, approver: approver)
  end

  def lookup(repo:, autopilot_id:) = read(repo: repo, autopilot_id: autopilot_id)

  # Every parseable receipt on disk, valid or not; the reader verifies them.
  def all
    Dir.glob(File.join(@root, '*.json')).filter_map do |file|
      record = JSON.parse(File.read(file))
      record if record.is_a?(Hash)
    rescue JSON::ParserError, SystemCallError
      nil
    end
  end

  # Ends the autopilot at once. Raises on a bad id or a failed write, so the
  # caller can exit nonzero.
  def end!(autopilot_id:, by:, reason:, at: Time.now)
    FileUtils.mkdir_p(@root)
    File.write(file_for(autopilot_id, 'ended'), JSON.generate('ended_at' => at.utc.iso8601, 'by' => by.to_s, 'reason' => reason.to_s))
  end

  # Written when an autopilot is first published to the prod runner, before the
  # refs are pushed, with the checkout it was published from. `end` reads it to
  # know the runner needs an end marker, whatever the current CHANGE.md says.
  def mark_published(autopilot_id, root:)
    FileUtils.mkdir_p(@root)
    File.write(file_for(autopilot_id, 'published'), JSON.generate('root' => root.to_s))
  end

  # The checkout root it was published from, or nil when it never was.
  def published_root(autopilot_id)
    path = file_for(autopilot_id, 'published')
    return nil unless File.file?(path)

    JSON.parse(File.read(path))['root'].to_s
  rescue JSON::ParserError, SystemCallError
    ''
  end

  # An ended autopilot whose end the prod runner has not been told about yet.
  # Written before the tombstone and cleared only once the runner confirms, so
  # a failed publish is retried by the next `end`.
  def mark_pending(autopilot_id, repo:, by:, reason:)
    FileUtils.mkdir_p(@root)
    File.write(file_for(autopilot_id, 'pending'), JSON.generate('repo' => repo, 'by' => by.to_s, 'reason' => reason.to_s))
  end

  def clear_pending(autopilot_id) = FileUtils.rm_f(file_for(autopilot_id, 'pending'))

  # [{'id', 'by', 'reason'}] for one repo.
  def pending(repo:)
    Dir.glob(File.join(@root, '*.pending')).filter_map do |file|
      row = JSON.parse(File.read(file))
      { 'id' => File.basename(file, '.pending'), 'by' => row['by'], 'reason' => row['reason'] } if row.is_a?(Hash) && row['repo'] == repo
    rescue JSON::ParserError, SystemCallError
      nil
    end
  end

  # The renewal request made for one window: its request id, when it was made
  # and when its tap window closes. One marker per window id (the next
  # request overwrites it), with its own extension so `all` never reads it.
  def mark_renewal(autopilot_id, request_id:, expires_at:, at: Time.now)
    FileUtils.mkdir_p(@root)
    File.write(file_for(autopilot_id, 'renewal'), JSON.generate('request_id' => request_id.to_s, 'expires_at' => expires_at.utc.iso8601,
                                                                'at' => at.utc.iso8601))
  end

  # {request_id:, expires_at:, at:} or nil when none or unreadable.
  def renewal(autopilot_id)
    path = file_for(autopilot_id, 'renewal')
    return nil unless File.file?(path)

    row = JSON.parse(File.read(path))
    { request_id: row['request_id'], expires_at: Time.iso8601(row['expires_at']), at: Time.iso8601(row['at']) }
  rescue JSON::ParserError, SystemCallError, ArgumentError, TypeError
    nil
  end

  # A tombstone of any content ends it; an unreadable id counts as ended.
  def ended?(autopilot_id)
    File.exist?(file_for(autopilot_id, 'ended'))
  rescue ArgumentError
    true
  end

  # Appends one chained row and moves the checkpoint, under an exclusive lock
  # held from the read of the last line to the checkpoint rename. Raises when
  # the ledger does not verify first, or the append or checkpoint write fails;
  # a failed checkpoint write takes the appended row back out.
  def append_ledger(autopilot_id, row)
    path = file_for(autopilot_id, 'jsonl')
    FileUtils.mkdir_p(File.join(@root, CHECKPOINTS))
    locked(autopilot_id, File::LOCK_EX) do
      lines = read_lines(path)
      checkpoint = read_checkpoint(autopilot_id)
      verdict = self.class.verify_lines(lines, checkpoint)
      if verdict.reason == TORN_TAIL
        torn = lines.pop
        File.truncate(path, File.size(path) - torn.bytesize)
        warn "change_autopilot: trimmed a torn last line (#{torn.bytesize} bytes) from #{path}"
        verdict = self.class.verify_lines(lines, checkpoint)
      end
      raise LedgerBroken, "ledger #{autopilot_id[0, 12]} does not verify: #{verdict.reason}" unless verdict.ok

      chained = self.class.chain(row, lines.last&.chomp)
      size = File.file?(path) ? File.size(path) : 0
      begin
        File.open(path, 'a', 0o600) { |file| file.write("#{JSON.generate(chained)}\n") }
        write_checkpoint(autopilot_id, 'rows' => lines.size + 1, 'row_sha256' => chained['row_sha256'])
      rescue StandardError
        roll_back(path, size)
        raise
      end
      chained
    end
  end

  # Rows oldest first. A line that does not parse is kept as
  # {'corrupt' => true, 'line' => n} (1-based), never dropped.
  def ledger(autopilot_id)
    read_lines(file_for(autopilot_id, 'jsonl')).each_with_index.map do |line, index|
      self.class.parse_row(line.chomp) || { 'corrupt' => true, 'line' => index + 1 }
    end
  end

  # The chain and checkpoint verdict, read under a shared lock. A missing
  # ledger with no checkpoint is an empty, valid ledger.
  def verify_ledger(autopilot_id)
    path = file_for(autopilot_id, 'jsonl')
    read = -> { self.class.verify_lines(read_lines(path), read_checkpoint(autopilot_id)) }
    File.directory?(@root) ? locked(autopilot_id, File::LOCK_SH, &read) : read.call
  end

  private

  def locked(autopilot_id, mode)
    File.open("#{file_for(autopilot_id, 'jsonl')}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(mode)
      yield
    end
  end

  def read_lines(path) = File.file?(path) ? File.binread(path).lines : []

  def checkpoint_file(autopilot_id) = File.join(@root, CHECKPOINTS, File.basename(file_for(autopilot_id, 'json')))

  # nil when none exists; :unreadable for anything that is not a well-formed
  # checkpoint, so verification fails closed.
  def read_checkpoint(autopilot_id)
    path = checkpoint_file(autopilot_id)
    return nil unless File.exist?(path)

    data = JSON.parse(File.read(path))
    valid = data.is_a?(Hash) && data['rows'].is_a?(Integer) && data['rows'].positive? && data['row_sha256'].to_s.match?(ID)
    valid ? data : :unreadable
  rescue JSON::ParserError, SystemCallError
    :unreadable
  end

  def write_checkpoint(autopilot_id, data)
    path = checkpoint_file(autopilot_id)
    tmp = "#{path}.#{Process.pid}.tmp"
    File.write(tmp, JSON.generate(data))
    File.rename(tmp, path)
  ensure
    FileUtils.rm_f(tmp) if tmp
  end

  def roll_back(path, size)
    File.truncate(path, size) if File.file?(path) && File.size(path) > size
  rescue SystemCallError
    nil
  end

  def file_for(autopilot_id, ext)
    raise ArgumentError, "not an autopilot id: #{autopilot_id.inspect}" unless autopilot_id.to_s.match?(ID)

    File.join(@root, "#{autopilot_id}.#{ext}")
  end
end
