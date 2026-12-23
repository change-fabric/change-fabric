#!/usr/bin/env ruby
# frozen_string_literal: true

require 'open3'
require 'shellwords'
require 'securerandom'
require 'pathname'
require 'yaml'
require 'json'
require_relative 'change_process'
require_relative 'changed_tests'
require_relative 'change_config'
require_relative 'change_env'
require_relative 'change_trust'
require_relative 'change_frontmatter'
require_relative 'plan_check'
require_relative 'skill_registry'

# Stage 1 of the two-stage review gate: deterministic checks that run before any
# model. The repo's own linters and tests, the glyph check and the existing
# greps. Each check ends in one of five states:
#
#   passed          ran, exit 0                                   no block
#   failed          ran, non-zero, findings with file:line        blocks
#   unavailable     required here but tool or config is missing   blocks
#   not_applicable  detector finds no stack source or manifest    no block
#   timed_out       exceeded its timeout                          blocks
#
# Detectors key off the stack (source files and manifests), never off whether
# the enforcer is installed: a present stack with a missing enforcer is
# `unavailable`, which blocks, so a rule never silently stops being enforced.
# A JS linter the repo never configured (ESLint or oxlint) is not_applicable.
# Test and lint commands come from the CHANGE.md command lane first; without
# one, the matching manifest decides (`bundle exec rake test`, `pnpm test`,
# `npm test`).
module ReviewStage1
  STATUSES = %w[passed failed unavailable not_applicable timed_out].freeze
  BLOCKING = %w[failed unavailable timed_out].freeze
  # Constant until the unified loop caps land (config/loop_caps.yml). A lane
  # entry's timeout_seconds overrides it, but a repo that declares boot.up
  # skips the lane here and runs its manifest suite under this default, so it
  # must fit a full suite: this repo's measured 947s on the mini, so 1800s
  # leaves about 1.9x headroom.
  DEFAULT_TIMEOUT = 1800
  # The review gate hook's 9600 s (install.rb), less a margin for the lint checks.
  HOOK_BUDGET = 9300
  MAX_FINDINGS = 20
  SKIP_DIRS = %w[node_modules vendor tmp dist build coverage log fixtures].freeze
  JS_EXTENSIONS = %w[js mjs cjs jsx].freeze
  SOURCE_EXTENSIONS = %w[js mjs cjs jsx ts tsx mts vue svelte html].freeze
  WORKFLOW_FILE = %r{\A\.github/workflows/[^/]+\.ya?ml\z}
  ACTIONLINT_IMAGE = 'rhysd/actionlint:1.7.7'
  ZIZMOR_IMAGE = 'ghcr.io/zizmorcore/zizmor:1.5.2'
  # Warnings block too: a rule accepted as an enforcer at warn level must fail the run.
  ESLINT = 'npx --no-install eslint . --max-warnings 0'
  TS_EXTENSIONS = %w[ts tsx mts cts].freeze
  NPM_PLACEHOLDER_TEST = /no test specified/
  RUBOCOP = 'bundle exec rubocop --format emacs'

  Result = Struct.new(:id, :status, :detail, :command, :findings, keyword_init: true) do
    def blocking? = BLOCKING.include?(status)
  end

  Report = Struct.new(:results) do
    def blocking = results.select(&:blocking?)
    def blocking? = !blocking.empty?

    def to_text
      lines = [ "[cf review] Stage 1 blocked the push: #{blocking.size} of #{results.size} check(s). " \
                'Fix these before the model review runs.' ]
      blocking.each { |result| lines.concat(result_lines(result)) }
      lines.join("\n")
    end

    private

    def result_lines(result)
      head = "- #{result.status} #{result.id}"
      head += " (#{result.command})" if result.command
      [ head, "    #{result.detail}", *Array(result.findings).map { |finding| "    #{finding}" } ]
    end
  end

  # The repo under review: file lookups pruned the way SkillRegistry prunes.
  class Repo
    attr_reader :root

    def initialize(root)
      @root = root
    end

    def file?(rel) = File.file?(File.join(root, rel))
    def read(rel) = file?(rel) ? File.read(File.join(root, rel)) : ''
    def glob(pattern) = Dir.glob(File.join(root, pattern)).map { |path| path.delete_prefix("#{root}/") }

    def deps
      # Fixture, vendored and build-output manifests are not the repo's own stack.
      @deps ||= SkillRegistry.manifests(root).reject { |path| own_manifest?(path) == false }
                             .filter_map { |path| SkillRegistry.dep_keys(path) }.flatten.uniq
    end

    def dep?(name) = deps.include?(name)

    # The compiler through whatever install the repo uses: Yarn Plug'n'Play,
    # a node_modules shim, or a declared dependency. A declared compiler that
    # is not installed reports the row not_applicable (see Run#tool_missing?).
    def tsc_command
      return 'yarn tsc --noEmit' if file?('.pnp.cjs')
      return 'npx --no-install tsc --noEmit' if file?('node_modules/.bin/tsc') || dep?('typescript')

      nil
    end

    def own_manifest?(path) = (path.delete_prefix("#{root}/").split('/') & SKIP_DIRS).empty?

    # Every file under root with one of the extensions, dot dirs and
    # dependency dirs pruned. Capped so a huge tree cannot stall a hook.
    def sources(extensions, limit: 20_000)
      found = []
      walk(root, extensions, found, limit)
      found
    end

    def eslint_config
      @eslint_config ||= begin
        files = glob('eslint.config.*') + glob('.eslintrc*')
        text = files.map { |rel| read(rel) }.join("\n")
        text + eslint_in_package
      end
    end

    # The JavaScript linter the repo configured: ESLint by its config, oxlint
    # by .oxlintrc.json, its dependency or its lint script. nil when none is
    # configured, so the lint rows are not_applicable rather than blocking.
    def js_linter
      return :eslint unless eslint_config.strip.empty?
      return :oxlint if file?('.oxlintrc.json') || dep?('oxlint') || package_scripts['lint'].to_s.include?('oxlint')

      nil
    end

    # oxlint runs through the repo's own lint script when it has one. A script
    # that is a single oxlint call with no warning budget gets --deny-warnings,
    # so warnings block here as they do for ESLint and the direct fallback.
    def js_lint_command
      return ESLINT if js_linter == :eslint

      script = package_scripts['lint'].to_s.strip
      return 'npx --no-install oxlint . --deny-warnings' if script.empty?

      runner = file?('pnpm-lock.yaml') ? 'pnpm' : (file?('yarn.lock') ? 'yarn' : 'npm')
      "#{runner} run lint#{warning_budget_args(runner, script)}"
    end

    def warning_budget_args(runner, script)
      return '' unless script.match?(/\Aoxlint\b[^&|;]*\z/)
      return '' if script.match?(/--deny-warnings|--max-warnings/)

      runner == 'npm' ? ' -- --deny-warnings' : ' --deny-warnings'
    end

    # Whether the repo has opted into a tool: its config file exists. A repo
    # that never configured a tool is not denied for it.
    def adopted?(tool)
      case tool
      when :eslint then js_linter == :eslint
      when :js_lint then !js_linter.nil?
      when :rubocop then file?('.rubocop.yml') || %w[Gemfile Gemfile.lock].any? { |rel| read(rel).match?(/\brubocop\b/) }
      else true
      end
    end

    # HEAD's tree hash, nil outside git or on an unborn branch.
    def git_tree
      out, status = Open3.capture2e('git', '-C', root, 'rev-parse', 'HEAD^{tree}')
      status.success? ? out.strip : nil
    rescue SystemCallError
      nil
    end

    def git_head
      out, status = Open3.capture2e('git', '-C', root, 'rev-parse', 'HEAD')
      status.success? ? out.strip : 'HEAD'
    rescue SystemCallError
      'HEAD'
    end

    def rails? = file?('config/application.rb') || read('Gemfile.lock').match?(/^\s+rails \(/)

    private

    def package_scripts
      scripts = JSON.parse(read('package.json'))['scripts']
      scripts.is_a?(Hash) ? scripts : {}
    rescue JSON::ParserError, TypeError
      {}
    end

    def eslint_in_package
      pkg = JSON.parse(read('package.json'))
      pkg.is_a?(Hash) && pkg['eslintConfig'] ? JSON.generate(pkg['eslintConfig']) : ''
    rescue JSON::ParserError
      ''
    end

    def walk(dir, extensions, found, limit)
      Dir.children(dir).sort.each do |name|
        break if found.size >= limit

        path = File.join(dir, name)
        next if name.start_with?('.') || SKIP_DIRS.include?(name) || File.symlink?(path)

        if File.directory?(path)
          walk(path, extensions, found, limit)
        elsif extensions.include?(File.extname(name).delete_prefix('.').downcase)
          found << path.delete_prefix("#{root}/")
        end
      end
    rescue SystemCallError
      nil
    end
  end

  # Resolves compilerOptions.strict through a tsconfig `extends` chain: relative
  # files and packages under node_modules, an array of bases (later wins).
  # Returns [value, error]; error names what could not be resolved.
  module TsConfig
    MAX_DEPTH = 10
    module_function

    def strict(repo, rel = 'tsconfig.json', seen = [])
      return [ nil, "tsconfig extends chain is cyclic or deeper than #{MAX_DEPTH} at #{rel}" ] if seen.include?(rel) || seen.size > MAX_DEPTH

      data = parse(repo.read(rel))
      return [ nil, "#{rel} is not readable JSON" ] unless data.is_a?(Hash)

      own = data.dig('compilerOptions', 'strict') if data['compilerOptions'].is_a?(Hash)
      return [ own, nil ] unless own.nil?

      inherit(repo, rel, Array(data['extends']), seen)
    end

    def inherit(repo, rel, bases, seen)
      value = nil
      bases.each do |ref|
        path = locate(repo, rel, ref.to_s)
        return [ nil, "cannot resolve tsconfig extends #{ref.inspect} from #{rel} (install dependencies)" ] unless path

        found, error = strict(repo, path, seen + [ rel ])
        return [ nil, error ] if error

        value = found unless found.nil?
      end
      [ value, nil ]
    end

    def parse(text)
      plain = text.gsub(%r{("(?:\\.|[^"\\])*")|//[^\n]*|/\*.*?\*/}m) { Regexp.last_match(1) || '' }
      JSON.parse(plain.gsub(/,(\s*[}\]])/, '\1'))
    rescue JSON::ParserError
      nil
    end

    def locate(repo, rel, ref)
      here = File.dirname(rel)
      candidates = ref.start_with?('.') ? [ File.join(here, ref) ] : ancestors(here).map { |dir| File.join(dir, 'node_modules', ref) }
      candidates.flat_map { |base| [ base, "#{base}.json", File.join(base, 'tsconfig.json') ] }
                .map { |path| Pathname.new(path).cleanpath.to_s }
                .find { |path| !path.start_with?('..') && repo.file?(path) }
    end

    def ancestors(dir)
      dir == '.' ? [ '.' ] : [ dir ] + ancestors(File.dirname(dir))
    end
  end

  # One row of the migration table. `commands` run in order through the runner;
  # `native` replaces them with an in-process scan. `missing` returns the exact
  # config to add, or nil when the enforcer is in place.
  Check = Struct.new(:id, :detect, :missing, :commands, :native, :tool, keyword_init: true)

  # Runs one stage 1 pass over a repo root.
  class Run
    # runner: (command, root, timeout) -> ChangeProcess::Result. which: tool
    # lookup. files: changed paths for the glyph check, nil to ask git.
    # cache: a SuitePassCache-like module; the manifest's own suite is skipped
    # for a HEAD tree it holds a pass for, and recorded after a green run. nil (the
    # default, and what tests use) never reads or writes a marker.
    # lock: a SuiteLock-like module; every test command runs in a slot of the
    # machine's queue, and its timeout starts only once it has the slot.
    # nil (the default, and what tests use) takes no lock.
    def initialize(root, timeout: DEFAULT_TIMEOUT, runner: nil, files: nil, base: nil, cache: nil, lock: nil)
      @repo = Repo.new(File.realpath(root))
      @cache = cache
      @lock = lock
      @timeout = timeout
      @runner = runner || method(:spawn_command)
      @files = files
      @base = base
      @memo = {}
      @queued = 0
      @started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def call
      lint = Checks.all.map { |check| run_check(check) }
      Report.new(lint + [ run_tests ])
    end

    private

    def run_check(check)
      return result(check.id, 'not_applicable', 'no matching stack source or manifest') unless check.detect.call(@repo)

      if check.tool && !@repo.adopted?(check.tool)
        return result(check.id, 'not_applicable', "#{check.tool} is not adopted here (no config, no dependency)")
      end

      gap = check.missing&.call(@repo, method(:capture))
      return result(check.id, 'unavailable', "missing enforcer: #{gap}") if gap
      return native(check) if check.native

      commands = check.commands.respond_to?(:call) ? check.commands.call(@repo, changed) : check.commands
      return result(check.id, 'not_applicable', 'nothing this push changed for it, or no tool configured to run here') if commands.empty?

      run_commands(check.id, commands, @timeout)
    end

    def native(check)
      findings = check.native.call(@repo, changed: changed)
      return result(check.id, 'passed', 'no findings') if findings.empty?

      result(check.id, 'failed', "#{findings.size} finding(s)", findings: findings.first(MAX_FINDINGS))
    end

    # A command whose tool is not installed is skipped; only when every
    # command was skipped is the row not_applicable.
    def run_commands(id, commands, timeout, env: nil, mask: nil)
      ran = commands.reject do |command|
        outcome = execute(command, timeout, env)
        return result(id, 'timed_out', "exceeded #{timeout}s", command: command) if outcome.timed_out
        next false if outcome.success?
        next true if tool_missing?(command, outcome)

        return result(id, 'failed', "exit #{outcome.exit_code}", command: command, findings: findings_of(mask ? mask.call(outcome.output) : outcome.output))
      end
      return result(id, 'not_applicable', 'tool not installed here', command: commands.join(' && ')) if ran.empty?

      result(id, 'passed', "ran #{ran.size} command(s)", command: ran.join(' && '))
    end

    # One command is run once per pass however many rows share it.
    # `env` is a lane entry's restricted environment; without it the runner
    # keeps its own default (the fixed lint and manifest commands).
    def execute(command, timeout, env = nil)
      @memo[[ command, timeout, env ]] ||= env ? @runner.call(command, @repo.root, timeout, env) : @runner.call(command, @repo.root, timeout)
    end

    def capture(command) = execute(command, @timeout)

    def run_tests
      commands, source = TestCommands.resolve(@repo, @timeout)
      if commands.empty?
        note = source.include?('info:') ? " (#{TestCommands::BOOT_SKIP_NOTE})" : ''
        return result('tests', 'not_applicable', "no command lane and no test script in a manifest#{note}")
      end

      skipped = []
      notes = []
      commands.each_with_index do |entry, index|
        @to_run = commands.drop(index)
        if entry[:missing]
          return result("tests:#{entry[:name]}", 'unavailable', "declared env not set: #{entry[:missing].join(', ')}", command: entry[:run])
        end

        outcome = run_suite(entry)
        # A skipped entry (tool not installed) lets the remaining entries run.
        next skipped << entry[:run] if outcome.status == 'not_applicable'
        return outcome unless outcome.status == 'passed'

        notes << outcome.detail
      end
      return result('tests', 'not_applicable', 'tool not installed here', command: skipped.join(' && ')) if skipped.size == commands.size

      result('tests', 'passed', "#{commands.size - skipped.size} command(s) from #{source}: #{notes.join('; ')}")
    end

    # Only the manifest's own rake suite consults the pass cache, keyed on the
    # pushed commit's tree (HEAD of the pushing checkout). A command lane entry
    # carries an env and may run anything under any name, so it always runs.
    def run_suite(entry)
      tree = @cache && manifest_rake?(entry) ? @repo.git_tree : nil
      return cached_pass(entry, tree) if tree && @cache.hit?(@repo.root, tree)
      return changed_tests(entry) if manifest_rake?(entry) && ChangedTests.ci_runs_suite?(@repo.root)
      return run_project_suite(entry) if @cache && !entry.key?(:env) && !manifest_rake?(entry)

      waited = 0
      outcome = locked(entry) do |wait|
        waited = wait
        # A suite ahead in the queue may have just passed this very tree.
        next cached_pass(entry, tree) if waited.positive? && tree && @cache.hit?(@repo.root, tree)

        run_entry(entry)
      end
      @cache.record(@repo.root, tree) if tree && outcome.status == 'passed'
      note_wait(outcome, waited)
    end

    # Another ecosystem's manifest suite (`npm test`). Pushing and then opening
    # the PR reaches this twice for one commit; the second reuses the pass.
    def run_project_suite(entry)
      tree = @repo.git_tree
      key = @cache.project_key(@repo.root, tree, entry[:run])
      return cached_pass(entry, tree) if key && @cache.project_hit?(key)

      waited = 0
      outcome = locked(entry) do |wait|
        waited = wait
        key = @cache.project_key(@repo.root, tree, entry[:run]) if waited.positive?
        next cached_pass(entry, tree) if waited.positive? && key && @cache.project_hit?(key)

        run_entry(entry)
      end
      @cache.record_project(key, @repo.root, tree, entry[:run]) if key && outcome.status == 'passed'
      note_wait(outcome, waited)
    end

    # An entry's environment was built before it had a slot; without the slot's
    # name a queue command inside it would wait for its own caller.
    def run_entry(entry)
      env = entry[:env]&.merge(ENV.to_h.slice(*ChangeEnv::QUEUE_NAMES))
      run_commands("tests:#{entry[:name]}", [ entry[:run] ], entry[:timeout], env: env, mask: entry[:mask])
    end

    def cached_pass(entry, tree) = result("tests:#{entry[:name]}", 'passed', "suite already passed for tree #{tree[0, 12]}")

    # CI runs the full suite on the pull request, so the push gate runs only
    # the test files the push touches: no suite lock, no 25 minute wait.
    def changed_tests(entry)
      id = "tests:#{entry[:name]}"
      files = ChangedTests.for_paths(@repo.root, changed.paths)
      return result(id, 'passed', 'no test file maps to the changed files; the full suite runs in CI') if files.empty?

      outcome = run_commands(id, [ ChangedTests.command(@repo.root, files) ], entry[:timeout])
      outcome.detail = "#{files.size} changed test file(s) passed; the full suite runs in CI" if outcome.status == 'passed'
      outcome
    end

    # The cache check above runs first, so a cached pass never waits. The block
    # gets the seconds spent waiting for the slot (the run timeout starts after
    # it). All waits of one pass share one limit, so several commands still fit
    # the hook's own time budget. A wait that runs out is its own blocking row
    # that says the tests never ran, not a failed suite.
    def locked(entry, &)
      @lock && queued?(entry) ? with_queue_slot(entry, &) : yield(0)
    end

    # A command lane entry can be anything. One that is not plainly a test run
    # (`bin/ci`) may queue its own suites, which a slot around it would hide.
    def queued?(entry) = suite_command?(entry[:run]) || !entry.key?(:env) || entry[:run].match?(/\b(?:npm|pnpm|yarn|bun|npx)\b/)

    # A hook that outlives its budget blocks nothing, so the wait leaves room
    # for every command still to run.
    def wait_limit(entry)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started
      to_run = (@to_run || [ entry ]).sum { |item| item[:timeout] }
      [ @lock.max_wait - @queued, HOOK_BUDGET - elapsed - to_run ].min.clamp(0..)
    end

    def with_queue_slot(entry)
      kind = suite_command?(entry[:run]) ? 'suite' : 'tests'
      queued = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @lock.with_slot(kind, root: @repo.root, max_wait: wait_limit(entry)) do
        waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - queued
        @queued += waited
        yield(waited.round)
      end
    rescue @lock::WaitExceeded => e
      result("tests:#{entry[:name]}", 'timed_out', "tests did not run: gave up waiting for the machine queue (#{e.message}). " \
                                                    'Push again once the queue clears.', command: entry[:run])
    end

    # A blocked run that first queued for the lock says so, so a slow or failed
    # suite is read against that wait rather than as a bare failure.
    def note_wait(outcome, waited)
      return outcome unless waited.positive? && outcome.blocking?

      outcome.detail += " (queued #{waited}s in the machine queue first; the run's own timeout started after that wait)"
      outcome
    end

    def suite_command?(run) = run.to_s.match?(/\brake test\b/)

    def manifest_rake?(entry) = entry[:run] == TestCommands::RAKE && !entry.key?(:env)

    # The command itself could not start: the shell's exit 127 for no such
    # executable, or npx --no-install with no package to run. Output phrases
    # count only for npx, so a failing test that prints them still fails.
    NPX_MISSING = /could not determine executable to run|npx canceled due to missing packages/

    def tool_missing?(command, outcome)
      outcome.exit_code == 127 || (command.start_with?('npx ') && outcome.output.to_s.match?(NPX_MISSING))
    end

    def changed
      @changed ||= Changed.new(@repo.root, files: @files, base: @base)
    end

    def findings_of(output)
      lines = output.to_s.lines.map(&:strip).reject(&:empty?)
      located = lines.grep(/\A[^\s:]+:\d+(?::\d+)?[: ]/)
      (located.empty? ? lines.last(10) : located).first(MAX_FINDINGS)
    end

    def result(id, status, detail, command: nil, findings: [])
      Result.new(id: id, status: status, detail: detail, command: command, findings: findings)
    end

    def spawn_command(command, root, timeout, env = ENV.to_h)
      ChangeProcess.run(command, env: env, chdir: root, timeout: timeout, grace: 2)
    end
  end

  # The test commands: the CHANGE.md command lane first, else a manifest.
  module TestCommands
    module_function

    def resolve(repo, timeout)
      return [ manifest_entries(repo, timeout), "manifest (#{BOOT_SKIP_NOTE})" ] if boot_up?(repo)

      lane = lane_entries(repo, timeout)
      return [ lane, 'CHANGE.md command lane' ] unless lane.empty?

      manifest = manifest_entries(repo, timeout)
      [ manifest, 'manifest' ]
    end

    RAKE = 'bundle exec rake test'
    BOOT_SKIP_NOTE = 'info: command lane skipped because boot.up is declared; lanes needing boot run in cf:change instead'

    # A hook never runs boot: a lane that needs provisioned services is left to
    # cf:change, and the manifest test command stands in.
    def boot_up?(repo)
      return false unless repo.file?('CHANGE.md')

      ChangeConfig.load(File.join(repo.root, 'CHANGE.md')).boot.up?
    rescue StandardError
      false
    end

    # Command lane entries run on the host, so they get the lane's own guards:
    # only an entry whose definition equals the base branch's (or one a human
    # cleared for this commit) runs, and it runs with the lane's restricted
    # environment. An untrusted or unverifiable entry is dropped, never run.
    def lane_entries(repo, timeout)
      return [] unless repo.file?('CHANGE.md')

      config = ChangeConfig.load(File.join(repo.root, 'CHANGE.md'))
      section = config.lane('command')
      return [] unless config.enabled_lanes.include?('command')

      trust = lane_trust(repo, config)
      file_values = env_file_values(repo, config)
      Array(section['commands']).select { |entry| entry.is_a?(Hash) && entry['run'] && entry['profiles'].nil? }
                                .select { |entry| trust.trusted?("command:#{entry['name']}") }
                                .map { |entry| lane_entry(entry, timeout, file_values, config) }
    rescue StandardError
      []
    end

    # A declared variable that is unset is reported, never dropped: the entry
    # carries `missing` and stage 1 turns it into an `unavailable` result.
    # boot.env_file values, which the lane resolves declared names from. A
    # missing file contributes nothing, so its names read as unset.
    def env_file_values(repo, config)
      config.boot.env_file_entries.each_with_object({}) do |entry, merged|
        path = File.expand_path(entry, repo.root)
        next unless File.file?(path)

        File.readlines(path, chomp: true).each do |line|
          key, value = line.strip.delete_prefix('export ').split('=', 2)
          merged[key.strip] = value.strip.gsub(/\A['"]|['"]\z/, '') if key && value && !key.start_with?('#')
        end
      end
    end

    # The reserved variables the real lane supplies, so scripts that read them run.
    def run_env(config)
      { 'CF_CHANGE_RUN_ID' => "stage1-#{SecureRandom.hex(4)}", 'CF_CHANGE_TARGET_URL' => config.boot.target_url,
        'CF_CHANGE_HEALTH_URL' => config.boot.health_url }
    end

    def lane_entry(entry, timeout, file_values, config)
      base = { name: entry['name'].to_s, run: entry['run'], timeout: entry['timeout_seconds'] || timeout }
      resolved = ChangeEnv.build(declared: Array(entry['env']), env_file_values: file_values, extra: run_env(config))
      base.merge(env: resolved.env, mask: resolved.masker)
    rescue ChangeEnv::MissingVariables => e
      base.merge(missing: e.names)
    end

    def lane_trust(repo, config)
      ChangeTrust.evaluate(root: repo.root, head_sha: repo.git_head, fetch: false,
                           head_definitions: ChangeTrust.step_definitions(config))
    end

    def manifest_entries(repo, timeout)
      entries = []
      entries << entry('rake', RAKE, timeout) if repo.file?('Gemfile') && rake_test?(repo)
      entries << entry('npm', js_runner(repo), timeout) if js_test_script?(repo)
      entries
    end

    def entry(name, run, timeout) = { name: name, run: run, timeout: timeout }
    def rake_test?(repo) = repo.file?('Rakefile') && repo.read('Rakefile').match?(%r{Rake::TestTask|task\s*\(?\s*:test\b|load_tasks|rails/test})
    def js_runner(repo) = repo.file?('pnpm-lock.yaml') ? 'pnpm test' : (repo.file?('yarn.lock') ? 'yarn test' : 'npm test')

    def js_test_script?(repo)
      scripts = JSON.parse(repo.read('package.json'))['scripts']
      scripts.is_a?(Hash) && scripts['test'].to_s.strip != '' && !scripts['test'].to_s.match?(NPM_PLACEHOLDER_TEST)
    rescue JSON::ParserError, TypeError
      false
    end
  end

  # The changed files and added lines for the glyph check. Added lines only, so
  # a glyph already in a touched file does not block; outside git, every file.
  class Changed
    def initialize(root, files: nil, base: nil)
      @root = File.realpath(root)
      @files = files
      @base = base
    end

    # Changed paths that still exist: the given files, else the diff against
    # the merge base plus untracked files; outside git, every file.
    def paths
      @paths ||= begin
        rels = @files || (git? ? diff_names : all_files)
        rels.uniq.select { |rel| File.file?(File.join(@root, rel)) }
      end
    end

    # [[path, line_number, text]] for each added line.
    def added_lines
      return files_lines(@files) if @files
      return files_lines(all_files) unless git?

      diff_lines
    end

    private

    # Only a root that is itself a work tree top-level counts: a directory
    # nested inside another repo is scanned as plain files.
    def git?
      top = git('rev-parse', '--show-toplevel')&.strip
      !top.nil? && File.realpath(top) == @root
    end

    def base
      @base ||= %w[origin/main origin/master main master].find { |ref| git('rev-parse', '--verify', '--quiet', ref) }
      @base && git('merge-base', @base, 'HEAD')&.strip
    end

    def diff_lines
      out = base ? git('diff', '-U0', '--no-color', base) : git('diff', '-U0', '--no-color', 'HEAD')
      lines = parse_diff(out.to_s.scrub)
      lines + untracked.flat_map { |rel| files_lines([ rel ]) }
    end

    def diff_names
      out = base ? git('diff', '--name-only', base) : git('diff', '--name-only', 'HEAD')
      out.to_s.split("\n") + untracked
    end

    def untracked = git('ls-files', '--others', '--exclude-standard').to_s.split("\n")

    def parse_diff(text)
      path = nil
      number = 0
      text.each_line.with_object([]) do |line, found|
        if line.start_with?('+++ ')
          path = line.chomp.delete_prefix('+++ ').delete_prefix('b/')
          path = nil if path == '/dev/null'
        elsif (match = line.match(/\A@@ -\S+ \+(\d+)/))
          number = match[1].to_i
        elsif line.start_with?('+') && path
          found << [ path, number, line[1..].chomp ]
          number += 1
        end
      end
    end

    def all_files
      Dir.glob('**/*', File::FNM_DOTMATCH, base: @root).select do |rel|
        File.file?(File.join(@root, rel)) && !rel.start_with?('.git/') && !rel.split('/').include?('node_modules')
      end
    end

    def files_lines(rels)
      rels.flat_map do |rel|
        path = File.join(@root, rel)
        next [] unless File.file?(path) && File.size(path) < 1_000_000

        text = File.read(path)
        next [] if text.include?("\0")

        text.force_encoding(Encoding::UTF_8).scrub.each_line.with_index(1).map { |line, number| [ rel, number, line.chomp ] }
      end
    end

    def git(*args)
      out, status = Open3.capture2e('git', '-C', @root, *args)
      status.success? ? out : nil
    rescue StandardError
      nil
    end
  end

  # The migration table. Each row names its old rule; deleting a rubric waits
  # for its row to exist here.
  module Checks
    module_function

    def all
      [ typescript, javascript, react, rails, ruby, github_actions, js_testing, vite_secret, glyph ]
    end

    # Judged on ESLint's effective rule settings for a real source file, so a
    # rule switched off is not mistaken for one that is on. Without a source file
    # or a readable `--print-config`, the rule name appearing in the config is
    # the fallback.
    def eslint_missing(*needles, hint:)
      lambda do |repo, capture|
        rules = effective_eslint_rules(repo, capture, JS_EXTENSIONS)
        absent = needles.reject { |needle| eslint_rule_on?(repo, rules, needle) }
        absent.empty? ? nil : "eslint config lacks #{absent.join(', ')}; #{hint}"
      end
    end

    def eslint_rule_on?(repo, rules, name)
      return repo.eslint_config.include?(name) if rules.nil?

      eslint_on?(rules[name])
    end

    def eslint_on?(setting)
      severity = setting.is_a?(Array) ? setting.first : setting
      [ 1, 2, 'warn', 'error' ].include?(severity)
    end

    SAMPLE_FILES = 5
    NON_APP_SOURCE = %r{(?:\.config\.|\.test\.|\.spec\.|(?:\A|/)(?:tests?|spec|scripts?)/|\A[^/]+\z)}

    # Effective rules merged across a few application sources (config files,
    # tests and root-level scripts are sampled last), so a config scoped to
    # application files is judged on the files it scopes. A rule counts if it
    # is on for any sampled file. nil when nothing could be read.
    TEST_SOURCE = %r{(?:\.(?:test|spec)\.|(?:\A|/)(?:tests?|__tests__|spec)/)}

    def effective_eslint_rules(repo, capture, extensions, tests: false)
      files = repo.sources(extensions, limit: 500)
      return test_rules(files.grep(TEST_SOURCE), capture) if tests

      app, other = files.partition { |rel| !rel.match?(NON_APP_SOURCE) }
      sample = sampled(app, SAMPLE_FILES) + other.first(1)
      merged = sample.filter_map { |file| eslint_rules_for(capture, file) }.each_with_object({}) do |rules, all|
        rules.each { |name, setting| all[name] = setting if !all.key?(name) || eslint_on?(setting) }
      end
      merged.empty? ? nil : merged
    end

    # Test rules are scoped to test files, so those are the ones sampled.
    def test_rules(files, capture)
      merged = sampled(files, SAMPLE_FILES).filter_map { |file| eslint_rules_for(capture, file) }.each_with_object({}) do |rules, all|
        rules.each { |name, setting| all[name] = setting if !all.key?(name) || eslint_on?(setting) }
      end
      merged.empty? ? nil : merged
    end

    def sampled(files, count)
      return files if files.size <= count

      step = files.size / count.to_f
      Array.new(count) { |index| files[(index * step).floor] }.uniq
    end

    def eslint_rules_for(capture, file)
      shown = capture.call("npx --no-install eslint --print-config #{Shellwords.escape(file)}")
      return nil unless shown.success?

      rules = JSON.parse(shown.output[/\{.*\}/m].to_s)['rules']
      rules.is_a?(Hash) ? rules : nil
    rescue JSON::ParserError
      nil
    end

    # A lint row run by whichever linter the repo configured. The rule gaps are
    # ESLint rule names, so they are judged only where ESLint is the linter.
    def js_lint_check(id:, detect:, missing:)
      Check.new(id: id, tool: :js_lint, detect: detect,
                commands: ->(repo, _changed) { [ repo.js_lint_command ] },
                missing: ->(repo, capture) { repo.js_linter == :eslint ? missing.call(repo, capture) : nil })
    end

    TYPE_CHECKED_RULE = '@typescript-eslint/no-floating-promises'

    # tsc runs when it is installed; ESLint runs only where the repo adopted it.
    def typescript
      Check.new(id: 'typescript', detect: ->(repo) { repo.file?('tsconfig.json') },
                commands: lambda do |repo, _changed|
                  [ repo.tsc_command,
                    (repo.js_lint_command if repo.adopted?(:js_lint)) ].compact
                end,
                missing: lambda do |repo, capture|
                  strict, error = TsConfig.strict(repo)
                  next error if error
                  next 'tsconfig.json: set compilerOptions.strict to true (directly or through extends)' unless strict == true
                  next nil unless repo.adopted?(:eslint)

                  rules = effective_eslint_rules(repo, capture, TS_EXTENSIONS)
                  type_checked = rules ? eslint_rule_on?(repo, rules, TYPE_CHECKED_RULE) : repo.eslint_config.match?(/recommended-type-checked|recommendedTypeChecked/)
                  next nil if type_checked

                  'eslint config lacks typescript-eslint recommended-type-checked (tseslint.configs.recommendedTypeChecked)'
                end)
    end

    def javascript
      js_lint_check(id: 'javascript',
                    detect: ->(repo) { repo.file?('package.json') || !repo.sources(JS_EXTENSIONS, limit: 1).empty? },
                    missing: eslint_missing('no-var', 'eqeqeq', 'prefer-const', hint: 'enable the rules no-var, eqeqeq and prefer-const'))
    end

    def react
      js_lint_check(id: 'react', detect: ->(repo) { repo.dep?('react') },
                    missing: lambda do |repo, capture|
                  rules = effective_eslint_rules(repo, capture, %w[jsx tsx js ts])
                  if rules
                    hooks = %w[react-hooks/rules-of-hooks react-hooks/exhaustive-deps]
                    next nil if hooks.all? { |name| eslint_rule_on?(repo, rules, name) }
                  else
                    config = repo.eslint_config
                    next nil if config.include?('react-hooks') && (config.include?('exhaustive-deps') || config.match?(/recommended/))
                  end

                  'eslint config lacks eslint-plugin-react-hooks (rules-of-hooks and exhaustive-deps)'
                end)
    end

    def rails
      Check.new(id: 'rails', tool: :rubocop, commands: [ RUBOCOP ], detect: ->(repo) { repo.rails? },
                missing: cops_enabled(%w[Rails/FindBy], hint: 'require rubocop-rails in .rubocop.yml and keep its cops enabled'))
    end

    def ruby
      cops = %w[Metrics/ClassLength Metrics/MethodLength Metrics/ParameterLists]
      Check.new(id: 'ruby', tool: :rubocop, commands: [ RUBOCOP ], detect: ->(repo) { repo.file?('Gemfile') },
                missing: cops_enabled(cops, hint: 'enable these cops in .rubocop.yml (Enabled: true)'))
    end

    # Asks rubocop itself, so inherited and plugin config count.
    def cops_enabled(cops, hint:)
      lambda do |_repo, capture|
        shown = capture.call("bundle exec rubocop --show-cops #{cops.join(',')}")
        parsed = shown.success? ? YAML.safe_load(shown.output) : nil
        off = cops.reject { |cop| parsed.is_a?(Hash) && parsed.dig(cop, 'Enabled') == true }
        off.empty? ? nil : "#{off.join(', ')} not enabled; #{hint}"
      rescue Psych::Exception
        "rubocop --show-cops unreadable; #{hint}"
      end
    end

    def github_actions
      Check.new(id: 'github_actions', detect: ->(repo) { !(repo.glob('.github/workflows/*.yml') + repo.glob('.github/workflows/*.yaml')).empty? },
                missing: lambda do |_repo, _capture|
                  system('which docker > /dev/null 2>&1') ? nil : 'docker (actionlint and zizmor run as containers)'
                end,
                commands: lambda do |_repo, changed|
                  # Only the workflows this push touches: findings already on the
                  # base branch are not this push's to fix.
                  files = changed.paths.grep(WORKFLOW_FILE)
                  next [] if files.empty?

                  args = files.map { |rel| Shellwords.escape(rel) }.join(' ')
                  [ "docker run --rm -v \"$PWD\":/repo:ro -w /repo #{ACTIONLINT_IMAGE} -color=false #{args}",
                    "docker run --rm -v \"$PWD\":/repo:ro -w /repo #{ZIZMOR_IMAGE} --format plain #{args}" ]
                end)
    end

    TEST_PLUGINS = {
      'vitest' => %w[eslint-plugin-vitest @vitest/eslint-plugin],
      'jest' => %w[eslint-plugin-jest],
      'cypress' => %w[eslint-plugin-cypress]
    }.freeze

    # Judged on the rules ESLint enables for test files (`vitest/*`, `jest/*`,
    # `cypress/*`); the plugin name in the config is only the fallback when no
    # test file can be inspected.
    def js_testing
      js_lint_check(id: 'js_testing', detect: ->(repo) { TEST_PLUGINS.keys.any? { |dep| repo.dep?(dep) } },
                    missing: lambda do |repo, capture|
                  rules = effective_eslint_rules(repo, capture, SOURCE_EXTENSIONS, tests: true)
                  absent = TEST_PLUGINS.select do |dep, names|
                    next false unless repo.dep?(dep)

                    rules ? rules.none? { |name, setting| name.start_with?("#{dep}/") && eslint_on?(setting) } : names.none? { |name| repo.eslint_config.include?(name) }
                  end
                  absent.empty? ? nil : "eslint config lacks enabled #{absent.keys.join(', ')} test rules (#{absent.values.map(&:first).join(', ')}, recommended)"
                end)
    end

    VITE_SECRET = /VITE_(?!\w*(?:PUBLIC|PUBLISHABLE|ANON))\w*(SECRET|KEY|TOKEN)/

    def vite_secret
      Check.new(id: 'vite_secret', detect: ->(repo) { !repo.glob('vite.config.*').empty? },
                native: lambda do |repo, **|
                  repo.sources(SOURCE_EXTENSIONS).flat_map do |rel|
                    repo.read(rel).each_line.with_index(1).filter_map do |line, number|
                      "#{rel}:#{number}: #{line.strip[0, 120]} (VITE_ variables ship to the browser)" if line.match?(VITE_SECRET)
                    end
                  end
                end)
    end

    def glyph
      Check.new(id: 'glyph', detect: ->(_repo) { true },
                native: lambda do |_repo, changed:|
                  # The same escape hatch GlyphGuard honors for downstream product copy.
                  next [] if ENV['CF_ALLOW_GLYPH'] == '1'

                  changed.added_lines.filter_map do |path, number, text|
                    next if path.split('/').include?('fixtures') || !text.match?(PlanCheck::GLYPHS)

                    "#{path}:#{number}: slop glyph #{text[PlanCheck::GLYPHS].dump}"
                  end
                end)
    end
  end

  # Entry point used by the gate and tests.
  def self.run(root, **options) = Run.new(root, **options).call
end

if __FILE__ == $PROGRAM_NAME
  report = ReviewStage1.run(ARGV.fetch(0, Dir.pwd))
  puts(report.blocking? ? report.to_text : 'stage 1: all clear')
  exit(report.blocking? ? 1 : 0)
end
