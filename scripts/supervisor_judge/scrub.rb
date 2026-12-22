# frozen_string_literal: true

require 'json'
require_relative '../cf_provider_registry'
require_relative '../cf_secret_store'
require_relative '../sensitive_terms'

class SupervisorJudge
  # The last step before text leaves the machine. In order: every enrolled cf
  # secret by exact value, then secret shapes, then the sensitive-term scan. A
  # term hit blocks the call (blocked_sensitive); it is never redacted and
  # sent. If any part cannot do its job the call is blocked (scrub_unavailable).
  module Scrub
    REDACTED = '[redacted]'
    SOURCE = __FILE__
    # Not secrets: the value-free record, and a file macOS drops into folders.
    NOT_KEYS = %w[meta.json .DS_Store].freeze
    MIN_PART = 8

    PATTERNS = [
      /-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----.*?(?:-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----|\z)/m,
      # The end of a key whose start was cut off.
      /(?:^[A-Za-z0-9+\/=]+[ \t]*\n)+-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----/,
      /\b(?:AKIA|ASIA|AROA|AIDA)[0-9A-Z]{16}\b(?:[^A-Za-z0-9\n]{1,5}[A-Za-z0-9\/+]{40}(?![A-Za-z0-9\/+]))?/,
      /\b(?:gh[pousr]_|github_pat_|glpat-|sk-|[srp]k_(?:live|test)_|whsec_|xox[a-z]-|xapp-|shp(?:at|ca|pa|ss)_|dop_v1_|GOCSPX-|ya29\.)[A-Za-z0-9._-]{8,}/,
      /\b(?:npm|hf|pypi|rubygems|sntrys|ATATT)[_-]?[A-Za-z0-9_-]{20,}(?<=\d)[A-Za-z0-9_-]*/,
      /\bSG\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/,
      /\bAIza[A-Za-z0-9_-]{20,}/,
      # An Azure client secret.
      /(?<![\w.~-])[\w.~-]{3}\dQ~[\w.~-]{20,}/,
      /\beyJ[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]+){1,2}/
    ].freeze

    # The rest keep the name and drop the value. WORD names a secret inside a
    # longer name (client_secret_v2); SHORT only as a whole part (DB_PASS).
    WORD = 'secret|token|passw(?:or)?d|pass[_ -]?(?:phrase|code)|credential|cookie|authorization|signature|mnemonic|' \
           '(?:api|access|private|account|shared|signing|encryption|client|master|service|license|auth)[_ -]?key|' \
           'connection[_ -]?string|session[_-]?(?:id|key)'
    SHORT = '(?:pass|pwd|pw|pin|otp|totp|seed|auth|sig|sid|dsn|creds?|2fa|mfa)(?![A-Za-z])'
    NAME = "(?:(?:#{WORD})[A-Za-z0-9_-]*|(?<![A-Za-z0-9])#{SHORT}|(?:pass|pwd)(?=\\\\*[\"']?\\s*[:=]))".freeze
    QUOTE = '\\\\*["\'`]'
    ODD = '(?=\S*[\d!@#$%^&*])'
    # "the token is expired": said of a secret, with nothing odd after it.
    STATE = '(?:not|missing|wrong|invalid|valid|empty|unset|set|required|optional|live|ready|read|sent|in|\w+ed)' \
            '(?=[\s,.;)]|\z)(?![^\n]*[\d!@#$%^&*"\'`:=])'
    KEEP_NAME = [
      # password: x, "secret": "x", DB_PASS=x, a YAML block. The value may hold
      # spaces, so it runs to the end of the line.
      /(#{NAME}(?:#{QUOTE})?[*_]{0,3}\s*(?:=>|:=|[:=])(?:[*_]{1,3}(?=\s))?\s*(?:[|>][+-]?[ \t]*\n\s*)?)(?!\s)[^\n]+/i,
      # the password for the db is x
      /(\b(?:#{WORD})s?(?:#{QUOTE})?(?:[ \t]+(?:for|of|on|in|at|to|from|we|i|you)(?:[ \t]+[a-z]+){0,3}?)?[ \t]+(?:is|was)[ \t]+)(?!#{STATE})[^\n]+/i,
      # --password x, password "x y", token abc123, the password Hunter!
      /((?<!\S)--?[\w-]*#{NAME}[ \t]+)(?!-)(?:"[^"\n]*"|'[^'\n]*'|\S+)/i,
      /(\b(?:#{WORD})[ \t]+(?:to[ \t]+)?)(?:#{QUOTE}[^"'`\n]+["'`]|#{ODD}\S+)/i,
      # pw x, creds a:x
      /(\bpw[ \t]+(?:is[ \t]+)?|\bcreds?[ \t]+(?=[^\s:]+:\S))\S+/i,
      # the pin is 4821, 2FA code 482913, "| password | x |"
      /(\b(?:pin|otp|totp)[ \t]+(?:is[ \t]+|was[ \t]+)?)(?=\S*\d)\S+/i,
      /(\b(?:2fa|mfa|t?otp|one[- ]time|verification|security|login|sms|auth\w*)[ \t]+code\b[^\n\d]{0,20})\d[\d -]*\d/i,
      /(\|[ \t]*[`*]*(?:[\w-]+[ \t]+){0,2}#{NAME}[`*]*[ \t]*\|[ \t]*)[^|\n]+/i,
      /(#{NAME}\t+)\S+/i,
      /(\bmachine[ \t]+\S+[ \t]+login[ \t]+\S+[ \t]+password[ \t]+)\S+/i,
      # curl -u user:x, mysql -px
      /((?<!\S)(?:-u|--user)[ \t=]*)["']?[^\s:]+:\S+/,
      /(\b(?:mysql\w*|mariadb|sshpass)\b[^\n]*?[ \t]-p[ \t]*)\S+/,
      /(\bBearer\s+)[A-Za-z0-9._~+\/=-]{6,}/i,
      /(\b[Bb]asic\s+)(?=[A-Za-z0-9+\/]*(?:[0-9=]|[a-z][A-Z]))[A-Za-z0-9+\/]{8,}={0,2}/,
      # Webhook URLs are secrets from the host on, and query values by name.
      %r{(https?://(?:hooks\.slack(?:-gov)?\.com|hooks\.zapier\.com|(?:\w+\.)?discord(?:app)?\.com/api/webhooks|[\w-]+\.webhook\.office\.com|api\.telegram\.org)/)\S+}i,
      /([?&](?:key|code|state|t|k|s|p|jwt|nonce|ticket|session|invite|hash|sv)=)[^\s&#"']+/i
    ].freeze
    # A password may hold "/" and "@", so the login runs to the last @.
    URL_LOGIN = %r{(://)(?:[^\s/@:]*:\S*|[^\s/@]+)@}
    SAID = /(?<!\S)(?=\S*[\d!@#$%^&*"'`-])\S+(?=\s+(?:is|was|as)\s+(?:the|my|your|our|its)\s+(?:\w+\s+)?(?:#{WORD}))/i

    CARD = /(?<![\w.-])[2-6]\d(?:[ -]?\d){11,17}(?![\w-])/

    # A long run of letters and digits. Runs made only of words, numbers and
    # short names like sha256 are paths and branch names, not secrets. A git SHA
    # is redacted too: it cannot be told from a key.
    LONG = /(?<![A-Za-z0-9+\/=_-])[A-Za-z0-9+\/=_-]{32,}/
    PLAIN = /\A(?:[A-Z]?[a-z]+|[A-Z]+|\d+|[a-z]{1,5}\d{1,3}[a-z]{0,3})?\z/

    # Keys the approval console stores whose text is ordinary: what a request is
    # for, not what proves it. Only for its files; any key not here is a secret.
    CONSOLE_DIR = 'approval'
    PLAIN_KEYS = %w[
      type step scope scope_list status action reason summary title label profile repo branch base files tag commit release_tags
      pr_url pr_title script_path base_url rp_id default_console created_at expires_at grant_expires_at autopilot_expires_at last_sync locked_until
    ].freeze
    # Files beside a saved request that hold a console's host name or a version.
    PLAIN_FILES = /\A[0-9a-f-]{36}\.(?:console|bundle)\z/

    module_function

    def call(text, project:)
      out, terms = begin
        [ redact(text), SensitiveTerms.load(cwd: project) ]
      rescue CannotJudge
        raise
      rescue StandardError => e
        raise unavailable(e.class.name), cause: nil
      end
      raise CannotJudge, 'blocked_sensitive' unless SensitiveTerms.matched([ text, out ], terms).empty?

      out
    end

    # Whole values, then shapes, then parts. Parts go last: one can be a plain
    # word such as a label, and taking it out of `password=x` first would hide
    # the x from the shapes.
    def redact(text)
      stored = secrets
      whole = stored.map(&:first)
      parts = stored.flat_map { |value, plain| parts(value, plain) }.uniq
      exact(patterns(exact(base64(text, whole | parts), whole)), parts)
    end

    # Removes each value's base64, plain or URL-safe, whatever follows it: only
    # the characters the value alone decides are matched, then the rest of the run.
    def base64(text, values)
      forms = values.select { |value| value.bytesize >= MIN_PART }.map { |value| [ value.byteslice(0, value.bytesize / 3 * 3) ].pack('m0') }
      forms |= forms.map { |form| form.tr('+/', '-_') }
      forms.empty? ? text : text.gsub(%r{(?:#{Regexp.union(forms).source})[A-Za-z0-9+/=_-]*}, REDACTED)
    end

    # Longest first, so a key that contains another is replaced whole.
    def exact(text, values)
      values.sort_by { |value| -value.length }.reduce(text) { |acc, value| acc.gsub(value, REDACTED) }
    end

    # Secret shapes only: no key store, no term list. For text that stays on this
    # machine too. Raises when the provider registry cannot be read.
    def patterns(text)
      # The shape plus any trailing key characters, so no tail is left behind.
      shapes = CfProviderRegistry.all.map { |p| Regexp.new("(?:#{p.key_shape})[A-Za-z0-9._-]*") }
      out = (PATTERNS + shapes).reduce(text) { |acc, regex| acc.gsub(regex, REDACTED) }
      out = out.gsub(URL_LOGIN) { "#{Regexp.last_match(1)}#{REDACTED}@" }.gsub(SAID, REDACTED)
      out = KEEP_NAME.reduce(out) { |acc, regex| acc.gsub(regex) { "#{Regexp.last_match(1)}#{REDACTED}" } }
      out = out.gsub(CARD) { |run| luhn?(run) ? REDACTED : run }
      out.gsub(LONG) { |run| random?(run) ? REDACTED : run }
    end

    def luhn?(run)
      run.scan(/\d/).reverse.each_with_index.sum { |digit, i| i.odd? ? (digit.to_i * 2).digits.sum : digit.to_i }.modulo(10).zero?
    end

    def random?(run) = run.match?(/[A-Za-z]/) && run.match?(/\d/) && !run.split(%r{[+/=_-]}).all?(PLAIN)

    # [value, plain keys] for every secret at every enrollment level, whether or not the registry still
    # knows its provider. A level holds key files, and folders other cf tools
    # keep there: staged/ (secret intake) and approval/ (the approval console).
    # Reads strictly: a level, record or key that cannot be read raises instead
    # of being skipped.
    def secrets
      root = CfSecretStore.root
      return [] unless File.exist?(root)

      Dir.children(root).map { |name| File.join(root, name) }.select { |dir| File.directory?(dir) }.flat_map do |dir|
        folders, files = (Dir.children(dir) - NOT_KEYS).partition { |name| File.directory?(File.join(dir, name)) }
        check_enrolled(dir, files)
        raise unavailable('a key file is a folder') if CfProviderRegistry.all.any? { |provider| folders.include?(provider.key_file) }

        files.map { |name| [ read(File.join(dir, name)), [] ] } +
          folders.flat_map { |name| nested(File.join(dir, name), name == CONSOLE_DIR ? PLAIN_KEYS : []) }
      end.uniq
    end

    # A provider recorded as enrolled whose key file is gone is a key we cannot
    # look for. One this registry does not know has no file name to check; its
    # key is still read with the rest.
    def check_enrolled(dir, files)
      path = File.join(dir, 'meta.json')
      return unless File.exist?(path)

      enrolled = JSON.parse(File.read(path)).fetch('enrolled', nil) || {}
      known = CfProviderRegistry.all.select { |provider| enrolled.key?(provider.name) }
      raise unavailable('an enrolled key file is missing') unless known.all? { |provider| files.include?(provider.key_file) }
    end

    def read(path)
      value = File.read(path, encoding: 'UTF-8').strip
      raise unavailable('an enrolled key file is empty') if value.empty?

      value
    end

    # Files under a folder. Empty ones are lock files. A line that is not UTF-8
    # cannot appear in the text, so only that line is left out; a short binary
    # file such as a seed is also looked for as it is usually written out.
    def nested(dir, plain)
      Dir.children(dir).sort.flat_map do |name|
        path = File.join(dir, name)
        next nested(path, plain) if File.directory?(path)
        next [] unless File.file?(path) && name != '.DS_Store' && !(plain.any? && name.match?(PLAIN_FILES))

        bytes = File.binread(path)
        text = bytes.lines.map { |line| line.force_encoding('UTF-8') }.select(&:valid_encoding?).join.strip
        written = bytes.bytesize.between?(MIN_PART, 64) && !bytes.dup.force_encoding('UTF-8').valid_encoding? ? encodings(bytes) : []
        [ text, *written ].reject(&:empty?).map { |value| [ value, plain ] }
      end
    end

    def encodings(bytes)
      base32 = bytes.unpack1('B*').scan(/.{1,5}/).map { |bits| [ *'A'..'Z', *'2'..'7' ][bits.ljust(5, '0').to_i(2)] }.join
      base64 = [ bytes ].pack('m0').delete('=')
      [ bytes.unpack1('H*'), bytes.unpack1('H*').upcase, base32, base64, base64.tr('+/', '-_') ]
    end

    # What a log could show of a longer value: each line (a PEM body), or for
    # JSON and JSON lines each string. Under MIN_PART it is an ordinary word or
    # counter. A PEM header is no secret, and other keys are found by it.
    def parts(value, plain)
      whole = json(value)
      found = whole ? strings(whole, plain) : value.lines.map(&:strip).flat_map { |line| (doc = json(line)) ? strings(doc, plain) : [ line ] }
      found.reject { |part| part.length < MIN_PART || part.start_with?('-----') }
    end

    def json(text)
      JSON.parse(text) if text.start_with?('{', '[')
    rescue JSON::ParserError
      nil
    end

    # Every string not directly under a plain key. A request body is JSON kept
    # as a string, and credentials are stored under their id.
    def strings(value, plain)
      case value
      when Hash
        value.flat_map do |key, child|
          ids = key.match?(/\A[a-z][a-z0-9_]*\z/) ? [] : [ key ]
          child = Array(child).grep_v(String) if plain.include?(key) && !child.is_a?(Hash)
          ids + strings(child, plain)
        end
      when Array then value.flat_map { |child| strings(child, plain) }
      when String then (doc = json(value)) ? strings(doc, plain) : value.lines.map(&:strip)
      else []
      end
    end

    def unavailable(detail) = CannotJudge.new('scrub_unavailable', detail: detail)
  end
end
