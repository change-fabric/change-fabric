# frozen_string_literal: true

require 'digest'
require_relative 'path_canon'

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

  # Phase titles as text, from the literal meta block. Nothing is evaluated.
  def phase_titles(text)
    block = text.dup.force_encoding(Encoding::UTF_8).scrub[META_BLOCK]
    block ? block.scan(TITLE).flatten : []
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
