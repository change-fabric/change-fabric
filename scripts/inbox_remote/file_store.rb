# frozen_string_literal: true

# The only code that talks to S3, with the same methods as
# InboxRemote::MemoryFiles. File bytes never pass through here: a sender PUTs
# parts and a reader GETs ranges with presigned URLs. A part URL is signed for
# one exact length and SHA-256, and a range URL for one exact byte range, so
# the holder of a URL can move no more bytes than the server counted.
class InboxFileStore
  def initialize(bucket:, client: nil)
    @bucket, @client = bucket, client
  end

  # The algorithm is named because ListParts reports, and complete accepts,
  # only checksums of the algorithm the upload started with.
  def create_multipart(key:)
    client.create_multipart_upload(bucket: @bucket, key: key, checksum_algorithm: 'SHA256',
                                   content_type: 'application/octet-stream').upload_id
  end

  # content-length is not signed by default, so it is asked for by name. The
  # SDK returns only the x-amz-* headers; the caller needs the others too.
  def presign_part(key:, upload_id:, number:, length:, sha256:, ttl:)
    url, headers = presigner.presigned_request(:upload_part, bucket: @bucket, key: key, upload_id: upload_id, part_number: number,
                                                             content_length: length, checksum_sha256: sha256,
                                                             whitelist_headers: [ 'content-length' ], expires_in: ttl)
    { url: url, headers: headers.merge('content-length' => length.to_s) }
  end

  def presign_range(key:, range:, ttl:)
    text = "bytes=#{range.begin}-#{range.end}"
    url, headers = presigner.presigned_request(:get_object, bucket: @bucket, key: key, range: text, expires_in: ttl)
    { url: url, headers: headers.merge('range' => text) }
  end

  # The parts S3 holds after number `after`, one page.
  def parts(key:, upload_id:, after: 0, max: 1000)
    client.list_parts(bucket: @bucket, key: key, upload_id: upload_id, part_number_marker: after, max_parts: max).parts.map do |part|
      { n: part.part_number, size: part.size, sha256: part.checksum_sha256, etag: part.etag }
    end
  end

  # parts is what `parts` returned: S3 refuses a part changed since then.
  def complete(key:, upload_id:, object_size:, parts:)
    client.complete_multipart_upload(bucket: @bucket, key: key, upload_id: upload_id, mpu_object_size: object_size, multipart_upload: {
      parts: parts.map { |part| { part_number: part[:n], etag: part[:etag], checksum_sha256: part[:sha256] } }
    })
  end

  def abort(key:, upload_id:)
    client.abort_multipart_upload(bucket: @bucket, key: key, upload_id: upload_id)
  end

  # The object's size, or nil. The role cannot list the bucket, and S3 then
  # answers 403, not 404, for a key that is not there.
  def exists?(key:)
    client.head_object(bucket: @bucket, key: key).content_length
  rescue StandardError => e
    raise unless e.class.name.to_s.match?(/::(NotFound|NoSuchKey|Forbidden|AccessDenied)\z/)

    nil
  end

  private

  def client
    @client ||= begin
      require 'aws-sdk-s3'
      Aws::S3::Client.new(http_open_timeout: 5)
    end
  end

  def presigner
    @presigner ||= begin
      require 'aws-sdk-s3'
      Aws::S3::Presigner.new(client: client)
    end
  end
end
