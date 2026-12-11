# frozen_string_literal: true

require 'time'
require_relative 'store'

module CfRemote
  # Another run holds the lease.
  class LeaseHeld < StandardError; end

  # One live run per key, held as `lease/<name>.json` with an S3 conditional
  # write. The shared lease for the compute channels has not landed, so this is
  # the shared implementation; gate runs use one key per runner
  # (gate-codebuild, gate-ec2) so the December trial can run both at once.
  class Lease
    PREFIX = 'lease/'

    def initialize(store, now: -> { Time.now.utc })
      @store, @now = store, now
    end

    def key(name) = "#{PREFIX}#{name}.json"

    # Takes the lease or raises LeaseHeld. An expired lease is replaced only
    # through If-Match on the version read, so two takers cannot both win.
    def acquire(name, run_ref:, ttl_s:)
      body = { 'run_ref' => run_ref, 'acquired_at' => @now.call.iso8601,
               'expires_at' => (@now.call + ttl_s).iso8601 }
      @store.put(key(name), body, if_none_match: true)
      body
    rescue Conflict
      take_expired(name, body)
    end

    # Frees the lease only while it is still run_ref's, with a conditional
    # delete on the version read. Returns false and leaves the lease alone
    # when another run holds it or it is gone.
    def release(name, run_ref:)
      body, etag = @store.get(key(name))
      return false unless body && body['run_ref'] == run_ref

      @store.delete(key(name), if_match: etag)
      true
    rescue Conflict
      false
    end

    def held(name) = @store.get(key(name))&.first

    # { name => lease body } for every lease under the prefix.
    def all
      @store.keys(PREFIX).to_h { |k| [ File.basename(k, '.json'), @store.get(k)&.first ] }.compact
    end

    private

    def take_expired(name, body)
      current, etag = @store.get(key(name))
      raise LeaseHeld, "lease #{name} is free but changed; retry" unless current
      raise LeaseHeld, "lease #{name} held by #{current['run_ref']} until #{current['expires_at']}" if live?(current)

      @store.put(key(name), body, if_match: etag)
      body
    rescue Conflict
      raise LeaseHeld, "lease #{name} taken by another run"
    end

    def live?(lease)
      Time.iso8601(lease['expires_at'].to_s) > @now.call
    rescue ArgumentError
      false
    end
  end
end
