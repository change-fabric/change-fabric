# frozen_string_literal: true

require 'json'
require 'time'
require_relative 'plan_layout'
require_relative 'sensitive_terms'

# The one file a plan travels in: a cf.plan.bundle/1 JSON document. This module
# holds what export asks of the plan's texts and writes the file. A link or an
# absolute home path stops it. Private details are only listed, by file, line
# and kind, and the matched text is never returned.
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
