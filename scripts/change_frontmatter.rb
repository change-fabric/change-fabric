#!/usr/bin/env ruby
# frozen_string_literal: true

require 'yaml'

# Splits the leading `---\n...\n---\n` YAML frontmatter off a CHANGE.md and
# returns it as a hash. CHANGE.md is the single change-fabric file: its
# frontmatter carries both `change_config:` (the mechanical target-app details)
# and `change_policy:` (the merge-gate policy), with the prose body below as the
# human governance FAQ. Both the config loader and the policy reader parse the
# same block through here so the split lives in one place.
#
# Fail-soft: a missing or malformed frontmatter yields an empty hash rather than
# raising, since the policy reader runs inside a hook and must never crash. The
# config loader layers its own stricter "no change_config block" error on top.
# The one exception is a file over MAX_BYTES, which raises TooLarge: the YAML
# parser cannot be interrupted, a crafted large file takes minutes, and a hook
# that times out does not block. Reading it as empty would read as ungoverned.
module ChangeFrontmatter
  MAX_BYTES = 256 * 1024

  class TooLarge < StandardError; end

  PATTERN = /\A---\s*\n(.*?\n)---\s*\n/m

  module_function

  def check_size!(bytes)
    raise TooLarge, "#{bytes} bytes is over the #{MAX_BYTES} byte limit" if bytes > MAX_BYTES
  end

  # `strict` raises on a YAML syntax error instead of reading it as empty.
  def parse(text, strict: false)
    check_size!(text.to_s.bytesize)
    match = text.to_s.match(PATTERN)
    front = match && YAML.safe_load(match[1])
    front.is_a?(Hash) ? front : {}
  rescue Psych::SyntaxError
    raise if strict

    {}
  end

  def parse_file(path)
    return {} unless File.exist?(path)

    check_size!(File.size(path))
    parse(File.read(path))
  rescue SystemCallError
    {}
  end
end
