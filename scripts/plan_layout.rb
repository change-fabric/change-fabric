# frozen_string_literal: true

require 'digest'
require 'json'
require_relative 'path_canon'
require_relative 'resource_gate_lint'

# What counts as a plan. Everything that seals, checks, exports or imports a
# plan asks this module, so the file list is decided in one place.
module PlanLayout
  LAYOUT = 'fixed'
  CORE = %w[plan.md goal.md workflow.js].freeze
  LISTED = %r{\A(?:plan\.md|goal\.md|workflow\.js|story\.json|story/[^/]+\.json|(?:diagrams|inputs)/.+)\z}
  SEGMENT = /\A[A-Za-z0-9_][A-Za-z0-9._-]*\z/
  MAX_ENTRIES = 400
  MAX_BYTES = 50 * 1024 * 1024
  MAX_PATH = 200

  # The folders that can hold a listed file. Nothing else is walked.
  FOLDERS = %r{\A(?:story|(?:diagrams|inputs)(?:/.+)?)\z}
  META_BLOCK = /^export const meta = \{.*?^\}/m
  TITLE = /\btitle:\s*"((?:[^"\\\n]|\\.)*)"/

  # Lines a workflow.js must carry, exactly, so that it takes its plan folder
  # from args.
  CONTRACT_LINES = [
    'const PLAN_PATH = typeof input.planPath === "string" ? input.planPath : ""',
    'const OUT_DIR = typeof input.outDir === "string" ? input.outDir : ""',
    'const LIVE_DIRS = Array.isArray(input.liveDirs) ? input.liveDirs : []',
    'return { stopped: "no-plan-path" }',
    'function pathRule() {'
  ].freeze
  ONLY_LINES = [
    'const only = Array.isArray(input.only) ? input.only : []',
    'if (only.length > 0 && !only.includes(spec.title)) continue',
    'if (fullRun || input.verify === true) {'
  ].freeze
  NO_MERGE = 'never merge and never turn on auto-merge'
  INPUTS_BLOCK = /^const INPUTS = (\{[^{}]*\})[ \t]*;?[ \t]*$/
  PHASES_BLOCK = /^const PHASES = \[(?:[^\n]*\][ \t]*;?$|.*?^\])/m
  SCRIPT = /\.(?:sh|bash|zsh|rb|py|js|mjs|cjs|ts|mts|sql|pl)\z/i
  # The two markers interview.md and research-prompt.md tell the writer to
  # use. Both must start their line.
  JUDGED = /^[ \t]*\#{2,6}[ \t]+Judged decisions \(unreviewed\)[ \t]*\r?$|^[ \t]*(?:[-*][ \t]+)?Answered by: judge\b/

  # A file in the folder, outside the list, that the plan's texts name.
  Outside = Data.define(:path, :script)

  # Carries `reason` (a code from the plan's table) and the path it is about.
  class Refused < StandardError
    attr_reader :reason, :path

    def initialize(reason, path, message)
      @reason = reason
      @path = path
      super(message)
    end
  end

  module_function

  def listed?(rel) = LISTED.match?(rel)

  # Safe on any machine: no absolute path, no `..`, no dot names, no control
  # characters, and nothing outside plain ASCII names.
  def safe?(rel)
    parts = rel.split('/', -1)
    rel.bytesize <= MAX_PATH && parts.size <= 8 && parts.all? { |part| SEGMENT.match?(part) }
  end

  def digest(shas)
    body = shas.sort.map { |rel, sha| "#{sha}  #{rel}\n" }.join
    Digest::SHA256.hexdigest("cf.plan/1 #{LAYOUT}\n#{body}")
  end

  def shas(files) = files.transform_values { |bytes| Digest::SHA256.hexdigest(bytes) }

  def utf8(text) = text.dup.force_encoding(Encoding::UTF_8).scrub

  # Phase titles as text, from the literal meta block. Nothing is evaluated.
  def phase_titles(text)
    block = utf8(text)[META_BLOCK]
    block ? block.scan(TITLE).flatten : []
  end

  def judged?(plan_text) = JUDGED.match?(utf8(plan_text))

  # Plain sentences, empty when the file follows the contract. It looks for
  # what must be there; a file it cannot read this way does not pass. `files`
  # are the plan's listed paths, `refs` the plan names it may not contain.
  def workflow_problems(text, refs:, files:)
    text = utf8(text)
    lines = code_lines(text)
    problems = (CONTRACT_LINES - lines).map { |line| "workflow.js lacks the line: #{line}" }
    [ 'pathRule() +', 'MERGE_LINE +' ].each do |use|
      next if lines.sum { |line| line.scan(use).size } >= 2

      problems << "workflow.js must use `#{use}` in the phase prompt and in the Verify prompt"
    end
    unless text[/^const MERGE_LINE =.*?(?=\n[ \t]*\n|\z)/m].to_s.include?(NO_MERGE)
      problems << "workflow.js has no MERGE_LINE that says: #{NO_MERGE}"
    end
    problems.concat(input_problems(text, files))
    refs.each do |ref|
      next unless text.match?(/(?<![a-z0-9-])#{Regexp.escape(ref)}(?![a-z0-9-])/)

      problems << "workflow.js names the plan's own folder (#{ref}); it must come from args"
    end
    problems
  end

  # Whether naming phases in args can be trusted to run only those.
  def only_supported?(text)
    text = utf8(text)
    lines = code_lines(text)
    phases = text[PHASES_BLOCK]
    return false unless phases && (ONLY_LINES - lines).empty?
    return false unless lines.any? { |line| line.match?(ResourceGateLint::PHASES_LOOP) }

    literal = lines.flat_map { |line| line.scan(/\bphase\(\s*["'`]([^"'`]*)["'`]/) }.flatten
    titles = phase_titles(text)
    (literal - [ 'Resource floors', 'Verify' ]).empty? &&
      [ titles.first, titles.last ] == [ 'Resource floors', 'Verify' ] &&
      titles[1...-1] == phases.scan(TITLE).flatten
  end

  # Existing files outside the list that either text names and INPUTS does not
  # map. A name match: a path built while running is not seen.
  def outside_files(dir, texts, inputs)
    named = texts.map(&:b)
    found = []
    pending = [ ''.b ]
    until pending.empty?
      prefix = pending.pop
      Dir.children(File.join(dir.b, prefix), encoding: Encoding::BINARY).each do |name|
        next if name.start_with?('.')

        rel = "#{prefix}#{name}"
        path = File.join(dir.b, rel)
        if File.lstat(path).directory?
          pending << "#{rel}/" unless rel == 'roast'
        else
          entry = outside_entry(path, utf8(rel), name, named, inputs)
          found << entry if entry
        end
      end
    end
    found.sort_by(&:path)
  end

  # { old path => inputs/ path }, or nil when the line is absent or not strict
  # JSON. Ruby's parser allows comments, so those are turned away first.
  def inputs_map(text)
    body = utf8(text)[INPUTS_BLOCK, 1]
    return nil if body.nil? || body.match?(%r{//|/\*})

    map = JSON.parse(body)
    map if map.is_a?(Hash) && map.values.all?(String)
  rescue JSON::ParserError
    nil
  end

  def code_lines(text) = text.lines.map(&:strip).reject { |line| line.start_with?('//') }

  def input_problems(text, files)
    map = inputs_map(text)
    return [ 'workflow.js needs `const INPUTS = {...}` written as strict JSON' ] unless map

    map.filter_map do |from, to|
      next if safe?(from) && safe?(to) && to.start_with?('inputs/') && files.include?(to)

      "workflow.js INPUTS entry #{from[0, 80].inspect} must map a safe path to an existing file under inputs/"
    end
  end

  def outside_entry(path, rel, name, named, inputs)
    return if listed?(rel) || inputs.key?(rel) || !File.file?(path)

    pattern = /(?<![A-Za-z0-9_.-])#{Regexp.escape(name)}(?![A-Za-z0-9_-])/n
    return unless named.any? { |text| text.match?(pattern) }

    Outside.new(path: rel, script: rel.match?(SCRIPT) || File.stat(path).mode.anybits?(0o111))
  end

  # { relative path => bytes } with each listed file read exactly once, so the
  # caller hashes and writes the same bytes. The plans root may be a link; the
  # area folder and the plan folder may not.
  def read(dir)
    [ File.dirname(dir), dir ].each do |folder|
      raise Refused.new('link', folder, "#{folder} is a link") if File.symlink?(folder)
    end
    Reader.new(dir).files
  end

  # One walk of one plan folder, with its running totals.
  class Reader
    def initialize(dir)
      @dir = dir.b
      @files = {}
      @seen = {}
      @entries = 0
      @bytes = 0
    end

    def files
      walk(''.b)
      @files
    end

    private

    def walk(prefix)
      Dir.children(File.join(@dir, prefix), encoding: Encoding::BINARY).sort.each do |name|
        visit("#{prefix}#{name}") unless name.start_with?('.')
      end
    end

    def visit(rel)
      path = File.join(@dir, rel)
      stat = File.lstat(path)
      listed = PlanLayout.listed?(rel)
      folder = FOLDERS.match?(rel)
      return unless listed || (folder && (stat.directory? || stat.symlink?))

      refuse('link', path, 'is a link') if stat.symlink?
      count(rel, path)
      return walk("#{rel}/") if stat.directory? && folder

      refuse('special', path, 'is not a regular file') unless stat.file?
      take(rel, path, stat)
    end

    def count(rel, path)
      @entries += 1
      refuse('too_big', path, "takes the plan past #{MAX_ENTRIES} files and folders") if @entries > MAX_ENTRIES
      refuse('name', path, 'differs from another name only in case') if @seen.key?(rel.downcase)

      @seen[rel.downcase] = true
    end

    def take(rel, path, stat)
      refuse('name', path, 'has a name that is not safe on every machine') unless PlanLayout.safe?(rel)
      too_large(path) if @bytes + stat.size > MAX_BYTES

      bytes = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        refuse('special', path, 'is not a regular file') unless file.stat.file?

        file.binmode.read(MAX_BYTES - @bytes + 1) || ''.b
      end
      @bytes += bytes.bytesize
      too_large(path) if @bytes > MAX_BYTES

      @files[rel.dup.force_encoding(Encoding::UTF_8)] = bytes
    end

    def too_large(path) = refuse('too_big', path, "takes the plan past #{MAX_BYTES} bytes")

    def refuse(reason, path, what)
      shown = path.dup.force_encoding(Encoding::UTF_8).scrub
      raise Refused.new(reason, shown, "#{shown} #{what}")
    end
  end
end
