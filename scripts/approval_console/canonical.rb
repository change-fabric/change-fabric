# frozen_string_literal: true

require 'digest'
require 'json'
require 'time'

module ApprovalConsole
  # The canonical approval body: a JSON object with recursively sorted keys, no
  # insignificant whitespace and UTF-8 text. The WebAuthn challenge is the raw
  # SHA-256 of this exact string, so the authenticator signs a commitment to
  # everything the approver was shown. `validate` is the single definition of
  # a well-formed body; the verifier refuses anything that is not byte-for-byte
  # the canonical rendering of a valid one.
  module Canonical
    class Invalid < StandardError; end

    VERSION = 1
    TYPES = %w[step override prod-op carve-out money release run-script grant autopilot bundle].freeze
    SCOPES = %w[merge tag].freeze
    MAX_LIFETIME = 3600
    # A carve-out signs its whole file list. The client and the Lambda share
    # this ceiling: 3000 paths of about 200 bytes, JSON-encoded twice (the body
    # is a string inside the request JSON), is about 620 KB, so 1 MiB leaves
    # headroom and stays far under the 6 MB Function URL limit.
    MAX_FILES = 3000
    MAX_REQUEST_BYTES = 1024 * 1024
    # The console stores the body in one DynamoDB item (400 KB cap) and keeps
    # it again in the approved proof, so a body over this is refused at build
    # time, on the client, before anything is sent or stored.
    MAX_CANONICAL_BYTES = 300_000
    UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
    SHA = /\A[0-9a-f]{40}\z/
    TIME = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/
    COMMON = %w[v type machine_id repo sha profile request_id created_at expires_at].freeze
    PER_TYPE = {
      'step' => %w[items],
      'override' => %w[reason],
      'prod-op' => %w[summary argv],
      'money' => %w[summary argv],
      'carve-out' => %w[summary pr_url pr_title base files],
      'release' => %w[tag commit],
      'run-script' => %w[script_sha256 script_path script_text title account],
      'grant' => %w[summary scope_list grant_expires_at],
      'autopilot' => %w[summary scope_list autopilot_expires_at],
      'bundle' => %w[summary children]
    }.freeze
    # A bundle attaches already-pending requests so one passkey assertion can
    # stand behind them. BUNDLABLE is an allow list: grant, autopilot and
    # override are standing or unlocking receipts (never batched), money and
    # prod-op are never batched, step has no bundle caller, and a bundle does
    # not nest.
    BUNDLE_MAX_CHILDREN = 20
    BUNDLABLE = %w[carve-out release run-script].freeze
    BUNDLE_CHILD_KEYS = %w[body_sha256 request_id type].freeze
    SHA256 = /\A[0-9a-f]{64}\z/
    SELECTION_VERSION = 1
    # A grant is a standing permission, not a one-shot act: the request window
    # stays short (MAX_LIFETIME) but the signed grant_expires_at may run up to
    # three days past creation. The expiry is signed, so it cannot be widened.
    GRANT_MAX_LIFETIME = 72 * 3600
    GRANT_MAX_SCOPES = 16
    GRANT_SCOPE = /\A[a-z][a-z0-9_]{0,39}\z/
    # Autopilot is a standing receipt like a grant, bound to one repo and one
    # machine: until its signed end it relaxes the listed approval gates, never
    # the locked core (change_autopilot.rb). It is not a merge mode.
    AUTOPILOT_MAX_LIFETIME = GRANT_MAX_LIFETIME
    AUTOPILOT_GATES = %w[carve_out carve_out_locked host_daemon prod release review run_script sensitive_term].freeze
    # carve_out covers carve-out PRs that touch no locked path; carve_out_locked
    # covers the guards, CHANGE.md, the autopilot and the console code. The
    # locked gate stands alone in its window and has a short signed ceiling.
    # Until the guards ask for it (a later phase) a window that lists it waives
    # nothing new.
    LOCKED_GATE = 'carve_out_locked'
    AUTOPILOT_GATE_MAX_LIFETIME = { LOCKED_GATE => 86_400 }.freeze
    # Tag families a release scope may be narrowed to. `image` is never one:
    # image/v* tags stay per-tag, human-pushed.
    RELEASE_TAG_FAMILY = /\A[a-z][a-z0-9_-]{0,39}\z/
    RELEASE_TAGS_MAX = 8
    # A run-script receipt is single-use and good for 15 minutes; the body
    # carries the whole script so the phone shows exactly the bytes that run.
    RUN_SCRIPT_LIFETIME = 900
    MAX_SCRIPT_BYTES = 200_000
    ACCOUNT = /\A\d{12}\z/
    # Fields a body may omit: an override with no scope unlocks both the merge
    # and the tag guard; with one, only that guard. Absent equals nil when a
    # verifier compares a body to its expected context.
    OPTIONAL = { 'override' => %w[scope], 'autopilot' => %w[release_tags], 'carve-out' => %w[patch_sha256] }.freeze
    UNVERIFIED = 'unverified-'

    module_function

    def sort(value)
      case value
      when Hash then value.to_h { |key, item| [ key.to_s, sort(item) ] }.sort.to_h
      when Array then value.map { |item| sort(item) }
      when Symbol then value.to_s
      else value
      end
    end

    def serialize(value) = JSON.generate(sort(value))

    # True when the bytes are valid UTF-8, the only encoding a body may use.
    def utf8?(string) = string.is_a?(String) && string.dup.force_encoding(Encoding::UTF_8).valid_encoding?

    def challenge(body) = Digest::SHA256.digest(body.to_s.b)

    def body_sha256(body) = Digest::SHA256.hexdigest(body.to_s.b)

    # The same digest ChangeTrust.digest gives a step definition, so a body's
    # item digest is recomputed from its `fields` rather than trusted.
    def step_digest(fields)
      hex = Digest::SHA256.hexdigest(serialize(fields))
      fields.is_a?(Hash) && fields['files_error'] ? "#{UNVERIFIED}#{hex}" : hex
    end

    # Builds and returns the canonical body string. Item digests are computed
    # here from `fields`; callers pass only step, fields and base_fields.
    def build(attrs)
      body = attrs.to_h { |key, value| [ key.to_s, value ] }
      body['v'] = VERSION
      body['profile'] = nil unless body.key?('profile')
      body['items'] = body['items'].map { |item| with_digest(item) } if body['items'].is_a?(Array)
      errors = validate(sort(body))
      raise Invalid, errors.join('; ') unless errors.empty?

      serialize(body)
    end

    def with_digest(item)
      entry = item.to_h { |key, value| [ key.to_s, value ] }
      entry['base_fields'] = nil unless entry.key?('base_fields')
      entry['digest'] = step_digest(entry['fields'])
      entry
    end

    # Parses a canonical body string. Raises Invalid for malformed JSON, a
    # non-canonical rendering, or a body that fails `validate`.
    def parse(string)
      raise Invalid, 'body is not valid UTF-8' unless Canonical.utf8?(string)

      body = JSON.parse(string.to_s)
      raise Invalid, 'body is not a JSON object' unless body.is_a?(Hash)
      raise Invalid, 'body is not in canonical form' unless serialize(body) == string

      errors = validate(body)
      raise Invalid, errors.join('; ') unless errors.empty?

      body
    rescue JSON::ParserError, JSON::GeneratorError => e
      raise Invalid, "body is not valid JSON: #{e.message}"
    end

    def validate(body)
      type = body['type']
      return [ "unknown type #{type.inspect}" ] unless TYPES.include?(type)

      errors = []
      required = COMMON + PER_TYPE.fetch(type)
      allowed = required + OPTIONAL.fetch(type, [])
      errors << "unexpected fields: #{(body.keys - allowed).sort.join(', ')}" unless (body.keys - allowed).empty?
      errors << "missing fields: #{(required - body.keys).sort.join(', ')}" unless (required - body.keys).empty?
      errors.concat(size_errors(body))
      errors.concat(common_errors(body))
      errors.concat(payload_errors(type, body))
      errors
    end

    def size_errors(body)
      bytes = serialize(body).bytesize
      return [] if bytes <= MAX_CANONICAL_BYTES

      files = body['files'].is_a?(Array) ? " (#{body['files'].size} files)" : ''
      [ "body is #{bytes} bytes#{files}, over the #{MAX_CANONICAL_BYTES}-byte limit; split the change into smaller PRs" ]
    end

    def common_errors(body)
      errors = []
      errors << "unsupported version #{body['v'].inspect}" unless body['v'] == VERSION
      errors << 'machine_id is not a uuid' unless body['machine_id'].to_s.match?(UUID)
      errors << 'request_id is not a uuid' unless body['request_id'].to_s.match?(UUID)
      errors << 'sha is not 40 lowercase hex' unless body['sha'].to_s.match?(SHA)
      errors << 'repo is empty' unless nonempty?(body['repo'])
      errors << 'profile must be a string or null' unless body['profile'].nil? || nonempty?(body['profile'])
      errors.concat(lifetime_errors(body))
    end

    def lifetime_errors(body)
      created = parse_time(body['created_at'])
      expires = parse_time(body['expires_at'])
      return [ 'created_at and expires_at must be UTC ISO 8601 (YYYY-MM-DDTHH:MM:SSZ)' ] unless created && expires
      return [ 'expires_at must be after created_at' ] unless expires > created
      return [ "lifetime exceeds #{MAX_LIFETIME} seconds" ] if expires - created > MAX_LIFETIME

      []
    end

    def parse_time(value)
      return nil unless value.is_a?(String) && value.match?(TIME)

      Time.iso8601(value)
    rescue ArgumentError
      nil
    end

    def payload_errors(type, body)
      case type
      when 'step' then item_errors(body['items'])
      when 'override' then override_errors(body)
      when 'carve-out' then carve_out_errors(body)
      when 'release' then release_errors(body)
      when 'run-script' then run_script_errors(body)
      when 'grant' then grant_errors(body)
      when 'autopilot' then autopilot_errors(body)
      when 'bundle' then bundle_errors(body)
      else summary_errors(body) + argv_errors(body['argv'])
      end
    end

    def bundle_errors(body)
      errors = summary_errors(body)
      children = body['children']
      unless children.is_a?(Array) && children.size.between?(1, BUNDLE_MAX_CHILDREN) && children.all? { |child| child_entry?(child) }
        return errors << "children must be 1 to #{BUNDLE_MAX_CHILDREN} objects of exactly #{BUNDLE_CHILD_KEYS.join(', ')} with a bundlable type"
      end
      errors << 'children must have unique body_sha256 values' unless children.map { |c| c['body_sha256'] }.uniq.size == children.size
      errors << 'children must have unique request_id values' unless children.map { |c| c['request_id'] }.uniq.size == children.size
      errors
    end

    def child_entry?(child)
      child.is_a?(Hash) && child.keys.sort == BUNDLE_CHILD_KEYS && child['body_sha256'].to_s.match?(SHA256) &&
        child['request_id'].to_s.match?(UUID) && BUNDLABLE.include?(child['type'])
    end

    # The statement a bundle assertion signs: the bundle body's hash and the
    # sorted child hashes selected on the page. Canonical JSON, like a body.
    def selection(bundle_body, hashes)
      serialize('bundle_sha256' => body_sha256(bundle_body), 'selected' => Array(hashes).uniq.sort, 'v' => SELECTION_VERSION).tap { |s| parse_selection(s) }
    end

    # Parses and validates a selection string; raises Invalid.
    def parse_selection(string)
      raise Invalid, 'selection is not valid UTF-8' unless utf8?(string)

      data = JSON.parse(string)
      raise Invalid, 'selection is not a JSON object' unless data.is_a?(Hash)
      raise Invalid, 'selection is not in canonical form' unless serialize(data) == string

      errors = selection_errors(data)
      raise Invalid, errors.join('; ') unless errors.empty?

      data
    rescue JSON::ParserError, JSON::GeneratorError => e
      raise Invalid, "selection is not valid JSON: #{e.message}"
    end

    def selection_errors(data)
      errors = []
      errors << 'selection has unexpected or missing fields' unless data.keys.sort == %w[bundle_sha256 selected v]
      errors << "unsupported selection version #{data['v'].inspect}" unless data['v'] == SELECTION_VERSION
      errors << 'selection bundle_sha256 must be 64 lowercase hex' unless data['bundle_sha256'].to_s.match?(SHA256)
      picked = data['selected']
      ok = picked.is_a?(Array) && picked.size.between?(1, BUNDLE_MAX_CHILDREN) && picked.all? { |h| h.is_a?(String) && h.match?(SHA256) } && picked == picked.uniq.sort
      errors << 'selected must be a sorted, unique, non-empty array of body hashes' unless ok
      errors
    end

    def override_errors(body)
      errors = nonempty?(body['reason']) ? [] : [ 'reason is empty' ]
      errors << "scope must be one of #{SCOPES.join(', ')}" if body.key?('scope') && !SCOPES.include?(body['scope'])
      errors
    end

    def carve_out_errors(body)
      errors = summary_errors(body)
      errors << 'pr_url is not an https URL' unless body['pr_url'].to_s.match?(%r{\Ahttps://\S+\z})
      errors << 'pr_title is empty' unless nonempty?(body['pr_title'])
      errors << 'base is empty' unless nonempty?(body['base'])
      files = body['files']
      errors << "files must be a sorted, unique array of at most #{MAX_FILES} non-empty strings" unless files.is_a?(Array) && files.size <= MAX_FILES && files.all? { |f| nonempty?(f) } && files == files.uniq.sort
      errors << 'patch_sha256 must be 64 lowercase hex' if body.key?('patch_sha256') && !body['patch_sha256'].to_s.match?(/\A[0-9a-f]{64}\z/)
      errors
    end

    def release_errors(body)
      errors = []
      errors << 'tag is empty' unless nonempty?(body['tag'])
      errors << 'commit must equal sha' unless body['commit'] == body['sha']
      errors
    end

    def run_script_errors(body)
      errors = []
      text = body['script_text']
      errors << 'script_text must be non-empty text' unless nonempty?(text)
      errors << "script_text is over #{MAX_SCRIPT_BYTES} bytes" if text.is_a?(String) && text.bytesize > MAX_SCRIPT_BYTES
      errors << 'script_sha256 does not match script_text' unless text.is_a?(String) && body['script_sha256'] == Digest::SHA256.hexdigest(text.b)
      errors << 'script_path is empty' unless nonempty?(body['script_path'])
      errors << 'title is empty' unless nonempty?(body['title'])
      errors << 'account must be a 12-digit AWS account id or null' unless body['account'].nil? || body['account'].to_s.match?(ACCOUNT)
      errors.concat(script_lifetime_errors(body))
    end

    def grant_errors(body)
      errors = summary_errors(body)
      scopes = body['scope_list']
      ok = scopes.is_a?(Array) && !scopes.empty? && scopes.size <= GRANT_MAX_SCOPES &&
           scopes.all? { |scope| scope.is_a?(String) && scope.match?(GRANT_SCOPE) } && scopes == scopes.uniq.sort
      errors << "scope_list must be a sorted, unique array of 1 to #{GRANT_MAX_SCOPES} lowercase action names" unless ok
      errors.concat(standing_expiry_errors(body, 'grant_expires_at', GRANT_MAX_LIFETIME, 'a grant'))
    end

    def autopilot_errors(body)
      errors = summary_errors(body)
      gates = body['scope_list']
      ok = gates.is_a?(Array) && !gates.empty? && gates.all? { |gate| AUTOPILOT_GATES.include?(gate) } && gates == gates.uniq.sort
      errors << "scope_list must be a sorted, unique, non-empty subset of #{AUTOPILOT_GATES.join(', ')}" unless ok
      errors.concat(standing_expiry_errors(body, 'autopilot_expires_at', AUTOPILOT_MAX_LIFETIME, 'an autopilot'))
      errors.concat(locked_gate_errors(body, gates)) if ok
      errors.concat(release_tags_errors(body, gates)) if body.key?('release_tags')
      errors
    end

    # A gate with a short ceiling stands alone and its window is capped.
    def locked_gate_errors(body, gates)
      return [] unless gates.include?(LOCKED_GATE)

      errors = []
      errors << "#{LOCKED_GATE} must be requested on its own" unless gates == [ LOCKED_GATE ]
      created = parse_time(body['created_at'])
      expiry = parse_time(body['autopilot_expires_at'])
      max = AUTOPILOT_GATE_MAX_LIFETIME.fetch(LOCKED_GATE)
      errors << "#{LOCKED_GATE} lasts at most #{max / 3600} hours" if created && expiry && expiry - created > max
      errors
    end

    def release_tags_errors(body, gates)
      tags = body['release_tags']
      ok = tags.is_a?(Array) && tags.size.between?(1, RELEASE_TAGS_MAX) && tags.all? { |tag| tag.is_a?(String) && tag.match?(RELEASE_TAG_FAMILY) && tag != 'image' } &&
           tags == tags.uniq.sort
      errors = []
      errors << "release_tags must be a sorted, unique array of 1 to #{RELEASE_TAGS_MAX} tag family names, never image" unless ok
      errors << 'release_tags is valid only when scope_list includes release' unless gates.is_a?(Array) && gates.include?('release')
      errors
    end

    # The signed end of a standing receipt (grant or autopilot): after the
    # request window closes and at most `max` seconds after creation.
    def standing_expiry_errors(body, field, max, noun)
      created = parse_time(body['created_at'])
      expires = parse_time(body['expires_at'])
      expiry = parse_time(body[field])
      return [ "#{field} must be UTC ISO 8601 (YYYY-MM-DDTHH:MM:SSZ)" ] unless expiry
      return [] unless created && expires
      return [ "#{field} must be after the request expires_at" ] unless expiry > expires
      return [ "#{noun} lifetime exceeds #{max} seconds" ] if expiry - created > max

      []
    end

    def script_lifetime_errors(body)
      created = parse_time(body['created_at'])
      expires = parse_time(body['expires_at'])
      return [] unless created && expires && expires - created > RUN_SCRIPT_LIFETIME

      [ "a run-script lifetime exceeds #{RUN_SCRIPT_LIFETIME} seconds" ]
    end

    def summary_errors(body) = nonempty?(body['summary']) ? [] : [ 'summary is empty' ]

    def argv_errors(argv)
      ok = argv.is_a?(Array) && !argv.empty? && argv.all? { |arg| arg.is_a?(String) }
      ok ? [] : [ 'argv must be a non-empty array of strings' ]
    end

    def item_errors(items)
      return [ 'items must be a non-empty array' ] unless items.is_a?(Array) && !items.empty?

      items.flat_map do |item|
        next [ 'item is not an object' ] unless item.is_a?(Hash)

        errors = []
        errors << 'item step is empty' unless nonempty?(item['step'])
        errors << 'item is missing base_fields' unless item.key?('base_fields')
        errors << 'item fields must be an object' unless item['fields'].is_a?(Hash)
        errors << 'item digest does not match its fields' unless item['fields'].is_a?(Hash) && item['digest'] == step_digest(item['fields'])
        base = item['base_fields']
        errors << 'item base_fields must be an object or null' unless base.nil? || base.is_a?(Hash)
        errors
      end
    end

    def nonempty?(value) = value.is_a?(String) && !value.strip.empty?
  end
end
