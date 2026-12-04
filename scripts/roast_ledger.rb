# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'time'
require_relative 'roast_followups'

# The per-run P2 ledger: roast/p2-ledger.jsonl beside the rounds, one JSON
# object per standing (not rebutted) P2, written at the stop and upserted by
# id. P2 and below never block; the ledger is where they are kept.
module RoastLedger
  FILE = 'p2-ledger.jsonl'
  SCHEMA = 1

  module_function

  def path(dir) = File.join(dir.to_s, FILE)

  def line(round, issue, dir:, source:, score:, verdict: nil, at: Time.now.utc)
    index = issue.fetch('index', 0)
    { 'schema' => SCHEMA, 'id' => RoastFollowups.id_for(round, index, issue), 'round' => round, 'severity' => 'P2',
      'kind' => issue['kind'], 'where' => issue['where'] || issue['screen'], 'problem' => issue['problem'],
      'fix' => issue['fix'], 'verdict' => verdict, 'source' => source, 'out_dir' => dir.to_s,
      'score_advisory' => score, 'recorded_at' => at.iso8601 }
  end

  def read(file)
    return [] unless File.file?(file)

    File.readlines(file, chomp: true).reject(&:empty?).filter_map do |l|
      JSON.parse(l)
    rescue JSON::ParserError
      nil
    end
  end

  # Replaces lines with the same id, appends new ones, rewrites atomically.
  # An empty list leaves no file behind unless one exists. Returns the path.
  def upsert(file, entries)
    return file if entries.empty? && !File.file?(file)

    list = read(file)
    entries.each do |e|
      i = list.index { |x| x['id'] == e['id'] }
      i ? list[i] = e : list << e
    end
    FileUtils.mkdir_p(File.dirname(file))
    tmp = "#{file}.tmp"
    File.write(tmp, list.map { |e| "#{JSON.generate(e)}\n" }.join)
    File.rename(tmp, file)
    file
  end
end
