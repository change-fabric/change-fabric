# frozen_string_literal: true

require "json"
require_relative "../../scripts/cf_remote/store"

module CfRemote
  # The same contract held in memory, for tests.
  class MemoryStore
    attr_reader :objects

    def initialize
      @objects = {}
      @version = 0
    end

    def get(key)
      obj = @objects[key]
      obj && [ JSON.parse(obj[:body]), obj[:etag] ]
    end

    def put(key, hash, if_none_match: false, if_match: nil)
      current = @objects[key]
      raise Conflict, "#{key} exists" if if_none_match && current
      raise Conflict, "#{key} changed" if if_match && current&.fetch(:etag) != if_match

      @version += 1
      @objects[key] = { body: JSON.generate(hash), etag: "\"v#{@version}\"" }
      @objects[key][:etag]
    end

    def delete(key, if_match: nil)
      raise Conflict, "#{key} changed" if if_match && @objects[key]&.fetch(:etag) != if_match

      @objects.delete(key)
      nil
    end

    def keys(prefix) = @objects.keys.select { |k| k.start_with?(prefix) }.sort
  end
end
