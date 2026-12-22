# frozen_string_literal: true

require "digest"
require "json"
require "uri"
require_relative "../scripts/inbox_remote/server"
require_relative "../scripts/inbox_remote/memory_dynamo"
require_relative "../scripts/inbox_remote/memory_files"

# The team inbox server over the in-memory stores, with one clock for all of
# it and signed requests. For the server-side tests.
module InboxServerHarness
  PARTIES = %w[alice.mbp alice.desk bob.mbp carol.mbp].freeze
  WRAP = { "key" => "aaaa-bbbb", "eph" => "QUJD", "box" => "REVG" }.freeze
  Reply = Struct.new(:status, :json, :headers) do
    def [](name) = json[name]
    def error = json["error"]
  end

  # Numbers come back as something other than Integer, as the SDK's BigDecimal
  # does, so code that would leak one into JSON fails here. `down` names pks
  # whose writes raise, and `before_swap` runs once before a window write.
  class Dynamo < InboxRemote::MemoryDynamo
    attr_accessor :down, :before_swap
    Down = Class.new(StandardError)

    def query(**args)
      out = super
      Output.new(out.items.map { |it| loosen(it) }, out.last_evaluated_key)
    end

    def put_item(item:, **args)
      raise Down, "secret text" if down&.match?(item["pk"])

      if item["pk"].start_with?("usage#") && before_swap
        hook, self.before_swap = before_swap, nil
        hook.call
      end
      super
    end

    private

    def loosen(value)
      case value
      when Hash then value.transform_values { |v| loosen(v) }
      when Array then value.map { |v| loosen(v) }
      when Integer then Rational(value)
      else value
      end
    end
  end

  def boot(alert: 1000 * 1000**3, hold: 2000 * 1000**3, scoped: true, files: true, policy: nil, project: "demo", owner: "carol", parties: PARTIES)
    @time ||= Time.utc(2026, 12, 22, 12)
    @logs = []
    @db = Dynamo.new
    @s3 = InboxRemote::MemoryFiles.new(clock: -> { @time })
    @secrets = parties.to_h { |party| [ party, Digest::SHA256.hexdigest(party) ] }
    @options = { scoped: scoped, files: files, policy: policy, project: project, owner: owner, limits: InboxFiles::Limits.new(alert, hold) }
    @app = instance
  end

  # Another warm copy of the function over the same table and bucket.
  def instance
    o = @options
    InboxApp.new(store: store, secrets: @secrets, owner: o[:owner], limits: o[:limits], bucket: (@s3 if o[:files]), mailer: @s3, topic: "topic",
                 policy: InboxApp::Policy.new(o[:policy] && JSON.generate(o[:policy]), project: o[:project], scoped: o[:scoped]),
                 now: -> { @time }, log: ->(line) { @logs << line })
  end

  # Ticks a microsecond per read so cursors stay in order.
  def store
    ticks = 0
    InboxDynamoStore.new(table: "t", client: @db, now: -> { @time + ((ticks += 1) / 1_000_000r) })
  end

  def request(party, method, target, input = nil, app: @app)
    body = input.nil? || input.is_a?(String) ? input.to_s : JSON.generate(input)
    # A timestamp not used yet, so two identical calls are not a replay.
    ts = @time.to_i
    ts -= 1 while (@used ||= {})[[ party, method, target, body, ts ]]
    @used[[ party, method, target, body, ts ]] = true
    ts = ts.to_s
    uri = URI("https://inbox.test#{target}")
    signature = InboxRemote::Signer.sign(@secrets.fetch(party, "x"), method, uri.path, URI.decode_www_form(uri.query.to_s), ts, body)
    headers = { "X-Inbox-Party" => party, "X-Inbox-Timestamp" => ts, "X-Inbox-Signature" => signature }
    r = app.call({ "rawPath" => uri.path, "rawQueryString" => uri.query.to_s, "body" => body, "isBase64Encoded" => false,
                   "headers" => headers, "requestContext" => { "http" => { "method" => method } } })
    Reply.new(r[:statusCode], (JSON.parse(r[:body]) rescue r[:body]), r[:headers])
  end

  def get(party, target, **o) = request(party, "GET", target, **o)
  def post(party, target, input = nil, **o) = request(party, "POST", target, input, **o)
  def put(party, target, input = nil, **o) = request(party, "PUT", target, input, **o)

  def later(seconds) = @time += seconds
  def wraps(*parties) = parties.map { |party| WRAP.merge("party" => party) }
  def sha(body) = Digest::SHA256.base64digest(body)
end
