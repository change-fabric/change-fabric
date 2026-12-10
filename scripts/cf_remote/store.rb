# frozen_string_literal: true

require 'json'
require 'tempfile'

module CfRemote
  # A conditional write lost: the object exists (If-None-Match) or changed
  # since it was read (If-Match).
  class Conflict < StandardError; end

  # Any other failed aws call. The message names the subcommand and the first
  # stderr line.
  class AwsError < StandardError; end

  # JSON objects in the gate bucket, with S3 conditional writes. `aws` is a
  # callable taking argv (without the leading 'aws' and without profile or
  # region) and returning [stdout, stderr, ok].
  class S3Store
    CONFLICT = /PreconditionFailed|ConditionalRequestConflict|\(412\)|\(409\)/
    MISSING = /NoSuchKey|\(404\)|Not Found/

    def initialize(bucket:, aws:)
      @bucket, @aws = bucket, aws
    end

    # [hash, etag], or nil when the key does not exist.
    def get(key)
      Tempfile.create('cf-remote-get') do |file|
        file.close
        out, err, ok = @aws.call('s3api', 'get-object', '--bucket', @bucket, '--key', key, file.path)
        return nil if !ok && MISSING.match?(err)
        raise AwsError, "aws s3api get-object failed: #{err.lines.first&.strip}" unless ok

        [ JSON.parse(File.read(file.path)), JSON.parse(out)['ETag'] ]
      end
    end

    # Writes hash as JSON. if_none_match: true creates only; if_match: etag
    # replaces only that version. Returns the new etag; raises Conflict.
    def put(key, hash, if_none_match: false, if_match: nil)
      Tempfile.create('cf-remote-put') do |file|
        file.write(JSON.generate(hash))
        file.close
        argv = [ 's3api', 'put-object', '--bucket', @bucket, '--key', key, '--body', file.path,
                 '--content-type', 'application/json' ]
        argv += [ '--if-none-match', '*' ] if if_none_match
        argv += [ '--if-match', if_match ] if if_match
        JSON.parse(checked(argv))['ETag']
      end
    end

    def delete(key, if_match: nil)
      argv = [ 's3api', 'delete-object', '--bucket', @bucket, '--key', key ]
      argv += [ '--if-match', if_match ] if if_match
      checked(argv)
      nil
    end

    def keys(prefix)
      out = checked([ 's3api', 'list-objects-v2', '--bucket', @bucket, '--prefix', prefix ])
      out.strip.empty? ? [] : Array(JSON.parse(out)['Contents']).map { |o| o['Key'] }
    end

    private

    def checked(argv)
      out, err, ok = @aws.call(*argv)
      raise Conflict, "#{argv[1]} #{argv[5]}: precondition failed" if !ok && CONFLICT.match?(err)
      raise AwsError, "aws #{argv.take(2).join(' ')} failed: #{err.lines.first&.strip}" unless ok

      out
    end
  end

  # The same contract held in memory, for tests and dry runs.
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
