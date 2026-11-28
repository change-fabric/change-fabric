#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'json'
require 'yaml'
require 'date'
require_relative 'change_suite_schema'
require_relative 'change_flow_compiler'

# One parsed test-case suite file, and the set of suites a `suites:` glob list
# resolves to.
#
# A suite is a sidecar YAML file living beside the code it tests (conventionally
# `<dir>/<name>.cf-testcases.yml`), referenced from CHANGE.md by glob. It is
# never inline in CHANGE.md: a flow's cases belong with that flow, they are
# reviewed by whoever owns it, and a repo with twenty flows would otherwise
# carry twenty flows' assertions in its governance file.
#
# Parsing is strict and fails by name. A suite that cannot be trusted is worse
# than no suite: a typo'd verb that parsed as "no assertion" would turn a
# regression check into a page load, and the lane would report a pass for a case
# that checked nothing.
class ChangeSuite
  Error = Class.new(StandardError)

  # YAML suites are deprecated. The release that deletes the loader, the suite
  # schema and the YAML compiler half; config/testcases_migration.yml records the
  # same value and a test keeps the two equal. This is the first deliberate
  # break of the promise that an older suite file always loads.
  REMOVAL_VERSION = '0.62.0'

  # The one-line warning doctor and the lane print for each suite file.
  def self.deprecation_message(path)
    "YAML suites are deprecated and removed in #{REMOVAL_VERSION}; run cf:testcases migrate (#{path})"
  end

  # Persona names a case may use without declaring them: `default` is the
  # lane's `auth:` block (no login when it has none), `anonymous` never logs in.
  BUILTIN_PERSONAS = %w[default anonymous].freeze

  # A case's time-boxed flake quarantine: why it is quarantined, and the day the
  # quarantine ends.
  #
  # Quarantine is never permanent, which is the whole reason the date is
  # required. A case that can be muted indefinitely is a case that gets muted and
  # forgotten, and a suite of those is a green gate that checks nothing. The
  # expiry is the forcing function: on `until_on` the shield lapses on its own
  # and the case gates again, with no second action needed from anybody.
  #
  # `until_on` is the day the quarantine ENDS, so it has already lapsed on that
  # date. Erring toward expiring sooner is the safe direction: the failure mode
  # of an early expiry is a red gate somebody looks at, and the failure mode of a
  # late one is a regression nobody sees.
  Quarantine = Struct.new(:reason, :until_on, keyword_init: true) do
    # How long before the expiry doctor starts saying so, in days. Long enough
    # that a person has a working week to either fix the case or make a
    # deliberate decision to re-quarantine it.
    WARN_WINDOW_DAYS = 7

    def expired?(today = Date.today) = until_on <= today

    # Not yet lapsed, but close enough that the debt is about to come due.
    def expiring_soon?(today = Date.today)
      !expired?(today) && (until_on - today).to_i <= WARN_WINDOW_DAYS
    end

    def days_left(today = Date.today) = (until_on - today).to_i

    # The one-line form a report and a doctor line both render, so the debt
    # reads identically wherever a person meets it.
    def summary(today = Date.today)
      "#{expired?(today) ? 'EXPIRED' : 'until'} #{until_on.iso8601}: #{reason}"
    end
  end

  # One case: an id, its tags, the human-prose acceptance criterion, its own
  # retry budget, an optional quarantine, and the declarative steps. `steps`
  # stays raw here; the lane compiles it through ChangeFlowCompiler, which owns
  # the step vocabulary.
  TestCase = Struct.new(:suite, :id, :tags, :acceptance, :retries, :quarantine, :steps,
                        :timeout_ms, :safe_rerun, :persona, :safe_retry, :expects_logout, :covers,
                        keyword_init: true) do
    # The persona the case runs as; `default` when the case names none.
    def persona_name = persona || 'default'

    # A case's report-facing name, unique across every loaded suite.
    def qualified_id = "#{suite}/#{id}"

    # A short digest of what the case does: its steps and the settings that
    # change how they run. Tags and quarantine are left out, so quarantining a
    # case does not make it a new case in the history.
    def content_hash
      parts = [ steps, acceptance, persona, retries, timeout_ms, safe_rerun, safe_retry, expects_logout ]
      Digest::SHA256.hexdigest(parts.to_json)[0, 16]
    end

    # Whether this case is selected by a `tags:` filter. An empty filter
    # selects everything, so a lane with no filter runs the whole suite.
    def selected?(filter) = filter.empty? || filter.intersect?(tags)

    # Whether an explicit `--suite <suite-or-tag>` selector names this case.
    # One flag covers both because that is how a person asks for a rerun: they
    # say "the checkout ones", and whether checkout is the suite's name or a tag
    # on its cases is an implementation detail of how somebody filed them.
    def named_by?(selectors) = selectors.include?(suite) || selectors.intersect?(tags)

    # Whether a `--case` id names this case: `suite/id`, or the bare id.
    def named_by_case?(ids) = ids.include?(id) || ids.include?(qualified_id)

    # Whether a failure of this case may fail the gate. An empty `gate_tags`
    # means every case gates, which is the default and the point: a test case
    # that cannot fail the build is a comment. `gate_tags` is the staged
    # -adoption escape valve, naming the tags that DO gate while a new suite
    # is still being trusted.
    def gates?(gate_tags) = gate_tags.empty? || gate_tags.intersect?(tags)

    # Whether a live quarantine is currently shielding this case from the gate.
    # An expired one shields nothing: it is debt the report names, not a mute.
    def quarantined?(today = Date.today) = !quarantine.nil? && !quarantine.expired?(today)

    def quarantine_expired?(today = Date.today) = !quarantine.nil? && quarantine.expired?(today)
  end

  attr_reader :name, :path, :cases, :version

  # The inclusive bounds of `cases[].timeout_ms`: one second, so a typo in
  # seconds rather than milliseconds is refused, up to ten minutes.
  CASE_TIMEOUT_RANGE = (1_000..600_000)

  def initialize(name, path, cases, version: ChangeSuiteSchema::DEFAULT_SUITE_VERSION)
    @name = name
    @path = path
    @cases = cases
    @version = version
  end

  # Parses one suite file, raising Error with the offending file named. Every
  # rule here is one the doctor reports and the lane refuses to run past.
  def self.load_file(path)
    # Date is permitted so an unquoted `quarantine_until: 2026-09-01` parses as
    # the date it plainly is rather than being refused as a disallowed class.
    raw = YAML.safe_load(File.read(path), aliases: true, permitted_classes: [ Date ])
    raise Error, "suite file is not a mapping: #{path}" unless raw.is_a?(Hash)

    version = suite_version(raw, path)
    check_keys(raw.keys, ChangeSuiteSchema::TOP_KEYS, '', version, "suite file #{path}")

    name = raw['suite'].to_s
    raise Error, "suite file has no `suite:` id: #{path}" if name.empty?

    new(name, path, parse_cases(raw['cases'], name, path, version), version: version)
  rescue Psych::SyntaxError => e
    raise Error, "suite file is not valid YAML: #{path} (#{e.message})"
  rescue SystemCallError => e
    raise Error, "suite file could not be read: #{path} (#{e.message})"
  end

  # The declared version, checked before any other key, so a file written for a
  # newer toolkit says that rather than failing on its first new field.
  def self.suite_version(raw, path)
    return ChangeSuiteSchema::DEFAULT_SUITE_VERSION unless raw.key?('suite_version')

    declared = raw['suite_version']
    unless declared.is_a?(Integer) && declared >= 1
      raise Error, "suite file #{path} has a suite_version that is not a positive integer: #{declared.inspect}"
    end
    raise Error, "#{ChangeSuiteSchema.too_new_message(declared)} (#{path})" if declared > ChangeSuiteSchema::SUITE_VERSION

    declared
  end

  # Strict keys. An unknown key is refused by name, and a known key newer than
  # the version the file declares is refused with the version that adds it, so
  # a file can never quietly use a field its declared readers would ignore.
  def self.check_keys(keys, allowed, prefix, version, where)
    keys = keys.map(&:to_s)
    unknown = keys - allowed
    raise Error, "#{where} sets unknown key(s): #{unknown.sort.join(', ')}" if unknown.any?

    keys.each do |key|
      added = ChangeSuiteSchema.field_version("#{prefix}#{key}")
      next if added <= version

      raise Error, "#{where} uses `#{key}`, added in suite_version #{added}, but declares suite_version #{version}; " \
                   "set suite_version: #{added}"
    end
  end

  def self.parse_cases(raw_cases, name, path, version = ChangeSuiteSchema::DEFAULT_SUITE_VERSION)
    raise Error, "suite '#{name}' has no cases: #{path}" unless raw_cases.is_a?(Array) && !raw_cases.empty?

    seen = []
    raw_cases.each_with_index.map do |raw_case, index|
      parsed = parse_case(raw_case, name, path, index, version)
      raise Error, "suite '#{name}' declares case id '#{parsed.id}' more than once: #{path}" if seen.include?(parsed.id)

      seen << parsed.id
      parsed
    end
  end

  def self.parse_case(raw_case, name, path, index, version = ChangeSuiteSchema::DEFAULT_SUITE_VERSION)
    where = "suite '#{name}' case #{index + 1} (#{path})"
    raise Error, "#{where} is not a mapping" unless raw_case.is_a?(Hash)

    check_keys(raw_case.keys, ChangeSuiteSchema::CASE_KEYS, 'cases[].', version, where)

    id = raw_case['id'].to_s
    raise Error, "#{where} has no id" if id.empty?

    acceptance = raw_case['acceptance'].to_s.strip
    raise Error, "suite '#{name}' case '#{id}' has no acceptance criterion (#{path})" if acceptance.empty?

    where = "suite '#{name}' case '#{id}' (#{path})"
    safe_rerun = safe_rerun(raw_case['safe_rerun'], where)
    retries = retries(raw_case['retries'], safe_rerun, where)
    TestCase.new(suite: name, id: id, tags: string_list(raw_case['tags']), acceptance: acceptance,
                 retries: retries, safe_rerun: safe_rerun,
                 timeout_ms: case_timeout(raw_case['timeout_ms'], where),
                 persona: persona(raw_case['persona'], where),
                 safe_retry: boolean(raw_case['safe_retry'], 'safe_retry', where),
                 expects_logout: boolean(raw_case['expects_logout'], 'expects_logout', where),
                 covers: covers(raw_case['covers'], where),
                 quarantine: quarantine(raw_case, name, id, path),
                 steps: timed_steps(steps(raw_case['steps'], name, id, path, version), retries, where))
  end

  # (v8) A rerun resets the clock a timing budget measures and hides the
  # regression it exists to catch, so a case with a timed step never reruns.
  def self.timed_steps(steps, retries, where)
    return steps unless retries.positive? && steps.any? { |step| timed_step?(step) }

    raise Error, "#{where} sets `retries: #{retries}` on a case with a `timing` step; a rerun resets the clock " \
                 'and hides the regression, so remove retries (or the timing)'
  end

  # `timing` beside the verb or inside its mapping, as the compiler reads it.
  def self.timed_step?(step)
    verb = (step.keys.map(&:to_s) & ChangeSuiteSchema::STEP_VERBS).first
    inner = step[verb] || step[verb.to_sym]
    [ step, inner.is_a?(Hash) ? inner : {} ].any? { |hash| hash.key?('timing') || hash.key?(:timing) }
  end

  # The `covers` globs: nil when absent (the case always runs under --changed),
  # otherwise a non-empty list of repo-relative globs. An empty list is refused
  # rather than read as "covers nothing", which would silently never select it.
  def self.covers(value, where)
    return nil if value.nil?

    list = value.is_a?(Array) ? value : [ value ]
    ok = list.all? { |glob| glob.is_a?(String) && !glob.strip.empty? && !glob.start_with?('/') && !glob.split('/').include?('..') }
    raise Error, "#{where} has a `covers` that is not a non-empty list of repo-relative globs" unless ok && !list.empty?

    list.map(&:strip)
  end

  def self.safe_rerun(value, where) = boolean(value, 'safe_rerun', where)

  def self.boolean(value, key, where)
    return false if value.nil?
    return value if [ true, false ].include?(value)

    raise Error, "#{where} has a `#{key}` that is not true or false: #{value.inspect}"
  end

  # The persona name, checked for shape only: which personas exist is the
  # lane's config, so the lane and doctor check the name against it.
  def self.persona(value, where)
    return nil if value.nil?
    return value if value.is_a?(String) && value.match?(/\A[A-Za-z0-9_-]+\z/)

    raise Error, "#{where} has a `persona` that is not a name (letters, digits, - and _): #{value.inspect}"
  end

  def self.case_timeout(value, where)
    return nil if value.nil?
    return value if value.is_a?(Integer) && CASE_TIMEOUT_RANGE.cover?(value)

    raise Error, "#{where} has a `timeout_ms` outside #{CASE_TIMEOUT_RANGE.min}..#{CASE_TIMEOUT_RANGE.max}: #{value.inspect}"
  end

  # A quarantine is all three keys or none of them. Both companions are required
  # rather than defaulted because each one, left implicit, is the failure this
  # feature exists to prevent: without a reason nobody can tell a known flake
  # from a real defect somebody muted, and without a date the mute is permanent.
  # A reason or a date on a case that is not quarantined is rejected too, since
  # it reads to its author as a live quarantine and is not one.
  def self.quarantine(raw_case, name, id, path)
    where = "suite '#{name}' case '#{id}' (#{path})"
    flagged = raw_case['quarantined'] == true
    reason = raw_case['quarantine_reason'].to_s.strip
    raw_until = raw_case['quarantine_until']

    unless flagged
      return nil if reason.empty? && raw_until.nil?

      raise Error, "#{where} sets quarantine keys without `quarantined: true`, so nothing is quarantined"
    end

    raise Error, "#{where} is quarantined with no `quarantine_reason`" if reason.empty?
    raise Error, "#{where} is quarantined with no `quarantine_until` date" if raw_until.nil?

    Quarantine.new(reason: reason, until_on: quarantine_date(raw_until, where))
  end

  # Accepts what YAML already parsed as a date, and an ISO-8601 string for the
  # quoted form. Anything else is refused by name rather than coerced: a date
  # that silently parsed as something else sets an expiry nobody chose.
  def self.quarantine_date(value, where)
    return value if value.is_a?(Date)

    Date.iso8601(value.to_s)
  rescue ArgumentError, TypeError
    raise Error, "#{where} has a `quarantine_until` that is not an ISO-8601 date (YYYY-MM-DD): #{value}"
  end

  def self.steps(raw_steps, name, id, path, version = ChangeSuiteSchema::DEFAULT_SUITE_VERSION)
    where = "suite '#{name}' case '#{id}' (#{path})"
    raise Error, "#{where} has no steps" unless raw_steps.is_a?(Array) && !raw_steps.empty?

    raw_steps.each_with_index do |raw_step, index|
      check_verb(raw_step, index, where)
      check_verb_version(raw_step, index, where, version)
      check_measured_versions(raw_step, index, where, version)
    end
    raw_steps
  end

  def self.check_verb_version(raw_step, index, where, version)
    verb = (raw_step.keys.map(&:to_s) & ChangeSuiteSchema::STEP_VERBS).first
    added = ChangeSuiteSchema.verb_version(verb)
    return if added <= version

    raise Error, "#{where} step #{index + 1} uses `#{verb}`, added in suite_version #{added}, but declares " \
                 "suite_version #{version}; set suite_version: #{added}"
  end

  # (v5) `budget_ms` and the measured read kinds, beside the verb or inside its
  # mapping, are refused in a file that declares an older suite_version.
  def self.check_measured_versions(raw_step, index, where, version)
    verb = (raw_step.keys.map(&:to_s) & ChangeSuiteSchema::STEP_VERBS).first
    inner = raw_step[verb] || raw_step[verb.to_sym]
    inner = inner.is_a?(Hash) ? inner.transform_keys(&:to_s) : {}
    used = (raw_step.keys.map(&:to_s) + inner.keys).map { |key| [ key, ChangeSuiteSchema.option_version(key) ] }
    used << [ inner['kind'], ChangeSuiteSchema.kind_version(inner['kind'].to_s) ]
    key, added = used.select { |_name, since| since > version }.first
    return unless key

    raise Error, "#{where} step #{index + 1} uses `#{key}`, added in suite_version #{added}, but declares " \
                 "suite_version #{version}; set suite_version: #{added}"
  end

  # The verb check is structural and runs before the compiler sees the step, so
  # a typo reports as the unknown verb it is rather than as the compiler's own
  # "unknown key" message, which reads like a mistyped option.
  def self.check_verb(raw_step, index, where)
    raise Error, "#{where} step #{index + 1} is not a mapping" unless raw_step.is_a?(Hash)

    keys = raw_step.keys.map(&:to_s)
    verbs = keys & ChangeSuiteSchema::STEP_VERBS
    unknown = keys - ChangeSuiteSchema::STEP_VERBS - ChangeFlowCompiler::OPTION_KEYS
    raise Error, "#{where} step #{index + 1} names unknown step verb(s): #{unknown.sort.join(', ')}" if unknown.any?
    raise Error, "#{where} step #{index + 1} names no step verb" if verbs.empty?
    raise Error, "#{where} step #{index + 1} names more than one step verb: #{verbs.sort.join(', ')}" if verbs.size > 1
  end

  # A whole-case rerun replays every step of the failed attempt, including any
  # click or submit that already took effect server side. So a rerun budget is
  # refused unless the case also says `safe_rerun: true`, naming the missing
  # field, rather than silently repeating a mutation nobody authorized.
  def self.retries(value, safe_rerun, where)
    count = value.to_i
    return 0 unless count.positive?
    return count if safe_rerun

    raise Error, "#{where} sets `retries: #{count}` without `safe_rerun: true`; a rerun replays every " \
                 'earlier action of the failed attempt, so add safe_rerun: true (suite_version 2) only if that is safe'
  end

  def self.string_list(value) = Array(value).map(&:to_s).reject(&:empty?)
end

# Every suite a lane's `suites:` globs resolve to, loaded once.
#
# Load failures are collected rather than raised, so `doctor` can report every
# broken suite in one pass instead of one per run, and so the lane can turn each
# into its own failing finding. A glob matching nothing is one of those
# failures: a suite list that silently resolves to zero cases is how a gate
# stops checking anything without anyone noticing.
class ChangeSuiteSet
  attr_reader :suites, :errors

  def self.load(globs, dir)
    suites = []
    errors = []
    Array(globs).map(&:to_s).reject(&:empty?).each do |glob|
      matches = Dir.glob(File.expand_path(glob, dir.to_s)).select { |path| File.file?(path) }.sort
      next errors << "suites glob matched no readable file: #{glob}" if matches.empty?

      matches.each do |path|
        suites << ChangeSuite.load_file(path)
      rescue ChangeSuite::Error => e
        errors << e.message
      end
    end
    new(suites, errors + duplicate_suite_errors(suites))
  end

  # Two files declaring one `suite` id make every `suite/case` key ambiguous,
  # so a report row, a `--suite` selection and a history line could each mean
  # either file. Reported by name rather than letting the later file win.
  def self.duplicate_suite_errors(suites)
    suites.group_by(&:name).select { |_name, group| group.size > 1 }.map do |name, group|
      "suite id '#{name}' is declared by more than one file: #{group.map(&:path).join(', ')}"
    end
  end

  # Every persona the loaded cases name, beyond `default` and `anonymous`.
  def named_personas = cases.filter_map(&:persona).uniq - ChangeSuite::BUILTIN_PERSONAS

  def initialize(suites, errors)
    @suites = suites
    @errors = errors
  end

  def cases = @suites.flat_map(&:cases)

  def empty? = cases.empty?

  # The cases a `tags:` filter selects, in suite-then-file order so a report's
  # case sequence is stable across runs.
  #
  # An explicit `--suite` selector list wins outright over the configured
  # `tags:` rather than intersecting with it: a person asking for one suite by
  # name is narrowing the run themselves, and silently re-applying the config's
  # filter on top would answer a question they did not ask.
  #
  # `case_ids` (`--case`) then narrows whatever that picked to the named
  # cases, by `suite/id` or a bare id; it never widens the selection.
  def selected(tags, selectors: [], case_ids: [])
    list = Array(selectors).map(&:to_s).reject(&:empty?)
    picked = list.empty? ? cases.select { |item| item.selected?(tags) } : cases.select { |item| item.named_by?(list) }
    ids = Array(case_ids).map(&:to_s).reject(&:empty?)
    ids.empty? ? picked : picked.select { |item| item.named_by_case?(ids) }
  end

  # `--case` ids naming no loaded case.
  def unknown_case_ids(case_ids)
    known = cases.flat_map { |item| [ item.id, item.qualified_id ] }
    Array(case_ids).map(&:to_s).reject(&:empty?) - known
  end

  # `--suite` selectors naming no loaded case. Reported rather than left to
  # surface as an empty run, because "nothing matched" and "nothing to run" look
  # identical from the outside and mean very different things.
  def unmatched_selectors(selectors)
    known = suites.map(&:name) + cases.flat_map(&:tags)
    Array(selectors).map(&:to_s).reject(&:empty?) - known.uniq
  end

  # `gate_tags` entries matching no loaded case. Almost always a typo or a tag
  # that was renamed in the suite and not in CHANGE.md, and its effect is to
  # quietly widen (or, with other entries present, narrow) what can fail the
  # gate, so it is reported rather than ignored.
  def unmatched_gate_tags(gate_tags)
    known = cases.flat_map(&:tags).uniq
    Array(gate_tags).map(&:to_s) - known
  end

  # Every quarantine whose date has passed. Reported wherever suites are
  # inspected, because an expired quarantine is the one state nobody chose: the
  # case is gating again and the file still says it is muted, so the next reader
  # believes a shield that is not there.
  def expired_quarantines(today = Date.today)
    cases.select { |item| item.quarantine_expired?(today) }
  end

  # Quarantines coming due, so the debt is raised while there is still time to
  # act on it rather than at the moment the gate turns red.
  def expiring_quarantines(today = Date.today)
    cases.select { |item| item.quarantine&.expiring_soon?(today) }
  end
end
