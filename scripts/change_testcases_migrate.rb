#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'yaml'
require 'date'
require 'fileutils'
require 'optparse'
require_relative 'change_suite'
require_relative 'change_config'

# The deterministic half of `cf:testcases migrate` (YAML suites to Playwright
# specs). The agent writes the specs; this script does everything that must not
# depend on an agent's judgment:
#
#   manifest        per-case JSON the agent writes specs from
#   check-specs     the case-id to spec-title map, one to one, and the
#                   assertion-count floor
#   yaml-results    normalize a YAML run's case-results.jsonl
#   pw-results      normalize a Playwright JSON report
#   overlay         copy generated files into a worktree, never over app code
#   mutate          break one selector in a scratch copy of a case or its spec
#   record-mutation fold one mutated run into the mutation record
#   parity          compare base and head results of both runners into
#                   migration-parity.md; exit 0 only when every case is proven
#   manifest-check  the release N+1 gate over config/testcases_migration.yml
#
# Parity is fail-closed. A case is proven only when it maps to exactly one spec
# test, that test asserts at least as much as the case, all four runs (YAML and
# Playwright, base and head) passed or failed definitively with identical
# verdicts, and breaking one selector made both runners fail it. Anything else
# is unproven, and a repo is migrated only when no case is.
module ChangeTestcasesMigrate
  Error = Class.new(StandardError)

  CASE_ANNOTATION = 'cf-case'
  SPEC_DIR = 'e2e/cf'
  MUTANT_PREFIX = '#cf-mutant-absent'
  DEFINITIVE = %w[pass fail].freeze
  CONSUMERS = (1..6).map { |n| "consumer-#{n}" }.freeze
  CONSUMER_STATUSES = %w[pending migrated waived].freeze
  MIGRATION_MANIFEST = File.expand_path('../config/testcases_migration.yml', __dir__)

  # Verbs whose bare string is not a CSS selector.
  URL_VERBS = %w[goto expect_url wait_for_url expect_status wait_for_response wait_for_network_idle eval screenshot].freeze
  # A mutated selector cannot fail these (an absent element is what they want),
  # so a mutation never picks one.
  ABSENCE_VERBS = %w[expect_hidden wait_until_hidden].freeze
  NON_SELECTOR_VERBS = (URL_VERBS + ABSENCE_VERBS).freeze
  TEST_START = /^[ \t]*test(?:\.(?:only|fixme|skip|slow|fail))?\(\s*(['"`])((?:\\.|(?!\1).)*)\1/
  CASE_TAG = /\{\s*type:\s*['"]#{CASE_ANNOTATION}['"]\s*,\s*description:\s*(['"`])((?:\\.|(?!\1).)*)\1\s*\}/
  SELECTOR_CALL = /(\b(?:locator|click|fill|dblclick|hover|check|waitForSelector|\$\$?)\()(['"`])((?:\\.|(?!\2).)*)\2/
  EXPECT_CALL = /\bexpect(?:\.soft|\.poll)?\(/

  module_function

  # --- manifest ---------------------------------------------------------------

  # One entry per case, in suite-then-file order. `case_key` is the annotation
  # every generated test carries. `title` is the suggested test title:
  # the acceptance sentence, then the tags as `@tag` tokens (E3, E5).
  def manifest(set, lane)
    cases = set.suites.flat_map do |suite|
      suite.cases.map { |item| case_entry(suite, item) }
    end
    { 'removal_version' => ChangeSuite::REMOVAL_VERSION, 'errors' => set.errors,
      'personas' => personas(lane, set), 'cases' => cases }
  end

  def case_entry(suite, item)
    steps = Array(item.steps)
    { 'case_key' => "#{item.suite}##{item.id}", 'suite' => item.suite, 'id' => item.id,
      'source_file' => suite.path, 'spec_file' => "#{SPEC_DIR}/#{item.suite}.spec.ts",
      'title' => title_for(item), 'tags' => item.tags, 'acceptance' => item.acceptance,
      'persona' => item.persona_name, 'readonly' => readonly?(item), 'quarantine' => quarantine_for(item),
      'steps' => steps.size, 'expects' => expect_count(steps), 'selectors' => selectors(steps),
      'retries' => item.retries }
  end

  def title_for(item)
    tokens = item.tags.map { |tag| "@#{tag.delete_prefix('@')}" }
    ([ item.acceptance.gsub(/\s+/, ' ') ] + tokens).join(' ')
  end

  def readonly?(item) = item.tags.any? { |tag| %w[read-only readonly].include?(tag.delete_prefix('@')) }

  def quarantine_for(item)
    return nil unless item.quarantine

    { 'reason' => item.quarantine.reason, 'until' => item.quarantine.until_on.iso8601,
      'annotation' => "{ type: 'quarantine', description: '#{item.quarantine.reason.to_s.gsub("'", "\\\\'")}; until=#{item.quarantine.until_on.iso8601}' }" }
  end

  def verb_of(step) = step.keys.map(&:to_s).find { |key| ChangeSuiteSchema::STEP_VERBS.include?(key) }

  def expect_count(steps) = steps.count { |step| ChangeFlowCompiler::ASSERTIONS.include?(verb_of(step)) }

  # Every selector string the case's steps use, in order, with its verb.
  def selectors(steps)
    steps.filter_map do |step|
      verb = verb_of(step)
      next if verb.nil? || URL_VERBS.include?(verb)

      value = step[verb]
      found = value.is_a?(String) ? value : (value.is_a?(Hash) ? value['selector'] : nil)
      { 'verb' => verb, 'selector' => found } if found.is_a?(String) && !found.empty?
    end
  end

  # Personas become Playwright `storageState` setup projects (E6): one auth
  # file per persona, written by a setup project that logs in with the same
  # env-named credentials the lane config declares.
  def personas(lane, set)
    declared = lane['personas'].is_a?(Hash) ? lane['personas'] : {}
    # `default` is the implicit persona backed by lanes.testcases.auth; it gets
    # a setup entry when a case uses it and a login is configured.
    declared = declared.merge('default' => lane['auth']) if default_login?(lane, set)
    names = set.named_personas.sort
    names.unshift('default') if default_login?(lane, set)
    names.map do |name|
      cfg = declared[name].is_a?(Hash) ? declared[name] : {}
      { 'name' => name, 'storage_state' => "#{SPEC_DIR}/.auth/#{name}.json", 'login_url' => cfg['login_url'],
        'email_env' => cfg['email_env'], 'password_env' => cfg['password_env'], 'declared' => !cfg.empty? }
    end
  end

  def default_login?(lane, set)
    lane['auth'].is_a?(Hash) && !lane['auth'].empty? &&
      set.suites.any? { |suite| suite.cases.any? { |item| item.persona_name == 'default' } }
  end

  # --- reading generated specs --------------------------------------------------

  Block = Struct.new(:file, :title, :cases, :expects, :body, :from, :to, keyword_init: true)

  # Splits a spec file at each `test(` call. The heuristic is deliberately
  # plain text: it is a floor on what the agent wrote, and a spec it cannot
  # attribute fails parity rather than passing it.
  def spec_blocks(file, text = File.read(file))
    # Comments are blanked, not removed, so offsets in `code` are offsets in `text`.
    code = text.gsub(%r{/\*.*?\*/}m) { |c| c.gsub(/[^\n]/, ' ') }.gsub(%r{^[ \t]*//.*$}) { |c| ' ' * c.length }
    starts = code.enum_for(:scan, TEST_START).map { Regexp.last_match.begin(0) }
    starts.each_with_index.map do |from, index|
      body = call_text(code, from) || code[from...(starts[index + 1] || code.length)]
      title = body[TEST_START, 2].to_s
      Block.new(file: file, title: title, cases: body.scan(CASE_TAG).map { |_, id| id },
                expects: body.scan(EXPECT_CALL).size, body: body, from: from, to: starts[index + 1] || code.length)
    end
  end

  # The text of the `test(...)` call starting at `from`: up to its closing
  # paren, so a hook or describe block after the test is never part of it.
  # String and template literals are skipped so a paren inside one cannot end
  # the call early. nil when the parens never balance.
  def call_text(code, from)
    depth = 0
    quote = nil
    index = code.index('(', from)
    while index < code.length
      char = code[index]
      if quote
        index += 1 if char == '\\'
        quote = nil if char == quote
      elsif [ "'", '"', '`' ].include?(char) then quote = char
      elsif char == '(' then depth += 1
      elsif char == ')'
        depth -= 1
        return code[from..index] if depth.zero?
      end
      index += 1
    end
    nil
  end

  # The map check: every manifest case appears on exactly one test; no test
  # carries two cases; no annotation names an unknown case; every spec asserts
  # at least as much as its case.
  def check_specs(manifest, files)
    blocks = files.flat_map { |file| spec_blocks(file) }
    known = manifest['cases'].to_h { |entry| [ entry['case_key'], entry ] }
    problems = []
    mapped = {}
    blocks.each do |block|
      problems << "test '#{block.title}' (#{block.file}) carries #{block.cases.size} cf-case annotations; one is required" if block.cases.size > 1
      block.cases.each do |key|
        problems << "annotation #{key} (#{block.file}) names no manifest case" unless known.key?(key)
        (mapped[key] ||= []) << block
      end
    end
    cases = manifest['cases'].map { |entry| case_check(entry, mapped[entry['case_key']].to_a, problems) }
    { 'ok' => problems.empty?, 'problems' => problems, 'cases' => cases }
  end

  def case_check(entry, found, problems)
    key = entry['case_key']
    problems << "case #{key} has no spec test" if found.empty?
    problems << "case #{key} maps to #{found.size} spec tests; exactly one is required" if found.size > 1
    block = found.first
    floor = block && block.expects >= entry['expects']
    problems << "case #{key} spec asserts #{block.expects} time(s), fewer than the case's #{entry['expects']} expect step(s)" if block && !floor
    { 'case_key' => key, 'mapped' => found.size == 1 && block.cases.size == 1, 'title' => block&.title, 'file' => block&.file,
      'expects_spec' => block&.expects, 'expects_case' => entry['expects'], 'assertions_ok' => floor == true }
  end

  # --- normalized results -------------------------------------------------------

  # Every runner's result set, reduced to `{ key => status }` plus the facts the
  # harness must attest: the app revision both runners ran against, and that
  # data was reset before this runner.
  def results_doc(runner:, revision:, reset:, results:)
    { 'runner' => runner, 'revision' => revision.to_s, 'reset' => reset == true, 'results' => results }
  end

  def yaml_status(raw)
    case raw.to_s
    when 'pass' then 'pass'
    when 'fail' then 'fail'
    when 'skipped' then 'skipped'
    else 'incomplete'
    end
  end

  def yaml_results(jsonl_path)
    File.readlines(jsonl_path).filter_map do |line|
      record = JSON.parse(line)
      suite, id = record['key'].to_s.split('/', 2)
      [ "#{suite}##{id}", yaml_status(record['status']) ] unless id.nil?
    end.to_h
  end

  # Walks a Playwright JSON report. A test's cf-case annotation names its case.
  # `expected` and `flaky` are a pass, `unexpected` a fail, `skipped` (also
  # fixme) stays skipped, and an interrupted or never-run test is incomplete.
  # The same case on two tests is `duplicate`, which is never proven.
  def pw_results(report)
    out = {}
    walk_specs(report['suites']) do |spec|
      Array(spec['tests']).each do |test|
        Array(test['annotations']).select { |note| note['type'] == CASE_ANNOTATION }.each do |note|
          key = note['description'].to_s
          out[key] = out.key?(key) ? 'duplicate' : pw_status(test)
        end
      end
    end
    out
  end

  def walk_specs(suites, &block)
    Array(suites).each do |suite|
      Array(suite['specs']).each(&block)
      walk_specs(suite['suites'], &block)
    end
  end

  def pw_status(test)
    return 'incomplete' if Array(test['results']).any? { |attempt| attempt['status'] == 'interrupted' }

    case test['status']
    when 'expected', 'flaky' then 'pass'
    when 'unexpected' then 'fail'
    when 'skipped' then 'skipped'
    else 'incomplete'
    end
  end

  # --- parity -------------------------------------------------------------------

  Row = Struct.new(:key, :verdict, :why, :cells, keyword_init: true)

  # `docs` holds the four result docs keyed yaml_base, yaml_head, pw_base,
  # pw_head; `mutations` is { case_key => { 'yaml' => status, 'pw' => status } }.
  def parity(manifest, spec_check, docs, mutations)
    harness = harness_problems(docs)
    by_key = spec_check['cases'].to_h { |row| [ row['case_key'], row ] }
    rows = manifest['cases'].map { |entry| parity_row(entry['case_key'], by_key[entry['case_key']], docs, mutations) }
    extras = spec_check['problems'].grep(/names no manifest case/)
    migrated = harness.empty? && extras.empty? && spec_check['ok'] && rows.all? { |row| row.verdict == 'proven' }
    { 'migrated' => migrated, 'harness' => harness, 'extras' => extras, 'rows' => rows }
  end

  def harness_problems(docs)
    problems = docs.flat_map do |name, doc|
      [ ("#{name}: no app revision recorded" if doc['revision'].to_s.empty?),
        ("#{name}: data was not reset before this runner" unless doc['reset']) ]
    end.compact
    { %w[yaml_base pw_base] => 'base', %w[yaml_head pw_head] => 'head' }.each do |(a, b), side|
      problems << "#{side}: the two runners ran against different app revisions" unless docs[a]['revision'] == docs[b]['revision']
    end
    problems
  end

  def parity_row(key, spec, docs, mutations)
    cells = { 'yaml_base' => status_of(docs, 'yaml_base', key), 'yaml_head' => status_of(docs, 'yaml_head', key),
              'pw_base' => status_of(docs, 'pw_base', key), 'pw_head' => status_of(docs, 'pw_head', key) }
    mutation = mutations[key] || {}
    cells['mutation_yaml'] = mutation['yaml'] || 'not run'
    cells['mutation_pw'] = mutation['pw'] || 'not run'
    verdict, why = row_verdict(spec, cells)
    Row.new(key: key, verdict: verdict, why: why, cells: cells)
  end

  def status_of(docs, name, key) = docs[name]['results'][key] || 'missing'

  def row_verdict(spec, cells)
    return [ 'unmapped', 'no spec test maps to this case exactly once' ] unless spec && spec['mapped']
    return [ 'unproven', "spec asserts #{spec['expects_spec']} time(s), fewer than the case's #{spec['expects_case']}" ] unless spec['assertions_ok']

    run = cells.slice('yaml_base', 'yaml_head', 'pw_base', 'pw_head')
    open_cells = run.reject { |_, status| DEFINITIVE.include?(status) }
    return [ 'unproven', "not a definitive result: #{open_cells.map { |name, status| "#{name}=#{status}" }.join(', ')}" ] unless open_cells.empty?
    return [ 'mismatch', 'base verdicts differ' ] unless cells['yaml_base'] == cells['pw_base']
    return [ 'mismatch', 'head verdicts differ' ] unless cells['yaml_head'] == cells['pw_head']
    return [ 'unproven', 'a selector mutation did not fail both runners' ] unless cells.values_at('mutation_yaml', 'mutation_pw').all?('fail')

    [ 'proven', '' ]
  end

  def parity_markdown(result, base_rev:, head_rev:)
    lines = [ '# Migration parity', '',
              "Base revision: #{base_rev}. Head revision: #{head_rev}.", '',
              "Result: #{result['migrated'] ? 'MIGRATED, every case proven' : 'NOT MIGRATED'}.", '' ]
    (result['harness'] + result['extras']).each { |problem| lines << "- harness: #{problem}" }
    lines += [ '', '| Case | YAML base | YAML head | PW base | PW head | Mutation YAML | Mutation PW | Verdict | Why |',
               '| --- | --- | --- | --- | --- | --- | --- | --- | --- |' ]
    result['rows'].each do |row|
      c = row.cells
      lines << "| #{row.key} | #{c['yaml_base']} | #{c['yaml_head']} | #{c['pw_base']} | #{c['pw_head']} | " \
               "#{c['mutation_yaml']} | #{c['mutation_pw']} | #{row.verdict} | #{row.why} |"
    end
    "#{lines.join("\n")}\n"
  end

  # --- mutation -----------------------------------------------------------------

  # Prefixing a selector with an absent ancestor makes it match nothing, so a
  # step that really used it must fail. Applied to a scratch copy only.
  def mutant(selector) = "#{MUTANT_PREFIX} :is(#{selector})"

  def mutate_yaml(file, case_id)
    raw = YAML.safe_load(File.read(file), aliases: true, permitted_classes: [ Date ])
    item = Array(raw['cases']).find { |entry| entry['id'].to_s == case_id }
    raise Error, "no case #{case_id} in #{file}" unless item

    Array(item['steps']).each do |step|
      verb = verb_of(step)
      next if verb.nil? || NON_SELECTOR_VERBS.include?(verb)

      value = step[verb]
      if value.is_a?(String)
        step[verb] = mutant(value)
        return [ YAML.dump(raw), value ]
      elsif value.is_a?(Hash) && value['selector'].is_a?(String)
        original = value['selector']
        value['selector'] = mutant(original)
        return [ YAML.dump(raw), original ]
      end
    end
    [ nil, nil ]
  end

  def mutate_spec(file, case_key)
    text = File.read(file)
    block = spec_blocks(file, text).find { |item| item.cases == [ case_key ] }
    raise Error, "no test annotated #{case_key} in #{file}" unless block

    # Located by the block's own position, so two tests with one title in
    # different describes are told apart.
    region_from = block.from
    region_to = block.to
    region = text[region_from...region_to]
    found = region.match(SELECTOR_CALL)
    return [ nil, nil ] unless found

    quote = found[2]
    original = found[3]
    replaced = region.sub(SELECTOR_CALL) { "#{found[1]}#{quote}#{mutant(original)}#{quote}" }
    [ text[0...region_from] + replaced + text[region_to..], original ]
  end

  # --- overlay ------------------------------------------------------------------

  # Copies the generated files into a worktree. It never changes an existing
  # file that differs, so application code is untouched by construction.
  def overlay(from, to, paths)
    copied = []
    paths.each do |rel|
      raise Error, "overlay path must be repo-relative: #{rel}" if rel.start_with?('/') || rel.split('/').include?('..')

      source = File.join(from, rel)
      files = File.directory?(source) ? Dir.glob(File.join(source, '**', '*'), File::FNM_DOTMATCH).select { |f| File.file?(f) } : [ source ]
      raise Error, "overlay source missing: #{rel}" if files.empty? || !files.all? { |f| File.file?(f) }

      files.each { |file| copied << copy_one(from, to, file) }
    end
    copied
  end

  def copy_one(from, to, file)
    rel = file.delete_prefix("#{from}/")
    target = File.join(to, rel)
    if File.file?(target) && File.read(target) != File.read(file)
      raise Error, "refusing to overwrite #{rel}: it exists in the worktree and differs (overlay never changes application files)"
    end
    FileUtils.mkdir_p(File.dirname(target))
    FileUtils.cp(file, target)
    rel
  end

  # --- migration manifest (the release N+1 gate) ---------------------------------

  # Shape and status problems with config/testcases_migration.yml. Empty means
  # every consumer is migrated with evidence, or waived with a receipt.
  def manifest_problems(doc)
    return [ 'testcases_migration.yml is not a mapping' ] unless doc.is_a?(Hash)

    problems = []
    removal = doc['removal_version'].to_s
    problems << "removal_version #{removal.inspect} is not a x.y.z version" unless removal.match?(/\A\d+\.\d+\.\d+\z/)
    consumers = doc['consumers'].is_a?(Hash) ? doc['consumers'] : {}
    (CONSUMERS - consumers.keys).each { |name| problems << "#{name}: missing entry" }
    (consumers.keys - CONSUMERS).each { |name| problems << "#{name}: unknown consumer" }
    consumers.slice(*CONSUMERS).each { |name, entry| problems.concat(consumer_problems(name, entry)) }
    problems
  end

  def consumer_problems(name, entry)
    return [ "#{name}: entry is not a mapping" ] unless entry.is_a?(Hash)

    status = entry['status'].to_s
    case status
    when 'migrated'
      %w[pr evidence].filter_map { |field| "#{name}: migrated needs #{field}" if entry[field].to_s.strip.empty? }
    when 'waived'
      entry['waiver'].to_s.strip.empty? ? [ "#{name}: waived needs a waiver receipt id" ] : []
    when 'pending' then [ "#{name}: still pending" ]
    else [ "#{name}: status #{status.inspect} is not one of #{CONSUMER_STATUSES.join(', ')}" ]
    end
  end

  # --- CLI ----------------------------------------------------------------------

  USAGE = <<~TEXT
    usage: change_testcases_migrate.rb <command> [options]
      manifest --config CHANGE.md [--out FILE]
      check-specs --manifest FILE --spec FILE... [--out FILE]
      yaml-results --jsonl FILE --revision SHA [--reset] --out FILE
      pw-results --report FILE --revision SHA [--reset] --out FILE
      overlay --from DIR --to DIR --path REL...
      mutate --kind yaml|spec --file FILE --case ID --out FILE
      record-mutation --runner yaml|pw --results FILE --case KEY --into FILE
      parity --manifest FILE --spec-check FILE --yaml-base F --yaml-head F --pw-base F --pw-head F [--mutations F] --out DIR
      manifest-check [--file FILE]
  TEXT

  def run(argv, out: $stdout, err: $stderr)
    command = argv.first
    opts = parse(argv.drop(1))
    case command
    when 'manifest' then cmd_manifest(opts, out)
    when 'check-specs' then cmd_check_specs(opts, out)
    when 'yaml-results' then cmd_results(opts, out) { yaml_results(opts[:jsonl]) }
    when 'pw-results' then cmd_results(opts, out) { pw_results(JSON.parse(File.read(opts[:report]))) }
    when 'overlay' then cmd_overlay(opts, out)
    when 'mutate' then cmd_mutate(opts, out)
    when 'record-mutation' then cmd_record_mutation(opts, out)
    when 'parity' then cmd_parity(opts, out)
    when 'manifest-check' then cmd_manifest_check(opts, out, err)
    else
      err.puts(USAGE)
      2
    end
  rescue Error, ChangeConfig::ConfigError, Errno::ENOENT, JSON::ParserError, OptionParser::ParseError => e
    err.puts("change_testcases_migrate: #{e.message}")
    2
  end

  def parse(args)
    opts = { spec: [], path: [] }
    OptionParser.new do |o|
      %i[config out manifest jsonl report revision from to kind file case runner results into spec-check
         yaml-base yaml-head pw-base pw-head mutations].each do |name|
        o.on("--#{name} VALUE") { |value| opts[name.to_s.tr('-', '_').to_sym] = value }
      end
      o.on('--spec VALUE') { |value| opts[:spec] << value }
      o.on('--path VALUE') { |value| opts[:path] << value }
      o.on('--reset') { opts[:reset] = true }
    end.parse!(args)
    opts
  end

  def need(opts, *names)
    missing = names.reject { |name| opts[name].to_s != '' && opts[name] }
    raise Error, "missing #{missing.map { |name| "--#{name.to_s.tr('_', '-')}" }.join(', ')}" unless missing.empty?
  end

  def emit(opts, out, doc)
    text = JSON.pretty_generate(doc)
    if opts[:out]
      FileUtils.mkdir_p(File.dirname(File.expand_path(opts[:out])))
      File.write(opts[:out], "#{text}\n")
    else
      out.puts(text)
    end
  end

  def cmd_manifest(opts, out)
    need(opts, :config)
    config = ChangeConfig.load(opts[:config])
    lane = config.lane('testcases')
    set = ChangeSuiteSet.load(lane['suites'], lane.dir)
    emit(opts, out, manifest(set, lane))
    set.errors.empty? ? 0 : 1
  end

  def cmd_check_specs(opts, out)
    need(opts, :manifest)
    raise Error, 'missing --spec' if opts[:spec].empty?

    result = check_specs(JSON.parse(File.read(opts[:manifest])), opts[:spec])
    emit(opts, out, result)
    result['ok'] ? 0 : 1
  end

  def cmd_results(opts, out)
    need(opts, :revision, :out)
    emit(opts, out, results_doc(runner: opts[:runner].to_s, revision: opts[:revision], reset: opts[:reset], results: yield))
    0
  end

  def cmd_overlay(opts, out)
    need(opts, :from, :to)
    raise Error, 'missing --path' if opts[:path].empty?

    out.puts(JSON.pretty_generate(overlay(opts[:from], opts[:to], opts[:path])))
    0
  end

  def cmd_mutate(opts, out)
    need(opts, :kind, :file, :case, :out)
    raise Error, '--out must not be the file itself' if File.expand_path(opts[:out]) == File.expand_path(opts[:file])

    text, selector = opts[:kind] == 'yaml' ? mutate_yaml(opts[:file], opts[:case]) : mutate_spec(opts[:file], opts[:case])
    FileUtils.mkdir_p(File.dirname(File.expand_path(opts[:out])))
    File.write(opts[:out], text) if text
    out.puts(JSON.generate('mutated' => !text.nil?, 'selector' => selector, 'file' => opts[:out]))
    text ? 0 : 1
  end

  def cmd_record_mutation(opts, out)
    need(opts, :runner, :results, :case, :into)
    raise Error, '--runner is yaml or pw' unless %w[yaml pw].include?(opts[:runner])

    record = File.file?(opts[:into]) ? JSON.parse(File.read(opts[:into])) : {}
    status = JSON.parse(File.read(opts[:results])).dig('results', opts[:case]) || 'missing'
    (record[opts[:case]] ||= {})[opts[:runner]] = status
    File.write(opts[:into], "#{JSON.pretty_generate(record)}\n")
    out.puts("#{opts[:case]} #{opts[:runner]} #{status}")
    0
  end

  def cmd_parity(opts, out)
    need(opts, :manifest, :spec_check, :yaml_base, :yaml_head, :pw_base, :pw_head, :out)
    docs = { 'yaml_base' => opts[:yaml_base], 'yaml_head' => opts[:yaml_head],
             'pw_base' => opts[:pw_base], 'pw_head' => opts[:pw_head] }.transform_values { |path| JSON.parse(File.read(path)) }
    mutations = opts[:mutations] && File.file?(opts[:mutations]) ? JSON.parse(File.read(opts[:mutations])) : {}
    result = parity(JSON.parse(File.read(opts[:manifest])), JSON.parse(File.read(opts[:spec_check])), docs, mutations)
    FileUtils.mkdir_p(opts[:out])
    markdown = parity_markdown(result, base_rev: docs['yaml_base']['revision'], head_rev: docs['yaml_head']['revision'])
    File.write(File.join(opts[:out], 'migration-parity.md'), markdown)
    out.puts(markdown)
    result['migrated'] ? 0 : 1
  end

  def cmd_manifest_check(opts, out, err)
    doc = YAML.safe_load(File.read(opts[:file] || MIGRATION_MANIFEST))
    problems = manifest_problems(doc)
    if problems.empty?
      out.puts('testcases migration manifest: every consumer is migrated or waived')
      return 0
    end
    problems.each { |problem| err.puts(problem) }
    1
  end
end

exit(ChangeTestcasesMigrate.run(ARGV)) if $PROGRAM_NAME == __FILE__
