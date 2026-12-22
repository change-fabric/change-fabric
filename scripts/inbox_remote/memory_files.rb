# frozen_string_literal: true

require 'digest'
require 'securerandom'

module InboxRemote
  # An in-memory S3 and SNS stand-in for tests. It keeps multipart parts by
  # number, and a presigned URL carries the exact length, SHA-256 or byte range
  # it was signed for, so a request that differs is refused the way the real
  # signature would refuse it. URLs expire by the injected clock. `fail_next`
  # makes the next call to an operation raise.
  class MemoryFiles
    Failure = Class.new(StandardError)
    Response = Struct.new(:code, :body, :headers)
    Signed = Struct.new(:method, :key, :upload_id, :number, :length, :sha256, :range, :expires_at)

    attr_reader :published, :objects, :calls

    def initialize(clock: -> { Time.now.utc })
      @clock = clock
      @uploads = {}
      @objects = {}
      @urls = {}
      @failures = Hash.new(0)
      @published = []
      @calls = []
    end

    # operation is a method name such as :create_multipart or :publish.
    def fail_next(operation, times = 1) = @failures[operation] += times

    def create_multipart(key:)
      step(:create_multipart)
      id = SecureRandom.hex(8)
      @uploads[id] = { key: key, parts: {} }
      id
    end

    def presign_part(key:, upload_id:, number:, length:, sha256:, ttl: 900)
      step(:presign_part)
      sign(Signed.new(:put, key, upload_id, number, length, sha256, nil, @clock.call + ttl))
    end

    def presign_range(key:, range:, ttl: 900)
      step(:presign_range)
      sign(Signed.new(:get, key, nil, nil, nil, nil, range, @clock.call + ttl))
    end

    # What the client does with the URL and headers from presign_part.
    def put(url, body, headers = {})
      signed = @urls[url]
      return Response.new(403, 'expired or unknown') if signed.nil? || signed.method != :put || @clock.call > signed.expires_at
      return Response.new(403, 'length not signed') if body.bytesize != signed.length || headers['content-length'].to_i != signed.length
      return Response.new(400, 'checksum') if Digest::SHA256.base64digest(body) != signed.sha256 && Digest::SHA256.hexdigest(body) != signed.sha256

      upload = @uploads[signed.upload_id] or return Response.new(404, 'no such upload')
      upload[:parts][signed.number] = body.b
      Response.new(200, '', {})
    end

    # `range` is the Range header value, as `bytes=0-9`.
    def get(url, range)
      signed = @urls[url]
      return Response.new(403, 'expired or unknown') if signed.nil? || signed.method != :get || @clock.call > signed.expires_at
      return Response.new(403, 'range not signed') unless range == "bytes=#{signed.range.begin}-#{signed.range.end}"

      object = @objects[signed.key] or return Response.new(404, 'no such object')
      Response.new(206, object.byteslice(signed.range.begin, signed.range.size))
    end

    def parts(key:, upload_id:, after: 0, max: 1000)
      step(:parts)
      upload = fetch_upload(upload_id, key)
      upload[:parts].sort.select { |n, _| n > after }.first(max).map do |n, body|
        { n: n, size: body.bytesize, sha256: Digest::SHA256.base64digest(body), etag: Digest::MD5.hexdigest(body) }
      end
    end

    # Fails the way S3 does when part numbers are not consecutive from 1 or the
    # sum differs from object_size, or when a part changed since it was listed
    # (parts is what #parts returned).
    def complete(key:, upload_id:, object_size:, parts: nil)
      step(:complete)
      upload = fetch_upload(upload_id, key)
      changed = Array(parts).any? { |part| upload[:parts][part[:n]].then { |body| body.nil? || Digest::MD5.hexdigest(body) != part[:etag] } }
      raise Failure, 'a part changed' if changed

      numbers = upload[:parts].keys.sort
      raise Failure, 'parts are not consecutive from 1' if numbers.empty? || numbers != (1..numbers.last).to_a

      body = numbers.map { |n| upload[:parts][n] }.join
      raise Failure, 'size mismatch' if body.bytesize != object_size

      @objects[key] = body
      @uploads.delete(upload_id)
    end

    def abort(key:, upload_id:)
      step(:abort)
      fetch_upload(upload_id, key)
      @uploads.delete(upload_id)
    end

    def exists?(key:)
      step(:exists)
      @objects[key]&.bytesize
    end

    def delete(key) = @objects.delete(key)

    def publish(topic:, subject:, message:)
      step(:publish)
      @published << { topic: topic, subject: subject, message: message }
    end

    private

    def step(operation)
      @calls << operation
      return unless @failures[operation].positive?

      @failures[operation] -= 1
      raise Failure, "#{operation} failed"
    end

    def sign(signed)
      url = "https://memory.s3.amazonaws.com/#{signed.key}?sig=#{SecureRandom.hex(6)}"
      @urls[url] = signed
      headers = if signed.method == :put
        { 'content-length' => signed.length.to_s, 'x-amz-checksum-sha256' => signed.sha256 }
      else
        { 'range' => "bytes=#{signed.range.begin}-#{signed.range.end}" }
      end
      { url: url, headers: headers }
    end

    def fetch_upload(upload_id, key)
      upload = @uploads[upload_id]
      raise Failure, 'no such upload' if upload.nil? || upload[:key] != key

      upload
    end
  end
end
