# frozen_string_literal: true

require 'base64'
require 'json'
require 'openssl'
require 'time'
require_relative 'test_shards'

# Receipt for a full-suite run on a remote runner, and its verifier.
#
# A remote runner signs a receipt over the canonical JSON of every field but
# 'sig' (keys sorted at every depth, no whitespace, UTF-8) with an ECDSA P-256
# key, SHA-256 digest, DER signature in base64. `verify` returns a list of
# problems; an empty list means the receipt proves a passing full suite at the
# given head under the given policy. Nothing accepts receipts yet: the merge
# guard loads this and the CHANGE.md pin list land in a later carve-out.
module ChangeRemoteReceipt
  module_function

  VERSION = 1
  OBLIGATION = 'full-suite'
  RUNNERS = %w[codebuild ec2].freeze
  HEX40 = /\A[0-9a-f]{40}\z/
  DIGEST = /\Asha256:[0-9a-f]{64}\z/
  # A receipt older than this, measured from ended_at, no longer counts.
  MAX_AGE_S = 24 * 3600
  # Most shards a receipt may claim. Bounds the work an unverified spec can ask for.
  MAX_SHARDS = 64

  REQUIRED = %w[v obligation repo sha tree base_sha policy_digest runner run_ref image_digest env shards
                result started_at ended_at key_id sig].freeze

  class Error < StandardError; end

  # JSON text to a receipt hash. Raises Error on anything that is not a JSON
  # object carrying every required field.
  def parse(json)
    data = JSON.parse(json)
    raise Error, 'receipt is not a JSON object' unless data.is_a?(Hash)

    missing = REQUIRED - data.keys
    raise Error, "receipt missing #{missing.join(', ')}" unless missing.empty?

    data
  rescue JSON::ParserError => e
    raise Error, "receipt is not JSON: #{e.message}"
  end

  # The signed bytes: the receipt without 'sig', keys sorted, no whitespace.
  def canonical(receipt)
    JSON.generate(sorted(receipt.except('sig')))
  end

  def sorted(value)
    case value
    when Hash then value.keys.sort.to_h { |k| [ k, sorted(value[k]) ] }
    when Array then value.map { |v| sorted(v) }
    else value
    end
  end

  # pins: [{'key_id' => ..., 'public_key_pem' => ...}]; allowlist: [file, test]
  # pairs; file_count: test files in the manifest at the head.
  def verify(receipt, pins:, sha:, policy_digest:, file_count:, allowlist: TestShards.allowlist, now: Time.now)
    return [ 'receipt is not an object' ] unless receipt.is_a?(Hash)
    return [ "unsupported receipt version #{receipt['v'].inspect}" ] unless receipt['v'] == VERSION

    # An unsigned or badly signed receipt stops here, so its other fields never
    # reach the field and shard checks.
    problems = signature_problems(receipt, pins)
    return problems unless problems.empty?

    problems.concat(field_problems(receipt, sha, policy_digest))
    problems.concat(time_problems(receipt, now))
    problems.concat(shard_problems(receipt['shards'], file_count, allowlist))
    problems
  end

  def signature_problems(receipt, pins)
    pin = Array(pins).find { |p| p['key_id'] == receipt['key_id'] }
    return [ "key_id not pinned: #{receipt['key_id']}" ] unless pin

    key = OpenSSL::PKey.read(pin['public_key_pem'])
    sig = Base64.strict_decode64(receipt['sig'].to_s)
    key.verify('SHA256', sig, canonical(receipt)) ? [] : [ 'signature does not verify' ]
  rescue ArgumentError, OpenSSL::PKey::PKeyError
    [ 'signature does not verify' ]
  end

  def field_problems(receipt, sha, policy_digest)
    problems = []
    problems << "sha #{receipt['sha']} is not the head #{sha}" unless receipt['sha'] == sha
    %w[sha tree base_sha].each { |k| problems << "#{k} is not 40 hex" unless HEX40.match?(receipt[k].to_s) }
    problems << "obligation is #{receipt['obligation'].inspect}" unless receipt['obligation'] == OBLIGATION
    problems << 'policy digest does not match the base' unless receipt['policy_digest'] == policy_digest
    problems << 'image_digest is malformed' unless DIGEST.match?(receipt['image_digest'].to_s)
    problems << "runner #{receipt['runner'].inspect} unknown" unless RUNNERS.include?(receipt['runner'])
    problems << "result is #{receipt['result'].inspect}" unless receipt['result'] == 'PASS'
    problems
  end

  def time_problems(receipt, now)
    started = Time.iso8601(receipt['started_at'].to_s)
    ended = Time.iso8601(receipt['ended_at'].to_s)
    return [ 'ended_at is before started_at' ] if ended < started
    return [ 'ended_at is in the future' ] if ended > now
    return [ "receipt expired: ended #{receipt['ended_at']}" ] if now - ended > MAX_AGE_S

    []
  rescue ArgumentError
    [ 'started_at or ended_at is not ISO 8601' ]
  end

  def shard_problems(shards, file_count, allowlist)
    return [ 'shards is empty or not a list' ] unless shards.is_a?(Array) && !shards.empty?
    return [ 'a shard is not an object' ] unless shards.all?(Hash)

    problems = spec_problems(shards.map { |s| s['spec'] })
    problems.concat(shards.flat_map { |s| one_shard(s, allowlist) })
    runs = shards.sum { |s| s['runs'].is_a?(Integer) ? s['runs'] : 0 }
    problems << "shards ran #{runs}, floor #{TestShards::MIN_RUNS}" if runs < TestShards::MIN_RUNS
    loaded = shards.sum { |s| s['files_loaded'].is_a?(Integer) ? s['files_loaded'] : 0 }
    problems << "shards loaded #{loaded} files, manifest has #{file_count}" unless loaded == file_count
    problems
  end

  # The specs must be N/M with one shared M of at most MAX_SHARDS, distinct,
  # and cover 1..M exactly. M is bounded before anything is sized by it.
  def spec_problems(specs)
    parsed = specs.map { |spec| %r{\A(\d+)/(\d+)\z}.match(spec.to_s)&.captures&.map(&:to_i) }
    return [ "shard specs malformed: #{specs.inspect}" ] if parsed.any?(nil)

    totals = parsed.map(&:last).uniq
    return [ "shard specs disagree on the total: #{specs.inspect}" ] unless totals.size == 1

    total = totals.first
    return [ "shard total #{total} is over the cap of #{MAX_SHARDS}" ] if total > MAX_SHARDS

    indexes = parsed.map(&:first)
    return [] if indexes.size == total && indexes.uniq.size == total && indexes.all? { |i| i.between?(1, total) }

    [ "shard specs #{specs.inspect} do not cover 1..#{total} once each" ]
  end

  def one_shard(shard, allowlist)
    name = shard['spec'].inspect
    problems = []
    problems << "shard #{name} outcome #{shard['outcome'].inspect}" unless shard['outcome'] == 'PASS'
    problems << "shard #{name} files_loaded #{shard['files_loaded'].inspect} is not an integer" unless shard['files_loaded'].is_a?(Integer)
    runs = shard['runs']
    problems << "shard #{name} ran #{runs.inspect}, floor #{TestShards::MIN_SHARD_RUNS}" unless runs.is_a?(Integer) && runs >= TestShards::MIN_SHARD_RUNS
    Array(shard['skips']).each do |skip|
      problems << "shard #{name} skip not on the allowlist: #{skip}" unless allowlist.include?(skip.to_s.split('#', 2))
    end
    problems
  end
end
