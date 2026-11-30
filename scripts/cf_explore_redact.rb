# frozen_string_literal: true

require 'uri'

# The exploratory engine's evidence policy, Ruby half. The session daemon
# (cf_explore_cdp.js) applies the same rules when it captures; this module
# applies them again to everything the bundle writer turns into text, so a
# bundle built by `recover` from files on disk is as clean as one built live.
#
# What it removes: values of password, token, card and SSN-shaped fields, the
# values of secret-named query parameters (`token`, `code`, `key`, `secret`,
# `session`, `sig`, plus the charter's `redact_params`), bearer tokens,
# Authorization and Cookie header text, and it truncates every free-text field
# to 512 bytes. Request and response headers and bodies are never kept at all.
module CfExploreRedact
  SECRET_PARAMS = %w[token code key secret session sig].freeze
  TEXT_LIMIT = 512
  MARK = 'redacted'
  FIELD_NAME = /(pass|secret|token|card|ssn|cvv|cvc)/i
  SSN = /\b\d{3}-\d{2}-\d{4}\b/
  CARD = /\b\d(?:[ -]?\d){12,18}\b/
  BEARER = /\b(Bearer|Basic)\s+[A-Za-z0-9._~+\/=-]{6,}/i
  HEADER_LINE = /\b(Authorization|Proxy-Authorization|Cookie|Set-Cookie|X-Api-Key)\s*[:=]\s*[^\r\n]*/i
  URL = %r{https?://(?:\[[0-9A-Fa-f:.]+\])?[^\s)>\]"'<]*}
  BARE_PARAM = /(?<=[?&;\s])([A-Za-z0-9_.-]+)=([^&\s"'<>]+)/

  module_function

  def secret_param?(name, extra = [])
    key = name.to_s.downcase
    (SECRET_PARAMS + Array(extra).map { |item| item.to_s.downcase }).any? do |secret|
      key == secret || key.end_with?("_#{secret}", "-#{secret}")
    end
  end

  # A URL with the values of secret-named query parameters replaced. Anything
  # that does not parse as a URL is returned as it came; `text` scrubs those.
  def url(raw, extra: [])
    uri = URI.parse(raw.to_s)
    if uri.query
      pairs = URI.decode_www_form(uri.query).map { |key, value| [ key, secret_param?(key, extra) ? MARK : value ] }
      uri.query = URI.encode_www_form(pairs)
    end
    # A fragment such as an OAuth callback's #access_token=... is scrubbed
    # whether or not the URL has a query string.
    uri.fragment = nil if uri.fragment.to_s.match?(/token|code|key|secret|sig|pass|auth/i)
    uri.to_s
  rescue URI::InvalidURIError, ArgumentError
    raw.to_s
  end

  # Free text with every secret shape removed, then truncated.
  def text(raw, extra: [], limit: TEXT_LIMIT)
    out = raw.to_s.dup
    out.gsub!(HEADER_LINE) { "#{Regexp.last_match(1)}: [#{MARK}]" }
    out.gsub!(BEARER) { "#{Regexp.last_match(1)} [#{MARK}]" }
    out.gsub!(URL) { |match| url_in_text(match, extra) }
    out.gsub!(BARE_PARAM) { secret_param?(Regexp.last_match(1), extra) ? "#{Regexp.last_match(1)}=#{MARK}" : Regexp.last_match(0) }
    out.gsub!(SSN, "[#{MARK}]")
    out.gsub!(CARD, "[#{MARK}]")
    truncate(out, limit)
  end

  def url_in_text(match, extra)
    trailing = match[/[.,;:]+\z/].to_s
    "#{url(match.delete_suffix(trailing), extra: extra)}#{trailing}"
  end

  def truncate(text, limit)
    return text if text.bytesize <= limit

    "#{text.byteslice(0, limit).scrub('')}..."
  end

  # A name that says the field holds a secret.
  def sensitive_name?(name) = name.to_s.match?(FIELD_NAME)

  # Console-error and failed-request records as they are kept in a bundle: only
  # the known keys, each scrubbed. Headers, cookies and bodies are dropped.
  def record(row, extra: [])
    return {} unless row.is_a?(Hash)

    out = {}
    out['kind'] = text(row['kind'], extra: extra, limit: 32) if row['kind']
    out['text'] = text(row['text'], extra: extra) if row['text']
    out['url'] = text(url(row['url'], extra: extra), extra: extra) if row['url']
    out['status'] = row['status'].to_i if row['status']
    out['error'] = text(row['error'], extra: extra, limit: 128) if row['error']
    out
  end
end
