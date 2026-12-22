# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'time'
require 'timeout'
require_relative 'team'

# Tells the inbox owner about a transfer that crossed the alert threshold or
# waits for approval: one email and one message in the owner's mailbox. Each
# is `pending` in the transfer row until SNS or the table accepts it, and any
# later request retries what is due, so a fault on either side only delays it.
# A row carries sizes, a party and ids. It never holds a file name or text.
class InboxOwnerNotice
  SENDER = 'inbox-system'
  PK = 'transfer'
  TTL = 7 * 86_400
  FIRST_WAIT = 60
  LAST_WAIT = 30 * 60
  # Each warm instance looks for due rows at most this often.
  LOOK_EVERY = 60
  # The most a request waits for all of this, retries included.
  SECONDS = 2
  # Rows in these states are still open: an alert, a hold waiting, a hold
  # approved but not started yet.
  OPEN = %w[open held approved].freeze
  SUBJECTS = { 'alert' => 'transfer alert', 'hold' => 'approval needed' }.freeze

  # Sends the owner's email. The topic ARN is the stack's own.
  class Mailer
    def initialize(client: nil)
      @client = client
    end

    def publish(topic:, subject:, message:)
      client.publish(topic_arn: topic, subject: subject, message: message)
    end

    private

    # Short limits and no retry: this runs inside someone's request, and a
    # failure is retried from the stored row anyway. SECONDS caps it all.
    def client
      @client ||= begin
        require 'aws-sdk-sns'
        Aws::SNS::Client.new(http_open_timeout: 1, http_read_timeout: 1, retry_limit: 0)
      end
    end
  end

  def self.new_id = SecureRandom.hex(8)

  def self.size_text(bytes)
    return "#{bytes} bytes" if bytes < 1_000_000

    bytes < 1_000_000_000 ? format('%.1f MB', bytes / 1e6) : format('%.1f GB', bytes / 1e9)
  end

  def initialize(store:, project:, owner:, mailer: nil, topic: nil, now: -> { Time.now }, log: ->(_line) { })
    @store, @project, @owner, @mailer, @topic, @now, @log = store, project, owner, mailer, topic.to_s, now, log
  end

  def owner?(party) = InboxRemote::Team.person(party) == @owner

  # Written before the transfer it describes starts. Raises if it cannot be
  # stored; writing the same id again is harmless. It is sent after this
  # request has finished its own work; see #after_request.
  def record(id:, kind:, direction:, party:, bytes:, total:, target:)
    now = @now.call.to_i
    @store.create_row(PK, {
      'kind' => kind, 'state' => kind == 'hold' ? 'held' : 'open', 'direction' => direction, 'party' => party, 'bytes' => bytes,
      'total' => total, 'created' => now, 'email' => email? ? 'pending' : 'off', 'notice' => 'pending', 'tries' => 0,
      'next_at' => now, 'acked' => 0, 'ttl' => now + TTL
    }.merge(target), sk: id)
    @fresh = id
  end

  # A live transfer row, or nil once it has lapsed.
  def find(id)
    row = @store.row(PK, sk: id.to_s)
    row if row && live?(row)
  end

  def move(id, from:, to:) = @store.change_row(PK, { 'state' => to }, expect: { 'state' => from }, sk: id)

  # What GET /transfers shows: everything open for the owner, and a party's
  # own for anyone else.
  def open_for(party)
    open_rows.select { |row| owner?(party) || row['party'] == party }.map { |row| view(row) }
  end

  def open_rows = @store.rows(PK).select { |row| live?(row) && OPEN.include?(row['state']) && !(row['kind'] == 'alert' && row['acked'] == 1) }

  # The owner has seen it: no more retries. False if there is no such row.
  def acknowledge(id)
    find(id) ? @store.change_row(PK, { 'acked' => 1 }, expect: {}, sk: id) : false
  end

  # Runs once a signed request's own work is done and stored. Sends at most
  # one row, within SECONDS, and never raises: a slow mail service must not
  # fail the request it happens to run in. Whatever is left stays due.
  def after_request
    fresh, @fresh = @fresh, nil
    Timeout.timeout(SECONDS) { fresh ? deliver(fresh) : send_next_due }
  rescue StandardError => e
    log_error('owner notice', e)
  end

  private

  def email? = !@mailer.nil? && !@topic.empty?

  def live?(row) = row['ttl'].to_i > @now.call.to_i

  def due?(row)
    %w[open held].include?(row['state']) && row['acked'].to_i.zero? && row['next_at'].to_i <= @now.call.to_i &&
      [ row['email'], row['notice'] ].include?('pending')
  end

  def deliver(id)
    row = find(id)
    send_row(row) if row && due?(row)
  end

  # After a send that worked, the next request looks again at once if more is
  # due. After one that did not, nobody looks for a minute.
  def send_next_due
    now = @now.call.to_i
    return if @looked && now - @looked < LOOK_EVERY

    @looked = now
    due = @store.rows(PK).select { |row| live?(row) && due?(row) }
    @looked = nil if due.any? && send_row(due.first) && due.size > 1
  end

  # Claims the row first, by its try count, so two instances never send the
  # same try. The next try is booked before this one runs. The message goes
  # first: it is one table write, and the email can be slow. True if nothing
  # failed.
  def send_row(row)
    tries = row['tries'].to_i
    wait = [ FIRST_WAIT * (2**[ tries, 10 ].min), LAST_WAIT ].min
    claimed = @store.change_row(PK, { 'tries' => tries + 1, 'next_at' => @now.call.to_i + wait }, expect: { 'tries' => tries, 'acked' => 0 }, sk: row['sk'])
    return true unless claimed

    told = attempt(row, 'notice') do
      @store.put_message(role: "#{@project}.#{@owner}", from: SENDER, subject: "transfer #{row['sk']}", body: notice_text(row))
    end
    attempt(row, 'email') do
      @mailer.publish(topic: @topic, subject: "cf inbox #{@project}: #{SUBJECTS.fetch(row['kind'])}", message: email_text(row))
    end && told
  end

  def attempt(row, channel)
    return true unless row[channel] == 'pending'

    yield
    @store.change_row(PK, { channel => 'sent' }, expect: { channel => 'pending' }, sk: row['sk'])
    true
  rescue StandardError => e
    log_error("owner #{channel}", e)
    false
  end

  # The class name only: an SDK message can carry an address or an ARN.
  def log_error(what, error) = @log.call(JSON.generate(msg: what, err: error.class.name))

  def email_text(row)
    what = row['direction'] == 'up' ? 'upload' : 'download'
    subject = what == 'upload' ? 'An upload' : 'A download'
    [ "#{subject} #{row['kind'] == 'hold' ? 'waits for your approval' : 'crossed the alert threshold'}.", '', "From: #{row['party']}", "Size: #{self.class.size_text(row['bytes'])}",
      "Last 24 hours, #{what}s: #{self.class.size_text(row['total'])}", "Transfer: #{row['sk']}", '',
      'Your agent asks you about it in your own session.' ].join("\n")
  end

  def notice_text(row) = JSON.generate(transfer: row['sk'], kind: row['kind'], bytes: row['bytes'])

  def view(row)
    { id: row['sk'], kind: row['kind'], state: row['state'], direction: row['direction'], party: row['party'], bytes: row['bytes'],
      total: row['total'], created: Time.at(row['created']).utc.iso8601, acknowledged: row['acked'] == 1, file: row['file'], download: row['download'] }.compact
  end
end
