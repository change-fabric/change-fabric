# frozen_string_literal: true

require 'json'
require 'securerandom'

# The only code that talks to DynamoDB. One table keyed pk (inbox#ROLE,
# doc#NAME or nonce#KEY) and sk: a 20-digit nanosecond time plus `#` and 8
# hex, so sk order is time order and a message's sk is its poll cursor. Doc
# and key#PARTY versions use `v#` + sk. The team inbox adds one-row records
# (file#ID, grant#ID, usage#DIRECTION, sk `-`) and the `transfer` partition.
# Items are plain hashes (the SDK's simple attributes), so a test can hand in
# an in-memory client. TTL deletion is lazy, so reads that care check ttl.
class InboxDynamoStore
  # New messages only: a row already stored keeps the ttl it was given.
  MESSAGE_TTL = 7 * 86_400
  # How long a doc version lives once a newer one replaces it. The latest
  # version has no ttl, so it is always kept.
  DOC_VERSION_TTL = 90 * 86_400
  # A poll stops here: a synchronous Lambda response is limited to 6 MB. What
  # counts is the size on the wire, see wire_bytes.
  POLL_BYTES = 3 * 1024 * 1024
  # Rows per query once expired rows have used up the first page.
  SKIP_PAGE = 100
  USAGE_TTL = 2 * 86_400

  Replay = Class.new(StandardError)

  # settle (seconds) hides messages younger than that from a poll. A cursor is
  # a clock reading taken before the write commits, so two concurrent senders
  # can commit out of cursor order; a reader that saved the later cursor would
  # never see the earlier message. Waiting out the write window closes that.
  def initialize(table:, client: nil, now: -> { Time.now.utc }, settle: 0)
    @table, @client, @now, @settle = table, client, now, settle
  end

  # Records key until the unix time expires_at; raises Replay if it is
  # already there.
  def claim_nonce(key, expires_at)
    client.put_item(table_name: @table, item: { 'pk' => "nonce##{key}", 'sk' => '-', 'ttl' => expires_at.to_i },
                    condition_expression: 'attribute_not_exists(pk)')
  rescue StandardError => e
    raise Replay if lost?(e)

    raise
  end

  def put_message(role:, from:, subject:, body:)
    now = @now.call.utc
    cursor = self.class.sort_key(now)
    client.put_item(table_name: @table, item: {
                      'pk' => "inbox##{role}", 'sk' => cursor, 'from' => from, 'subject' => subject, 'body' => body,
                      'created' => self.class.rfc3339_nano(now), 'ttl' => now.to_i + MESSAGE_TTL
                    })
    { role: role, cursor: cursor, from: from, subject: subject, body: body, created: now }
  end

  # Live messages strictly after since, oldest first, settled ones only. The
  # read is strongly consistent: an eventually consistent read can skip a
  # committed message while returning a later one, and the saved cursor then
  # hides it. Expired rows are skipped by reading on, not by a filter: the
  # client takes a short page to mean there is nothing more.
  def messages(role, since, limit)
    settled = self.class.sort_key_time(@now.call.utc - @settle)
    found = []
    bytes = 0
    page_size = limit
    loop do
      page = message_page(role, since, page_size)
      page.items.each do |it|
        return found if it['sk'][0, 20] > settled

        since = it['sk']
        next if expired?(it)

        found << message(role, it)
        bytes += self.class.wire_bytes(it['subject']) + self.class.wire_bytes(it['body'])
        return found if found.size >= limit || bytes >= POLL_BYTES
      end
      return found if page.last_evaluated_key.nil? || page.items.empty?

      page_size = [ limit, SKIP_PAGE ].max
    end
  end

  # Every put is a new version with no ttl; the version it replaces gets
  # DOC_VERSION_TTL.
  def put_doc(name:, updated_by:, body:)
    prev = latest_doc(name)
    now = @now.call.utc
    version = self.class.sort_key(now)
    client.put_item(table_name: @table, item: {
                      'pk' => "doc##{name}", 'sk' => "v##{version}", 'from' => updated_by, 'body' => body,
                      'created' => self.class.rfc3339_nano(now)
                    })
    if prev
      client.update_item(table_name: @table, key: { 'pk' => "doc##{name}", 'sk' => "v##{prev[:version]}" },
                         update_expression: 'SET #t = :t', expression_attribute_names: { '#t' => 'ttl' },
                         expression_attribute_values: { ':t' => now.to_i + DOC_VERSION_TTL })
    end
    { name: name, version: version, updated_by: updated_by, updated: now }
  end

  # The newest version, or nil. Strongly consistent: agents that claim a role
  # by writing a doc must see each other's at once.
  def latest_doc(name)
    it = latest_version("doc##{name}")
    return if it.nil? || expired?(it)

    { name: name, version: it['sk'].delete_prefix('v#'), updated_by: it['from'].to_s, body: it['body'].to_s,
      updated: self.class.parse_time(it['created']) }
  end

  # An agent's public key. Every put is a new version and none expires.
  def put_key(party:, public_key:)
    now = @now.call.utc
    client.put_item(table_name: @table, item: {
                      'pk' => "key##{party}", 'sk' => "v##{self.class.sort_key(now)}", 'public_key' => public_key,
                      'created' => self.class.rfc3339_nano(now)
                    })
    { party: party, public_key: public_key, created: now }
  end

  # The newest key, or nil. Strongly consistent, so a rotation is seen at once.
  def latest_key(party)
    it = latest_version("key##{party}") or return
    { party: party, public_key: it['public_key'].to_s, created: self.class.parse_time(it['created']) }
  end

  # Team records. Each is one row; state only ever changes through change_row,
  # which names the values it expects to find, so two requests cannot both win.

  # False when the row already exists.
  def create_row(pk, attributes, sk: '-')
    item = { 'pk' => pk, 'sk' => sk }.merge(attributes.compact)
    won? { client.put_item(table_name: @table, item: item, condition_expression: 'attribute_not_exists(pk)') }
  end

  def row(pk, sk: '-')
    it = client.query(table_name: @table, key_condition_expression: 'pk = :pk AND sk = :sk',
                      expression_attribute_values: { ':pk' => pk, ':sk' => sk }, limit: 1, consistent_read: true).items.first
    it && plain(it)
  end

  def rows(pk)
    found = []
    from = {}
    loop do
      condition = from.empty? ? 'pk = :pk' : 'pk = :pk AND sk > :since'
      page = client.query(table_name: @table, key_condition_expression: condition,
                          expression_attribute_values: { ':pk' => pk }.merge(from), consistent_read: true)
      found.concat(page.items.map { |it| plain(it) })
      return found if page.last_evaluated_key.nil? || page.items.empty?

      from = { ':since' => page.items.last['sk'] }
    end
  end

  # Sets attributes only if the row exists and still holds every expected
  # value. False when it does not.
  def change_row(pk, set, expect:, sk: '-')
    names = {}
    values = {}
    assign = pairs(set, 's', names, values)
    condition = [ 'attribute_exists(pk)', *pairs(expect, 'e', names, values) ].join(' AND ')
    won? do
      client.update_item(table_name: @table, key: { 'pk' => pk, 'sk' => sk }, update_expression: "SET #{assign.join(', ')}",
                         condition_expression: condition, expression_attribute_names: names, expression_attribute_values: values)
    end
  end

  # The rolling byte window of one direction; see InboxUsageWindow.
  def usage(direction) = row("usage##{direction}")

  # False when another request changed the window since version `from`.
  def swap_usage(direction, buckets, from:)
    item = { 'pk' => "usage##{direction}", 'sk' => '-', 'version' => from + 1, 'buckets' => buckets, 'ttl' => @now.call.to_i + USAGE_TTL }
    won? do
      client.put_item(table_name: @table, item: item, condition_expression: 'attribute_not_exists(pk) OR version = :v',
                      expression_attribute_values: { ':v' => from })
    end
  end

  # The reply is JSON, and Lambda wraps it in JSON again, so a quote or a line
  # break in a message takes up to four bytes there, and a control character seven.
  def self.wire_bytes(text) = JSON.generate(JSON.generate(text.to_s)).bytesize

  def self.sort_key_time(time) = format('%020d', (time.to_i * 1_000_000_000) + time.nsec)

  def self.sort_key(time) = "#{sort_key_time(time)}##{SecureRandom.hex(4)}"

  # Go's time.RFC3339Nano: trailing zeros of the fraction dropped.
  def self.rfc3339_nano(time)
    frac = format('%09d', time.nsec).sub(/0+\z/, '')
    "#{time.utc.strftime('%Y-%m-%dT%H:%M:%S')}#{".#{frac}" unless frac.empty?}Z"
  end

  def self.parse_time(text)
    Time.iso8601(text.to_s).utc
  rescue ArgumentError
    Time.at(0).utc
  end

  private

  def lost?(error) = error.class.name.to_s.end_with?('ConditionalCheckFailedException')

  def won?
    yield
    true
  rescue StandardError => e
    raise unless lost?(e)

    false
  end

  # `#s0 = :s0` for each attribute. Placeholders, because state, bytes and
  # others are reserved words.
  def pairs(attributes, prefix, names, values)
    attributes.each_with_index.map do |(name, value), i|
      names["##{prefix}#{i}"] = name
      values[":#{prefix}#{i}"] = value
      "##{prefix}#{i} = :#{prefix}#{i}"
    end
  end

  # The SDK returns every number as a BigDecimal, which JSON would write as a
  # string. Every number stored here is whole.
  def plain(value)
    case value
    when Hash then value.transform_values { |v| plain(v) }
    when Array then value.map { |v| plain(v) }
    when Numeric then value.to_i
    else value
    end
  end

  def expired?(item) = item['ttl'] && item['ttl'].to_i <= @now.call.to_i

  def message_page(role, since, limit)
    values = { ':pk' => "inbox##{role}" }
    condition = 'pk = :pk'
    unless since.to_s.empty?
      condition += ' AND sk > :since'
      values[':since'] = since
    end
    client.query(table_name: @table, key_condition_expression: condition,
                 expression_attribute_values: values, limit: limit, consistent_read: true)
  end

  def message(role, item)
    { role: role, cursor: item['sk'], from: item['from'].to_s, subject: item['subject'].to_s, body: item['body'].to_s,
      created: self.class.parse_time(item['created']) }
  end

  def latest_version(pk)
    client.query(table_name: @table, key_condition_expression: 'pk = :pk AND begins_with(sk, :v)',
                 expression_attribute_values: { ':pk' => pk, ':v' => 'v#' },
                 scan_index_forward: false, limit: 1, consistent_read: true).items.first
  end

  def client
    @client ||= begin
      require 'aws-sdk-dynamodb'
      Aws::DynamoDB::Client.new
    end
  end
end
