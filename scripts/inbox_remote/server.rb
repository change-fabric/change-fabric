# frozen_string_literal: true

require 'base64'
require 'json'
require 'openssl'
require 'time'
require 'uri'
require_relative 'signer'
require_relative 'dynamo_store'
require_relative 'team'
require_relative 'files'
require_relative 'owner_notice'

# The inbox API over a Lambda function URL event (payload 2.0), at parity with
# the frozen protocol (docs: inbox_remote/infra/README.md). Shared by the
# Lambda (build.sh copies this directory) and `remote selftest`. Each request is
# size-checked, authenticated (per-party HMAC), checked against the replay
# cache, then routed. One log line per request: method, route, status and
# party, never content.
class InboxApp
  MAX_BODY_BYTES = 64 * 1024
  MAX_POLL = 100
  DEFAULT_POLL = 50
  MAX_SKEW = 300
  MIN_SECRET_BYTES = 32
  # The docs in which a machine or an agent claims a role.
  CLAIM_DOC = /\A(.+)\.(?:binding|b\.[^.]+)\z/
  NAME = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/
  ROUTES = [
    [ 'POST', %r{\A/messages/([^/]+)\z}, 'POST /messages/{role}', :post_message ],
    [ 'GET', %r{\A/messages/([^/]+)\z}, 'GET /messages/{role}', :get_messages ],
    [ 'PUT', %r{\A/docs/([^/]+)\z}, 'PUT /docs/{name}', :put_doc ],
    [ 'GET', %r{\A/docs/([^/]+)\z}, 'GET /docs/{name}', :get_doc ],
    [ 'GET', %r{\A/whoami\z}, 'GET /whoami', :whoami ],
    [ 'GET', %r{\A/team\z}, 'GET /team', :get_team ],
    [ 'PUT', %r{\A/keys\z}, 'PUT /keys', :put_key ],
    [ 'GET', %r{\A/transfers\z}, 'GET /transfers', :get_transfers ],
    [ 'POST', %r{\A/transfers/([^/]+)/ack\z}, 'POST /transfers/{id}/ack', :ack_transfer ]
  ].freeze
  # The same shape, but the last item is a method of InboxFiles.
  FILE_ROUTES = [
    [ 'POST', %r{\A/files\z}, 'POST /files', :create ],
    [ 'GET', %r{\A/files/([^/]+)\z}, 'GET /files/{id}', :show ],
    [ 'POST', %r{\A/files/([^/]+)/parts\z}, 'POST /files/{id}/parts', :sign_parts ],
    [ 'GET', %r{\A/files/([^/]+)/parts\z}, 'GET /files/{id}/parts', :list_parts ],
    [ 'POST', %r{\A/files/([^/]+)/complete\z}, 'POST /files/{id}/complete', :complete ],
    [ 'POST', %r{\A/files/([^/]+)/wraps\z}, 'POST /files/{id}/wraps', :add_wraps ],
    [ 'POST', %r{\A/files/([^/]+)/downloads\z}, 'POST /files/{id}/downloads', :create_download ],
    [ 'POST', %r{\A/files/([^/]+)/cancel\z}, 'POST /files/{id}/cancel', :cancel ],
    [ 'POST', %r{\A/downloads/([^/]+)/parts\z}, 'POST /downloads/{id}/parts', :sign_ranges ],
    [ 'POST', %r{\A/downloads/([^/]+)/cancel\z}, 'POST /downloads/{id}/cancel', :cancel_download ]
  ].freeze
  ALL_ROUTES = (ROUTES + FILE_ROUTES).freeze

  # The optional allow-list from INBOX_POLICY. Open by default: a party with
  # no read entry polls every role, and a doc with no doc_write entry (and no
  # "*" entry) is writable by every party. Sends and doc reads are always open.
  #
  # With scoped on, a party with no matching read entry polls only the
  # everyone mailbox, its person's and its own, and claims only a role it may
  # poll: any other claim would stop that role's own reader. The project comes
  # from the server's own settings, never from the request.
  class Policy
    attr_reader :project

    def initialize(json = nil, project: nil, scoped: false)
      data = json.to_s.strip.empty? ? {} : JSON.parse(json)
      @read = data['read'] || {}
      @doc_write = data['doc_write'] || {}
      @project = project.to_s
      @scoped = scoped
      raise ArgumentError, 'scoped reads need a project' if scoped && @project.empty?
    end

    def scoped? = @scoped

    def can_read?(party, role)
      return true if listed?(party, role)
      return !@read.key?(party) unless @scoped

      [ 'ALL', InboxRemote::Team.person(party), party ].any? { |mailbox| role == "#{@project}.#{mailbox}" }
    end

    def listed?(party, role)
      roles = Array(@read[party])
      roles.include?('*') || roles.include?(role)
    end

    def can_write_doc?(party, name)
      role = name[CLAIM_DOC, 1] if @scoped
      return false if role && !can_read?(party, role)

      writers = @doc_write.fetch(name) { @doc_write.fetch('*', nil) }
      writers.nil? || Array(writers).include?(party)
    end
  end

  # secrets maps a party to its signing secret; one under 32 bytes is ignored
  # so an unset secret can never authenticate, and inbox-system is the
  # server's own name, so no secret can sign as it.
  #
  # owner is the person who owns the inbox. bucket is the file store
  # (InboxFileStore, or MemoryFiles in a test); nil means files are off.
  # mailer and topic send the owner's email; nil means no email.
  def initialize(store:, secrets:, policy: Policy.new, owner: nil, limits: InboxFiles::Limits.new, bucket: nil, mailer: nil, topic: nil,
                 now: -> { Time.now }, log: ->(line) { puts line })
    @store, @policy, @owner, @limits, @now, @log = store, policy, owner.to_s, limits, now, log
    @secrets = secrets.select do |party, secret|
      secret.to_s.bytesize >= MIN_SECRET_BYTES && InboxRemote::Team.person(party) != InboxOwnerNotice::SENDER
    end
    return if @owner.empty? || @policy.project.empty?

    @notice = InboxOwnerNotice.new(store: store, project: @policy.project, owner: @owner, mailer: mailer, topic: topic, now: now, log: log)
    @files = InboxFiles.new(store: store, bucket: bucket, notice: @notice, owner: @owner, parties: @secrets.keys, limits: limits, now: now, log: log) if bucket
  end

  def call(event)
    request = Request.decode(event)
    party, response = serve(request)
    @log.call(JSON.generate(msg: 'request', method: request.method, route: route_of(request) || 'unmatched',
                            status: response[:statusCode], party: party.to_s))
    response
  rescue ArgumentError
    # A path or query that does not percent-decode: refused before auth.
    response = json(400, error: 'bad_request')
    @log.call(JSON.generate(msg: 'request', method: Request.new(event).method, route: 'unmatched',
                            status: 400, party: ''))
    response
  end

  private

  # The path and query are percent-decoded once, here; ArgumentError if
  # either does not decode.
  Request = Struct.new(:event, :path, :query) do
    def self.decode(event)
      new(event, URI.decode_www_form_component(event['rawPath'].to_s.gsub('+', '%2B')),
          URI.decode_www_form(event['rawQueryString'].to_s))
    end

    def method = event.dig('requestContext', 'http', 'method').to_s.upcase
    def headers = (event['headers'] || {}).transform_keys(&:downcase)
    def header(name) = headers[name].to_s

    def body
      raw = event['body'].to_s
      event['isBase64Encoded'] ? Base64.decode64(raw) : raw.b
    end

    def param(name) = query.find { |k, _v| k == name }&.last
  end

  def serve(request)
    declared = request.header('content-length')
    return [ nil, too_large ] if declared.match?(/\A\d+\z/) && declared.to_i > MAX_BODY_BYTES

    body = request.body
    return [ nil, too_large ] if body.bytesize > MAX_BODY_BYTES

    party = authenticate(request, body)
    return [ nil, json(401, error: 'unauthorized') ] unless party

    begin
      # Held until the signature itself can no longer pass the skew check,
      # which for a timestamp ahead of the clock is later than now + skew.
      expires_at = [ @now.call.to_i, request.header('x-inbox-timestamp').to_i ].max + MAX_SKEW
      @store.claim_nonce(OpenSSL::Digest::SHA256.hexdigest(request.header('x-inbox-signature')), expires_at)
    rescue InboxDynamoStore::Replay
      return [ party, json(409, error: 'replay') ]
    end
    response = route(request, party, body)
    # Never raises and is bounded, so a mail problem cannot fail the request.
    @notice&.after_request
    [ party, response ]
  rescue StandardError => e
    @log.call(JSON.generate(msg: 'store', err: e.class.name))
    [ party, json(500, error: 'internal') ]
  end

  def authenticate(request, body)
    party = request.header('x-inbox-party')
    secret = @secrets[party]
    ts = request.header('x-inbox-timestamp')
    return unless secret && ts.match?(/\A[+-]?\d+\z/)
    return if (@now.call.to_i - ts.to_i).abs > MAX_SKEW

    want = InboxRemote::Signer.sign(secret, request.method, request.path, request.query, ts, body)
    party if OpenSSL.secure_compare(want, request.header('x-inbox-signature'))
  end

  def route_of(request)
    ALL_ROUTES.find { |m, re, _l, _h| m == request.method && request.path.match?(re) }&.at(2)
  end

  def route(request, party, body)
    ROUTES.each do |m, re, _label, handler|
      match = re.match(request.path)
      return send(handler, match[1], request, party, body) if match && m == request.method
    end
    FILE_ROUTES.each do |m, re, _label, handler|
      match = re.match(request.path)
      return file_route(handler, match[1], request, party, body) if match && m == request.method
    end
    allowed = ALL_ROUTES.select { |_m, re, _l, _h| re.match?(request.path) }.map(&:first)
    return json(404, error: 'not_found') if allowed.empty?

    # Like Go's ServeMux: a known path with the wrong method. HEAD is not
    # served, so it is not listed.
    allow = allowed.uniq.sort.join(', ')
    respond(405, "Method Not Allowed\n", 'content-type' => 'text/plain; charset=utf-8',
                                         'x-content-type-options' => 'nosniff', 'allow' => allow)
  end

  def file_route(handler, id, request, party, body)
    return json(404, error: 'no_files') unless @files

    status, value = @files.public_send(handler, party: party, id: id, input: json_object(body), after: request.param('after'))
    json(status, value)
  rescue InboxFiles::Refused => e
    json(e.status, e.body)
  end

  # nil when the body is not one JSON object in valid UTF-8.
  def json_object(body)
    text = body.dup.force_encoding('UTF-8')
    value = JSON.parse(text) if text.valid_encoding?
    value if value.is_a?(Hash)
  rescue JSON::ParserError
    nil
  end

  def whoami(_arg, _request, party, _body) = json(200, party: party)

  # Who is in the inbox. A party whose secret is revoked is not listed, so
  # nobody encrypts anything new for it.
  def get_team(_arg, _request, _party, _body)
    parties = @secrets.keys.sort.map do |party|
      key = @store.latest_key(party)
      { party: party, person: InboxRemote::Team.person(party), public_key: key&.fetch(:public_key), key_created: key && key[:created].iso8601 }
    end
    json(200, project: @policy.project, owner: @owner, scoped: @policy.scoped?, files: !@files.nil?,
              limits: { alert_bytes: @limits.alert_bytes, hold_bytes: @limits.hold_bytes }, parties: parties)
  end

  # A party publishes only its own key: the name comes from the signature.
  def put_key(_arg, _request, party, body)
    text = json_object(body)&.fetch('public_key', nil)
    raw = InboxRemote::Team.decode64(text) if text.is_a?(String)
    return json(400, error: 'bad_body', hint: 'JSON {"public_key":"<base64 of 32 bytes>"}') unless raw&.bytesize == 32

    key = @store.put_key(party: party, public_key: [ raw ].pack('m0'))
    json(200, party: party, key_created: key[:created].iso8601)
  end

  def get_transfers(_arg, _request, party, _body)
    json(200, transfers: @notice ? @notice.open_for(party) : [])
  end

  def ack_transfer(id, _request, party, _body)
    return json(404, error: 'not_found') unless @notice
    return json(403, error: 'forbidden') unless @notice.owner?(party)
    return json(404, error: 'not_found') unless @notice.acknowledge(id)

    json(200, id: id, acknowledged: true)
  end

  def post_message(role, _request, party, body)
    return json(400, error: 'bad_role') unless role.match?(NAME)

    input = message_input(body) or return json(400, error: 'bad_message', hint: 'JSON {"subject":"...","body":"..."}')
    json(201, message_json(@store.put_message(role: role, from: party, subject: input['subject'], body: input['body'].to_s)))
  end

  def message_input(body)
    input = JSON.parse(body.dup.force_encoding('UTF-8'))
    return unless input.is_a?(Hash) && input['subject'].is_a?(String) && !input['subject'].empty?
    return unless input['body'].nil? || input['body'].is_a?(String)

    input
  rescue JSON::ParserError
    nil
  end

  def get_messages(role, request, party, _body)
    return json(400, error: 'bad_role') unless role.match?(NAME)
    return json(403, error: 'forbidden') unless @policy.can_read?(party, role)

    limit = DEFAULT_POLL
    if (text = request.param('limit')) && !text.empty?
      return json(400, error: 'bad_limit') unless text.match?(/\A[+-]?\d+\z/) && text.to_i.between?(1, MAX_POLL)

      limit = text.to_i
    end
    since = request.param('since').to_s
    messages = @store.messages(role, since, limit)
    json(200, messages: messages.map { |m| message_json(m) }, cursor: messages.empty? ? since : messages.last[:cursor])
  end

  def put_doc(name, _request, party, body)
    return json(400, error: 'bad_name') unless name.match?(NAME)
    return json(403, error: 'forbidden') unless @policy.can_write_doc?(party, name)

    doc = @store.put_doc(name: name, updated_by: party, body: body.dup.force_encoding('UTF-8'))
    json(200, name: doc[:name], version: doc[:version], updated_by: doc[:updated_by],
              updated: InboxDynamoStore.rfc3339_nano(doc[:updated]))
  end

  def get_doc(name, _request, _party, _body)
    return json(400, error: 'bad_name') unless name.match?(NAME)

    doc = @store.latest_doc(name) or return json(404, error: 'not_found')
    respond(200, doc[:body], 'content-type' => 'text/plain; charset=utf-8', 'x-doc-version' => doc[:version],
                             'x-doc-updated-by' => doc[:updated_by], 'x-doc-updated' => doc[:updated].utc.iso8601)
  end

  def message_json(msg)
    { role: msg[:role], cursor: msg[:cursor], from: msg[:from], subject: msg[:subject], body: msg[:body],
      created: InboxDynamoStore.rfc3339_nano(msg[:created]) }
  end

  def too_large = json(413, error: 'too_large', max_bytes: MAX_BODY_BYTES)

  # Like Go's json.Encoder: one value and a newline.
  def json(status, value) = respond(status, "#{JSON.generate(value)}\n", 'content-type' => 'application/json')

  def respond(status, body, headers)
    text = body.to_s.dup.force_encoding('UTF-8')
    return { statusCode: status, headers: headers, body: text, isBase64Encoded: false } if text.valid_encoding?

    { statusCode: status, headers: headers, body: Base64.strict_encode64(body.to_s.b), isBase64Encoded: true }
  end
end
