# frozen_string_literal: true

require 'json'
require 'time'
require_relative 'plan_layout'
require_relative 'plan_paths'
require_relative 'sensitive_terms'

# The one file a plan travels in: a cf.plan.bundle/1 JSON document. This module
# holds what export asks of the plan's texts and writes the file, and what
# import asks of a received file before a byte of it is unpacked. A link or an
# absolute home path stops an export. Private details are only listed, by file,
# line and kind, and the matched text is never returned.
module PlanBundle
  FORMAT = 'cf.plan.bundle/1'
  # A path may follow a character that is not part of a word, an escaped
  # newline, return or tab in a string, or a flag such as -I.
  HOME_PATH = %r{(?:(?<![\w.~])|\\[nrt]|(?<![\w-])-{1,2}[A-Za-z]+)/(?:Users|home)/[A-Za-z0-9._-]+}
  # A URL that carries a password; the capture is its host. A port is not one.
  PASSWORD_URL = %r{://[^\s/:@"'`<>?\#]*:(?!\d+(?:[/?\#]|\\|$))[^\s"'`<>]+?@([A-Za-z0-9_.-]*)}
  # What IncidentReport and Scrub::PATTERNS leave out. An assignment needs a
  # digit in its value, so that prose and code about secrets stay quiet.
  MORE_SECRETS = {
    'token in a URL' => %r{://(?=[^\s/:@"'`<>?\#]*\d)[^\s/:@"'`<>?$\{\#]{16,}@},
    'webhook URL' => %r{https?://(?:hooks\.slack(?:-gov)?\.com|hooks\.zapier\.com|(?:\w+\.)?discord(?:app)?\.com/api/webhooks|[\w-]+\.webhook\.office\.com)/\w}i,
    'credential assignment' => /(?:passw(?:or)?d|secret|token|credentials?|(?:api|access|private|signing|encryption)[_-]?key)
                                (?![a-z])[A-Za-z0-9_-]*\\?["']?\s*(?:=>|:=|[:=])\s*\\?["']?
                                (?=[^\s"'`]*\d)[^\s"'`$<{(\[\\]{8,}/xi
  }.freeze
  LOCAL_HOSTS = %w[localhost 127.0.0.1 host.docker.internal].freeze
  # What the size cap leaves for the files themselves: base64 adds a third.
  PRACTICAL_MB = PlanLayout::MAX_BYTES * 3 / 4 / (1024 * 1024)
  # Every key a received document and each of its files has, and no other.
  KEYS = { 'format' => String, 'layout' => String, 'area' => String, 'slug' => String, 'dir' => String,
           'from' => String, 'exported_at' => String, 'plan_mtime' => Integer, 'digest' => String,
           'files' => Array }.freeze
  ENTRY = { 'path' => String, 'size' => Integer, 'sha256' => String, 'data' => String }.freeze
  MAX_NAME = 200
  # The folder a plan was exported from goes into every phase prompt.
  OLD_DIR = %r{\A~(?:/(?!\.{1,2}(?:/|\z))[\p{L}\p{N}._ -]+)+\z}
  MAX_OLD_DIR = 200
  # Characters that show as nothing, and runs of spaces, could make the folder
  # look like another line of the approval screen.
  HIDDEN = /  |\p{Default_Ignorable_Code_Point}/
  # Far above what a plan's file needs, and tested before the parse, whose
  # memory grows with it. Base64 holds none of these.
  MAX_MARKS = 20_000
  EXPORT_AGAIN = 'ask for the plan to be exported again'

  # A received file that passed every test made before unpacking. `ref` is the
  # name in the file; `area` and `slug` are the ones it gets here.
  Received = Data.define(:area, :slug, :ref, :dir, :from, :plan_mtime, :sha256, :files)

  class Refused < StandardError
    attr_reader :reason, :fix, :lines

    def initialize(reason, message, fix:, lines: nil)
      @reason = reason
      @fix = fix
      @lines = lines
      super(message)
    end
  end

  module_function

  # Every entry of the folder, listed or not, dot names too. A link anywhere
  # stops the export; a linked folder is never entered.
  def no_links!(dir)
    pending = [ dir.b ]
    until pending.empty?
      folder = pending.pop
      Dir.children(folder, encoding: Encoding::BINARY).sort.each do |name|
        path = File.join(folder, name)
        stat = File.lstat(path)
        if stat.symlink?
          shown = PlanLayout.utf8(path)
          raise PlanLayout::Refused.new('link', shown, "#{shown} is a link")
        end
        pending << path if stat.directory?
      end
    end
  end

  # { relative path => text } for the files that can be read as text. A NUL
  # means some other encoding, such as UTF-16, in which nothing would match.
  def texts(files)
    files.sort.filter_map do |rel, bytes|
      text = bytes.dup.force_encoding(Encoding::UTF_8)
      [ rel, text ] if text.valid_encoding? && !text.include?("\0")
    end.to_h
  end

  # [ line number, match ] for each match, counting lines once over the text.
  def matches(text, pattern)
    found = []
    line = 1
    last = 0
    text.scan(pattern) do
      match = Regexp.last_match
      start = match.byteoffset(0).first
      line += text.byteslice(last, start - last).count("\n")
      last = start
      found << [ line, match ]
    end
    found
  end

  # "file:line" for every line that holds an absolute home path, or `home`,
  # which is this machine's and may be anywhere.
  def home_paths(texts, home:)
    own = /#{Regexp.escape(home)}(?![\w-])/
    texts.flat_map do |rel, text|
      lines = [ HOME_PATH, own ].flat_map { |pattern| matches(text, pattern).map(&:first) }
      lines.uniq.sort.map { |line| "#{rel}:#{line}" }
    end
  end

  # [ file, line, kind ] for what a person may not want to hand on.
  def private_details(texts, terms:)
    texts.flat_map do |rel, text|
      found = term_lines(text, terms).map { |line| [ line, 'sensitive term' ] }
      found.concat(secret_lines(text), url_lines(text))
      found.uniq.sort.map { |line, kind| [ rel, line, kind ] }
    end
  end

  # [ line, kind ]. A shape without a name of its own is listed only on a line
  # nothing else named.
  def secret_lines(text)
    require_relative 'incident_report'
    require_relative 'supervisor_judge/scrub'
    named = IncidentReport::SECRET_PATTERNS.to_a + MORE_SECRETS.to_a
    found = named.flat_map { |kind, pattern| matches(text, pattern).map { |line, _| [ line, kind ] } }
    lines = found.map(&:first)
    shapes = SupervisorJudge::Scrub::PATTERNS + CfProviderRegistry.all.map { |provider| Regexp.new(provider.key_shape) }
    others = shapes.flat_map { |pattern| matches(text, pattern).map(&:first) }.uniq - lines
    found + others.map { |line| [ line, 'secret or key' ] }
  end

  def term_lines(text, terms)
    present = SensitiveTerms.matched([ text ], terms)
    return [] if present.empty?

    text.each_line.with_index(1).filter_map { |line, number| number unless SensitiveTerms.matched([ line ], present).empty? }
  end

  def url_lines(text)
    matches(text, PASSWORD_URL).map do |line, match|
      local = LOCAL_HOSTS.include?(match[1].downcase.delete_suffix('.'))
      [ line, local ? 'password URL (local)' : 'password URL' ]
    end
  end

  def document(area:, slug:, dir:, from:, exported_at:, plan_mtime:, files:)
    entries = files.sort.map do |rel, bytes|
      { path: rel, size: bytes.bytesize, sha256: Digest::SHA256.hexdigest(bytes), data: [ bytes ].pack('m0') }
    end
    body = { format: FORMAT, layout: PlanLayout::LAYOUT, area:, slug:, dir:, from: PlanLayout.utf8(from), exported_at:,
             plan_mtime:, digest: PlanLayout.digest(PlanLayout.shas(files)), files: entries }
    "#{JSON.generate(body)}\n"
  end

  # The cap is the one import puts on a file it receives.
  def fits!(text, max: PlanLayout::MAX_BYTES)
    return if text.bytesize <= max

    raise Refused.new('bundle_too_big',
                      "the file would be #{text.bytesize} bytes, over the limit of #{max}; base64 adds a third, " \
                      "so about #{PRACTICAL_MB} MB of files is the practical limit",
                      fix: 'move large data out of inputs/')
  end

  # The received file at `path`, or Refused with the reason of the first test
  # it fails. `as` is the name to give it here. Nothing is written.
  def read(path, as: nil, max: PlanLayout::MAX_BYTES, max_contents: PlanLayout::MAX_BYTES)
    bytes = received_bytes(path, max)
    body = parse(bytes)
    area, slug = names!(body, as)
    files = contents!(body['files'], max_contents)
    unless PlanLayout.digest(PlanLayout.shas(files)) == body['digest']
      refuse!('wrong_digest', 'the files do not give the digest the document states')
    end

    Received.new(area:, slug:, ref: "#{body['area']}/#{body['slug']}", dir: body['dir'], from: body['from'],
                 plan_mtime: body['plan_mtime'], sha256: Digest::SHA256.hexdigest(bytes), files:)
  end

  def old_dir?(value)
    value.is_a?(String) && value.valid_encoding? && value.bytesize <= MAX_OLD_DIR &&
      OLD_DIR.match?(value) && !HIDDEN.match?(value)
  end

  # At most one byte past the cap is ever read.
  def received_bytes(path, max)
    stat = File.lstat(path)
    refuse!('not_a_file', "#{path} is not a regular file", fix: 'check the path') unless stat.file?

    bytes = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
      refuse!('not_a_file', "#{path} is not a regular file", fix: 'check the path') unless file.stat.file?

      file.binmode.read(max + 1) || ''.b
    end
    refuse!('bundle_too_big', "the file is over the limit of #{max} bytes") if bytes.bytesize > max

    bytes
  rescue SystemCallError => e
    refuse!('not_a_file', "#{path} cannot be read (#{e.class.name})", fix: 'check the path')
  end

  # Only the parsed values are used afterwards, so a repeated key is harmless.
  def parse(bytes)
    text = bytes.dup.force_encoding(Encoding::UTF_8)
    refuse!('bad_json', 'the file is not UTF-8 text') unless text.valid_encoding?

    refuse!('bad_format', 'the file has more parts than a plan needs') if text.count('{[,') > MAX_MARKS

    body = JSON.parse(text, max_nesting: 5, allow_duplicate_key: true)
    shaped!(body, KEYS)
    body['files'].each { |entry| shaped!(entry, ENTRY) }
    refuse!('bad_format', 'this is not a plan file of this version') unless
      body.values_at('format', 'layout') == [ FORMAT, PlanLayout::LAYOUT ] && !body['plan_mtime'].negative?

    body
  rescue JSON::ParserError
    # The parser's message quotes the file, so it is not passed on.
    refuse!('bad_json', 'the file does not parse as JSON, or is nested too deep')
  end

  def shaped!(value, keys)
    fits = value.is_a?(Hash) && value.keys.sort == keys.keys.sort &&
           keys.all? { |key, type| value[key].is_a?(type) && (type != String || value[key].valid_encoding?) }
    refuse!('bad_format', 'a field is missing, unknown or of the wrong type') unless fits
  end

  # [ area, slug ] the plan gets here, after testing every name given.
  def names!(body, as)
    given = body.values_at('area', 'slug')
    wanted = as ? as.scrub.split('/', -1) : given
    [ given, wanted ].each do |names|
      plain = names.size == 2 && names.all? do |name|
        !name.empty? && name.bytesize <= MAX_NAME && PlanPaths.slugify(name) == name
      end
      next if plain

      fix = names.equal?(given) ? EXPORT_AGAIN : 'give --as <area>/<slug>, each in lower case with hyphens'
      refuse!('bad_name', "#{names.join('/')} is not a plan name", fix:)
    end
    wanted
  end

  def contents!(entries, max)
    paths!(entries.map { |entry| entry['path'] })
    total = 0
    entries.to_h do |entry|
      bytes = decode!(entry, max - total)
      total += bytes.bytesize
      [ entry['path'], bytes ]
    end
  end

  # Every name, and then the count of files and of the folders they imply.
  def paths!(paths)
    paths.each do |path|
      refuse!('bad_path', "#{path} is not a file a plan may hold") unless
        path.bytesize <= PlanLayout::MAX_PATH && PlanLayout.listed?(path) && PlanLayout.safe?(path)
    end
    seen = {}
    paths.each do |path|
      parts = path.split('/')
      (1..parts.size).each do |count|
        name = parts.first(count).join('/')
        here = [ name, count < parts.size ]
        before = seen[name.downcase]
        # A folder may come again as written; a file may not come twice.
        refuse!('repeated_path', "#{path} repeats a name, case aside") if before && !(before == here && here.last)

        seen[name.downcase] = here
      end
    end
    return if seen.size <= PlanLayout::MAX_ENTRIES

    refuse!('too_many_entries', "the file holds more than #{PlanLayout::MAX_ENTRIES} files and folders")
  end

  # The size is refused from the encoded length, before anything is decoded.
  def decode!(entry, room)
    data = entry['data']
    size = (data.bytesize / 4 * 3) - data[-2..].to_s.count('=')
    refuse!('contents_too_big', 'the files are over the size limit once decoded') if size > room

    bytes = data.unpack1('m0')
    refuse!('wrong_size', "#{entry['path']} is not the size it states") unless bytes.bytesize == entry['size']
    refuse!('wrong_hash', "#{entry['path']} does not match its hash") unless
      Digest::SHA256.hexdigest(bytes) == entry['sha256']

    bytes
  rescue ArgumentError
    refuse!('bad_base64', "#{entry['path']} is not strict base64")
  end

  def refuse!(reason, message, fix: EXPORT_AGAIN)
    raise Refused.new(reason, message, fix:)
  end

  # Mode 0600, and never in place of anything, a dangling link included.
  def write(path, text)
    made = false
    done = false
    File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
      made = true
      file.chmod(0o600)
      file.binmode.write(text)
    end
    done = true
  rescue Errno::EEXIST
    raise Refused.new('exists', "#{path} already exists and is not replaced", fix: 'move it, or pass --out FILE')
  rescue SystemCallError => e
    raise Refused.new('bad_out', "#{path} cannot be written (#{e.class.name})", fix: 'pass --out FILE')
  ensure
    File.delete(path) if made && !done
  end
end
