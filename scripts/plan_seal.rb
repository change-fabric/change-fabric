# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'securerandom'
require 'time'
require 'tmpdir'
require_relative 'ctx_paths'
require_relative 'plan_layout'
require_relative 'plan_paths'

# The sealed store and the records beside it. A seal is a read-only folder
# named by the digest of its files; a record says which digest a person, or a
# landing, stood behind. Every write happens inside one hold of with_lock.
class PlanSeal
  Snapshot = Data.define(:path, :digest)

  HEX = /\A\h{64}\z/
  HOWS = %w[landed terminal asked].freeze
  ORIGINS = %w[local import].freeze
  CHANGEABLE = %w[approval landing started].freeze

  attr_reader :root

  def initialize(root: File.join(CtxPaths.expected_home, '.claude', 'cf', 'sealed-plans'), clock: -> { Time.now.utc })
    @root = root
    @clock = clock
    @locked = false
  end

  def folder(digest) = File.join(root, digest)

  def record_path(area, slug)
    [ area, slug ].each do |name|
      raise ArgumentError, "not a plan name: #{name.inspect}" if name.to_s.empty? || PlanPaths.slugify(name) != name
    end
    File.join(root, 'records', area, "#{slug}.json")
  end

  # The bytes just read, written where nothing else is looking. It takes no
  # lock, so a person may take their time at a prompt. The caller discards it
  # unless it was sealed.
  def snapshot(files)
    FileUtils.mkdir_p(root, mode: 0o700)
    path = Dir.mktmpdir('.tmp-', root)
    done = false
    files.each { |rel, bytes| write_file(File.join(path, rel), bytes) }
    folders(path).each { |dir| File.chmod(0o500, dir) }
    done = true
    Snapshot.new(path:, digest: PlanLayout.digest(PlanLayout.shas(files)))
  ensure
    discard(path) if path && !done
  end

  # A 0500 folder cannot be emptied, so folders are made writable first.
  def discard(path)
    return unless path && File.directory?(path) && !File.symlink?(path)

    folders(path).reverse_each { |dir| File.chmod(0o700, dir) }
    FileUtils.remove_entry(path)
  end

  def with_lock
    raise 'the store lock is already held' if @locked

    FileUtils.mkdir_p(root, mode: 0o700)
    File.open(File.join(root, '.lock'), File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      @locked = true
      yield
    ensure
      @locked = false
    end
  end

  def seal(snapshot)
    require_lock!
    unless digest_of(snapshot.path) == snapshot.digest
      raise damaged(snapshot.path, 'the snapshot changed before it was sealed')
    end

    target = folder(snapshot.digest)
    if File.exist?(target) || File.symlink?(target)
      verify(snapshot.digest)
      discard(snapshot.path)
    else
      File.rename(snapshot.path, target)
    end
    target
  end

  # Re-hashes every file. Nothing is ever repaired.
  def verify(digest)
    path = folder(digest.to_s)
    raise damaged(path, 'the sealed copy is damaged') unless HEX.match?(digest.to_s) && digest_of(path) == digest

    path
  end

  # nil only when there is no record file at all.
  def record(area, slug)
    path = record_path(area, slug)
    begin
      stat = File.lstat(path)
    rescue Errno::ENOENT
      return nil
    end
    raise record_damaged(path) unless stat.file?

    data = JSON.parse(File.read(path, encoding: Encoding::UTF_8))
    raise record_damaged(path) unless valid_record?(data, area, slug)

    data
  rescue JSON::ParserError, EncodingError, SystemCallError
    raise record_damaged(path)
  end

  # The only writer. It keeps origin and every field not named, and moves an
  # approval that another replaces into history.
  def write_record(area, slug, **fields)
    require_lock!
    changes = fields.transform_keys(&:to_s)
    unknown = changes.keys - CHANGEABLE
    raise ArgumentError, "not a record field: #{unknown.join(', ')}" unless unknown.empty?

    current = record(area, slug) || blank(area, slug)
    data = current.merge(JSON.parse(JSON.generate(changes)))
    old = current['approval']
    if old && old['digest'] != data.dig('approval', 'digest')
      data['history'] = current['history'] + [ old.slice('digest', 'how', 'at') ]
    end
    replace(record_path(area, slug), "#{JSON.pretty_generate(data)}\n")
    data
  end

  # What restore_record puts back: the record's bytes, or nil when there is
  # none. A damaged record raises, so it is never replaced.
  def record_bytes(area, slug)
    record(area, slug) && File.binread(record_path(area, slug))
  end

  # Import is the one writer of a whole record. Nothing of an old one is kept.
  def import_record(area, slug, origin)
    require_lock!
    data = blank(area, slug).merge('origin' => JSON.parse(JSON.generate(origin)))
    replace(record_path(area, slug), "#{JSON.pretty_generate(data)}\n")
  end

  def restore_record(area, slug, previous)
    require_lock!
    path = record_path(area, slug)
    return replace(path, previous) if previous

    FileUtils.rm_f(path)
    [ File.dirname(path), File.dirname(path, 2) ].each { |dir| Dir.rmdir(dir) if File.directory?(dir) && Dir.empty?(dir) }
  end

  def now = @clock.call.utc.iso8601

  private

  def blank(area, slug)
    { 'v' => 1, 'area' => area, 'slug' => slug, 'origin' => { 'kind' => 'local' },
      'started' => nil, 'approval' => nil, 'landing' => nil, 'history' => [] }
  end

  def require_lock!
    raise 'call this inside with_lock' unless @locked
  end

  def write_file(path, bytes)
    FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
    File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o400) do |file|
      file.binmode.write(bytes)
      file.fsync
    end
  end

  # The folder and everything under it, parents before children.
  def folders(path)
    inner = Dir.children(path).map { |name| File.join(path, name) }
               .select { |child| File.lstat(child).directory? }
    [ path ] + inner.flat_map { |child| folders(child) }
  end

  # nil for anything that is not a folder of plain files and folders.
  def digest_of(path)
    return nil unless File.lstat(path).directory?

    shas = {}
    pending = [ '' ]
    until pending.empty?
      prefix = pending.pop
      Dir.children(File.join(path, prefix), encoding: Encoding::BINARY).each do |name|
        rel = "#{prefix.b}#{name}"
        full = File.join(path.b, rel)
        stat = File.lstat(full)
        if stat.directory?
          pending << "#{rel}/"
        elsif stat.file?
          shas[rel] = Digest::SHA256.file(full).hexdigest
        else
          return nil
        end
      end
    end
    PlanLayout.digest(shas)
  rescue SystemCallError
    nil
  end

  def valid_record?(data, area, slug)
    data.is_a?(Hash) && data.values_at('v', 'area', 'slug') == [ 1, area, slug ] &&
      %w[origin started approval landing history].all? { |key| data.key?(key) } &&
      data['origin'].is_a?(Hash) && ORIGINS.include?(data['origin']['kind']) &&
      [ data['started'], data['landing'] ].all? { |value| value.nil? || value.is_a?(Hash) } &&
      (data['approval'].nil? || approval?(data['approval'])) &&
      data['history'].is_a?(Array) && data['history'].all? { |entry| entry.is_a?(Hash) && hex?(entry['digest']) }
  end

  def approval?(value)
    value.is_a?(Hash) && hex?(value['digest']) && HOWS.include?(value['how']) &&
      value['at'].is_a?(String) && value['files'].is_a?(Hash)
  end

  def hex?(value) = value.is_a?(String) && HEX.match?(value)

  def replace(path, text)
    FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
    temp = "#{path}.#{SecureRandom.hex(8)}.tmp"
    File.open(temp, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
      file.write(text)
      file.fsync
    end
    File.rename(temp, path)
  ensure
    FileUtils.rm_f(temp) if temp
  end

  def damaged(path, message) = PlanLayout::Refused.new('damaged', path, "#{message}: #{path}")

  def record_damaged(path)
    PlanLayout::Refused.new('record_damaged', path, "the plan's record cannot be used: #{path}")
  end
end
