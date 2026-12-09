# frozen_string_literal: true

require 'json'

# Splits test/*_test.rb across CI shards, and checks that the shards together
# ran every test file exactly once.
#
# The split is computed, not listed: every file gets a weight (its measured
# seconds when it is one of the slow browser-capture files in WEIGHTS, else
# DEFAULT_WEIGHT), and files are dealt heaviest first to the lightest shard,
# ties broken by name and then by shard index. That is deterministic for a
# given file list, keeps the slow files on separate shards, and means a newly
# added test file lands in some shard with no edit here. A file whose cost
# grows is one line in WEIGHTS.
#
# The guard does not trust the split, but only as far as its input goes. A
# report written from the planned split alone ('files' is the plan, 'runs' the
# minitest summary) proves coverage of the listing and the run floors, not that
# each file loaded. When a report carries a run report ('loaded', one entry
# per file with its runs, skips and outcome), `verify` also fails on a planned
# file that did not load, a file with 0 runs, a skip not on
# test/skip_allowlist.yml, and an INCOMPLETE or INFRA_FAILURE outcome. Every
# shard must reach MIN_SHARD_RUNS and the total MIN_RUNS.
#
# `verify --require-run-report` fails any shard report without 'loaded', so a
# broken reporter cannot pass as a report that never had one. It is off by
# default here; the reporter phase turns it on in CI once test/run_report.rb
# exists. `report ... --run-report PATH` is how a shard attaches its run
# report; without the flag the report has no 'loaded' key.
module TestShards
  module_function

  GLOB = 'test/*_test.rb'

  # Seconds per file from one local run, rounded: every file over about 5s.
  # The rest are short enough that a flat weight balances them.
  WEIGHTS = {
    'test/walkthrough_diagram_capture_test.rb' => 115,
    'test/walkthrough_diagram_lanes_capture_test.rb' => 80,
    'test/walkthrough_environment_capture_test.rb' => 60,
    'test/color_check_test.rb' => 50,
    'test/install_test.rb' => 30,
    'test/walkthrough_live_browser_test.rb' => 20,
    'test/walkthrough_crisp_docker_test.rb' => 20,
    'test/walkthrough_diagram_lanes_generated_test.rb' => 17,
    'test/prototype_ux_lint_test.rb' => 16,
    'test/agent_contract_test.rb' => 9,
    'test/walkthrough_pass2_docker_test.rb' => 7,
    'test/change_artifact_test.rb' => 7
  }.freeze
  DEFAULT_WEIGHT = 1.0

  # Floor on the total runs across shards. The suite had 2,491 when this was
  # written; a drop below the floor means tests stopped loading, not that a
  # shard was rebalanced.
  MIN_RUNS = 2_450

  # Floor on each shard's runs. The smallest shard on the last main run had
  # 1,708; a shard under 1,000 lost files.
  MIN_SHARD_RUNS = 1_000

  ALLOWLIST = File.expand_path('../test/skip_allowlist.yml', __dir__)
  BAD_OUTCOMES = %w[INCOMPLETE INFRA_FAILURE].freeze

  # [file, test] pairs whose skip passes.
  def allowlist(path = ALLOWLIST)
    require 'yaml'
    Array(YAML.safe_load_file(path)).map { |e| [ e.fetch('file'), e.fetch('test') ] }
  end

  def files(root = Dir.pwd)
    Dir.chdir(root) { Dir[GLOB].sort }
  end

  def weight(file) = WEIGHTS.fetch(file, DEFAULT_WEIGHT)

  # Every shard's file list, index 0 first.
  def split(all, total)
    raise ArgumentError, "shard total must be positive, got #{total}" unless total.positive?

    shards = Array.new(total) { [] }
    loads = Array.new(total, 0.0)
    all.sort_by { |f| [ -weight(f), f ] }.each do |f|
      i = loads.each_with_index.min_by { |load, idx| [ load, idx ] }.last
      shards[i] << f
      loads[i] += weight(f)
    end
    shards.map(&:sort)
  end

  # The files for shard `index` of `total`, 1-based, from a "2/4" spec.
  def for_spec(spec, all = files)
    index, total = parse(spec)
    split(all, total)[index - 1]
  end

  def parse(spec)
    m = /\A(\d+)\/(\d+)\z/.match(spec.to_s.strip)
    raise ArgumentError, "TEST_SHARD must look like 2/4, got #{spec.inspect}" unless m

    index = m[1].to_i
    total = m[2].to_i
    raise ArgumentError, "shard #{index} is outside 1..#{total}" unless index.between?(1, total)

    [ index, total ]
  end

  # Problems with a set of shard reports (each { 'files' => [...], 'runs' => n })
  # against the expected file list. Empty means the shards covered it.
  def problems(reports, expected, min_runs: MIN_RUNS, min_shard_runs: MIN_SHARD_RUNS, allowed: allowlist,
               require_run_report: false)
    ran = reports.flat_map { |r| Array(r['files']) }
    errors = reports.flat_map { |r| shard_problems(r, min_shard_runs, allowed, require_run_report) }
    dupes = ran.tally.select { |_, n| n > 1 }.keys.sort
    errors << "ran in more than one shard: #{dupes.join(', ')}" unless dupes.empty?
    missing = expected - ran
    errors << "never ran: #{missing.join(', ')}" unless missing.empty?
    extra = ran.uniq - expected
    errors << "ran but not in #{GLOB}: #{extra.join(', ')}" unless extra.empty?
    runs = reports.sum { |r| r['runs'].to_i }
    errors << "only #{runs} runs across shards, expected at least #{min_runs}" if runs < min_runs
    errors
  end

  # One shard's own problems: its run floor and, when it carries a run report
  # ('loaded' => [{ 'file', 'runs', 'skips' => [{ 'name', 'message' }],
  # 'outcome' }]), what actually loaded and how it ended.
  def shard_problems(report, min_shard_runs, allowed, require_run_report = false)
    name = report['shard'] || '?'
    errors = []
    runs = report['runs'].to_i
    errors << "shard #{name} ran #{runs} tests, under the per-shard floor #{min_shard_runs}" if runs < min_shard_runs
    unless report.key?('loaded')
      errors << "shard #{name} carries no run report" if require_run_report
      return errors
    end

    loaded = Array(report['loaded'])
    files = loaded.map { |e| e['file'] }
    not_loaded = Array(report['files']) - files
    errors << "shard #{name} planned but did not load: #{not_loaded.join(', ')}" unless not_loaded.empty?
    loaded.each { |entry| errors.concat(entry_problems(name, entry, allowed)) }
    errors
  end

  def entry_problems(name, entry, allowed)
    file = entry['file']
    errors = []
    errors << "shard #{name} loaded #{file} with 0 runs" if entry['runs'].to_i.zero?
    Array(entry['skips']).each do |skip|
      next if allowed.include?([ file, skip['name'] ])

      errors << "shard #{name} skip not on the allowlist: #{file} #{skip['name']} (#{skip['message']})"
    end
    outcome = entry['outcome'].to_s
    errors << "shard #{name} #{file} ended #{outcome}" if BAD_OUTCOMES.include?(outcome)
    errors
  end

  # One entry per file line of a run report (JSON lines with a 'file' key);
  # a missing report reads as nothing loaded, so verify fails every file.
  def read_run_report(path)
    return [] unless File.exist?(path)

    File.readlines(path).filter_map do |line|
      entry = JSON.parse(line)
      entry if entry['file']
    end
  end

  # The run count from minitest's summary line in a shard's output.
  def runs_in(output)
    line = output.to_s.lines.grep(/\A\d+ runs, \d+ assertions/).last
    line ? line.to_i : 0
  end

  def cli(argv, out: $stdout, err: $stderr)
    case argv.first
    when 'list'
      out.puts(for_spec(argv[1]))
      0
    when 'report'
      _, spec, log, dest, flag, run_report = argv
      return usage(err) unless flag.nil? || (flag == '--run-report' && run_report)

      data = { 'shard' => spec, 'files' => for_spec(spec), 'runs' => runs_in(File.read(log)) }
      data['loaded'] = read_run_report(run_report) if run_report
      File.write(dest, JSON.generate(data))
      0
    when 'verify'
      paths = argv.drop(1)
      required = !paths.delete('--require-run-report').nil?
      reports = paths.map { |path| JSON.parse(File.read(path)) }
      errors = problems(reports, files, require_run_report: required)
      errors.each { |e| err.puts "test shards: #{e}" }
      out.puts "test shards: #{reports.size} shards ran #{reports.sum { |r| r['runs'].to_i }} tests" if errors.empty?
      errors.empty? ? 0 : 1
    else
      usage(err)
    end
  end

  def usage(err)
    err.puts 'usage: test_shards.rb list N/T | report N/T LOG OUT.json [--run-report RUN.jsonl] | ' \
             'verify [--require-run-report] REPORT.json...'
    2
  end
end

exit TestShards.cli(ARGV) if $PROGRAM_NAME == __FILE__
