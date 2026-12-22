# frozen_string_literal: true

require 'json'
require 'time'
require_relative 'owner_notice'
require_relative 'team'
require_relative 'usage_window'

# The file, download and hold rules of the team inbox. A client declares a
# file's size once; after that every length, range and total is the server's
# own number. Uploads and downloads each pass the owner's thresholds before
# they start, and a transfer over the hold threshold starts only after its
# transfer row reads `approved`, which no route here can write.
#
# States of a file: new, held, open, completing, complete, cancelled, failed.
# A download grant uses new, held, open and cancelled. Every change names the
# state it expects, so of two racing requests one wins.
#
# `new` is a start in progress. The row notes the owner's tap (`tapped`) and
# the bytes already in the window (`counted`) as they happen, so a start cut
# short by a fault or a crash is finished later by repeating the request, with
# no second tap and no second count.
class InboxFiles
  URL_SECONDS = 15 * 60
  BATCH = 10
  LIST_PAGE = 1000
  DAY = 86_400
  KEEP = 7 * DAY
  UPLOAD_WINDOW = { 's' => DAY, 'l' => 7 * DAY }.freeze
  GRANT_TTL = 2 * DAY
  # A request that died mid-start leaves a row in `new`. After this long, more
  # than the function's timeout, the next request takes it over.
  CLAIM_SECONDS = 90
  MANIFEST_BYTES = 16 * 1024
  ID = /\A[0-9a-f]{32}\z/
  # How long bytes stay in the rolling window once counted.
  COUNTED_FOR = InboxUsageWindow::HOURS * 3600
  # An end the client cannot retry out of; see #finished!.
  ENDED = %w[cancelled failed].freeze
  WRAP_LIMITS = { 'key' => 64, 'eph' => 64, 'box' => 128 }.freeze

  Limits = Struct.new(:alert_bytes, :hold_bytes) do
    def initialize(alert_bytes = 50 * 1000**3, hold_bytes = 250 * 1000**3) = super
  end

  class Refused < StandardError
    attr_reader :status, :body

    def initialize(status, code, **extra)
      @status = status
      @body = { error: code }.merge(extra)
      super(code)
    end
  end

  def initialize(store:, bucket:, notice:, owner:, parties:, limits: Limits.new, now: -> { Time.now }, log: ->(_line) { })
    @store, @bucket, @notice, @owner, @parties, @limits, @now, @log = store, bucket, notice, owner, parties, limits, now, log
    @window = InboxUsageWindow.new(store: store, alert_bytes: limits.alert_bytes, hold_bytes: limits.hold_bytes, now: now)
  end

  # POST /files. Safe to retry: the same party sending the same id and size
  # gets the first row back, with the wraps it already has.
  def create(party:, input:, **)
    id, size, recipients = (input || {}).values_at('id', 'size', 'recipients')
    bad!('id is 32 lower case hex characters') unless id.is_a?(String) && id.match?(ID)
    bad!('size is a whole number of bytes') unless size.is_a?(Integer) && size >= 0
    wraps = checked_wraps(recipients)
    layout = layout_for(size)
    row = { 'party' => party, 'state' => 'new', 'claimed' => now, 'tapped' => 0, 'counted' => 0, 'rev' => 0, 'wraps' => wraps, 'size' => size,
            'bytes' => layout[:object_bytes], 'part_bytes' => layout[:part_bytes], 'parts' => layout[:parts], 'prefix' => layout[:prefix],
            'hold' => InboxOwnerNotice.new_id, 'alert' => InboxOwnerNotice.new_id, 'created' => now, 'ttl' => now + KEEP + DAY }
    row = started_new(upload(id), row) || retried_create(id, party, size)
    [ 201, upload_view(id, row) ]
  end

  # GET /files/{id}
  def show(party:, id:, **)
    row = readable(id, party)
    row = advance(upload(id), row) if row['party'] == party
    row = settle(id, row) if row['state'] == 'completing'
    check_not_expired(row)
    view = upload_view(id, row).merge(size: row['size'], expires_at: row['expires_at'] && iso(row['expires_at']), wrap: row['wraps'][party],
                                      manifest: row['manifest'])
    [ 200, view ]
  end

  # POST /files/{id}/parts
  def sign_parts(party:, id:, input:, **)
    row = open_upload(id, party)
    wanted = batch(input)
    layout = layout_of(row)
    signed = wanted.map do |part|
      number, sha256 = part.values_at('n', 'sha256') if part.is_a?(Hash)
      number = part_number(number, row)
      bad!('sha256 is the base64 SHA-256 of the part') unless sha256.is_a?(String) && InboxRemote::Team.decode64(sha256)&.bytesize == 32
      [ number, sha256 ]
    end
    distinct!(signed.map(&:first))
    ttl = url_seconds(row['upload_until'])
    [ 200, { parts: signed.map do |number, sha256|
      { n: number }.merge(@bucket.presign_part(key: key(id, row), upload_id: row['upload_id'], number: number,
                                               length: InboxRemote::Team.part_length(layout, number), sha256: sha256, ttl: ttl))
    end } ]
  end

  # GET /files/{id}/parts?after=
  def list_parts(party:, id:, after:, **)
    row = open_upload(id, party)
    bad!('after is a part number') unless after.to_s.match?(/\A\d{0,5}\z/)
    parts = @bucket.parts(key: key(id, row), upload_id: row['upload_id'], after: after.to_i, max: LIST_PAGE)
    [ 200, { parts: parts.map { |part| part.slice(:n, :size, :sha256) } } ]
  end

  # POST /files/{id}/complete. Safe to repeat: a large file can outlast one
  # request, and the first manifest is the one kept.
  def complete(party:, id:, input:, **)
    row = own(id, party)
    if %w[complete completing].include?(row['state'])
      check_not_expired(row)
    else
      row = open_upload(id, party)
      manifest = (input || {})['manifest']
      unless manifest.is_a?(String) && manifest.bytesize.between?(1, MANIFEST_BYTES) && InboxRemote::Team.decode64(manifest)
        bad!("manifest is base64, at most #{MANIFEST_BYTES} bytes")
      end
      change(file_pk(id), { 'state' => 'completing', 'manifest' => manifest }, from: 'open')
      row = file(id)
    end
    row = finish(id, row) if row['state'] == 'completing'
    finished!(row)
    [ 200, { id: id, state: row['state'], expires_at: row['expires_at'] && iso(row['expires_at']) } ]
  end

  # POST /files/{id}/wraps. A second wrap for the same party replaces the
  # first: that is how a sender shares again after a key change.
  def add_wraps(party:, id:, input:, **)
    added = checked_wraps((input || {})['recipients'])
    InboxUsageWindow::TRIES.times do
      row = own(id, party)
      finished!(row)
      check_not_expired(row)
      set = { 'wraps' => row['wraps'].merge(added), 'rev' => row['rev'] + 1 }
      return [ 200, { id: id, added: added.keys } ] if @store.change_row(file_pk(id), set, expect: { 'rev' => row['rev'] })
    end
    busy!
  end

  # POST /files/{id}/downloads. The client chooses the grant's id, so asking
  # again after a lost answer, or while a hold waits, returns the same grant
  # and counts nothing.
  def create_download(party:, id:, input:, **)
    row = downloadable(id, party)
    grant_id, count = (input || {}).values_at('id', 'parts')
    bad!('id is 32 lower case hex characters') unless grant_id.is_a?(String) && grant_id.match?(ID)
    bad!("parts is a number from 1 to #{row['parts']}") unless count.is_a?(Integer) && count.between?(1, row['parts'])
    bytes = [ count * (row['part_bytes'] + InboxRemote::Team::OVERHEAD), row['bytes'] ].min
    grant = { 'party' => party, 'file' => id, 'state' => 'new', 'claimed' => now, 'tapped' => 0, 'counted' => 0, 'rev' => 0, 'parts' => count, 'left' => count,
              'bytes' => bytes, 'bytes_left' => bytes, 'hold' => InboxOwnerNotice.new_id, 'alert' => InboxOwnerNotice.new_id,
              'created' => now, 'ttl' => now + KEEP + DAY }
    [ 201, grant_view(grant_id, started_new(download(grant_id), grant) || retried_download(grant_id, party, id, count)) ]
  end

  # POST /downloads/{id}/parts. Each URL is taken off the grant before it is
  # signed. Bytes are counted too: a file's last part is short, so counting
  # parts alone would let a grant for all parts fetch the first one twice.
  def sign_ranges(party:, id:, input:, **)
    grant = own_grant(id, party)
    row = downloadable(grant['file'], party)
    grant = advance(download(id), grant)
    started!(grant)

    numbers = batch(input).map { |number| part_number(number, row) }
    distinct!(numbers)
    layout = layout_of(row)
    take(id, numbers.size, numbers.sum { |number| InboxRemote::Team.part_length(layout, number) })
    ttl = url_seconds(row['expires_at'])
    [ 200, { parts: numbers.map do |number|
      { n: number }.merge(@bucket.presign_range(key: key(grant['file'], row), range: InboxRemote::Team.part_range(layout, number), ttl: ttl))
    end } ]
  end

  # POST /files/{id}/cancel. A finished file can be cancelled too: nobody gets
  # another URL for it, and the bucket's lifecycle removes the bytes.
  def cancel(party:, id:, **)
    row = file(id)
    unless row['party'] == party || @notice.owner?(party)
      raise Refused.new(403, row['wraps'].key?(party) ? 'forbidden' : 'not_recipient')
    end
    row = stop(file_pk(id)) { file(id) }
    abort_upload(id, row)
    [ 200, { id: id, state: row['state'] } ]
  end

  # POST /downloads/{id}/cancel
  def cancel_download(party:, id:, **)
    row = grant(id)
    raise Refused.new(403, 'forbidden') unless row['party'] == party || @notice.owner?(party)

    [ 200, { id: id, state: stop(grant_pk(id)) { grant(id) }['state'] } ]
  end

  private

  # What launch needs to know about an upload or a download. open returns the
  # attributes of the open state, and undo takes them back.
  Transfer = Struct.new(:pk, :direction, :target, :open, :undo, :load)

  def upload(id)
    Transfer.new(file_pk(id), 'up', { 'file' => id }, lambda { |row|
      closes = now + UPLOAD_WINDOW.fetch(row['prefix'])
      { 'upload_id' => @bucket.create_multipart(key: key(id, row)), 'upload_until' => closes, 'ttl' => closes + KEEP + DAY }
    }, ->(row) { abort_upload(id, row) }, -> { file(id) })
  end

  def download(id)
    Transfer.new(grant_pk(id), 'down', { 'download' => id }, lambda { |_row|
      { 'until' => now + GRANT_TTL, 'ttl' => now + GRANT_TTL }
    }, ->(_row) { }, -> { grant(id) })
  end

  # Stores a new row and starts it; nil if the id is taken. A taken id can be
  # this very row, when the SDK repeated a write whose answer was lost.
  def started_new(transfer, row)
    launch(transfer, row) if @store.create_row(transfer.pk, row) || transfer.load.call['hold'] == row['hold']
  end

  # Takes a row this request holds in `new` to `open` or `held`: count the
  # bytes, store what the owner must hear about, and only then start. A fault
  # on the way leaves the row in `new` for the next request.
  def launch(transfer, row, again: false)
    unless counted?(row)
      result = reserve(transfer, row)
      return hold(transfer, row, result) if result.held

      # A request that died after counting has already used up the crossing,
      # so a takeover reports it rather than lose it.
      alert = result.alert || (again && result.total >= @limits.alert_bytes)
      row = note_counted(transfer, row, alert ? result.total : 0, result.hour)
    end
    tell_owner(transfer, row) if row['alert_total'].to_i.positive?
    set = begin
      transfer.open.call(row)
    rescue StandardError => e
      give_back(transfer, row, 'start', e)
    end
    opened = change(transfer.pk, set.merge('state' => 'open'), from: 'new')
    # A hold recorded by an earlier try that this one did not need.
    close_hold(row, 'cancelled') if again && row['tapped'].zero?
    stored = transfer.load.call
    # Lost to a cancel, unless the row in the way is this same start.
    transfer.undo.call(row.merge(set)) unless opened || stored['upload_id'] == set['upload_id']
    stored
  end

  def counted?(row) = row['counted'].positive? && row['counted'] + COUNTED_FOR > now

  def reserve(transfer, row)
    @window.reserve(transfer.direction, row['bytes'], tapped: row['tapped'] == 1)
  rescue StandardError => e
    give_back(transfer, row, 'window', e)
  end

  def note_counted(transfer, row, alert_total, hour)
    note = { 'counted' => now, 'counted_hour' => hour, 'alert_total' => alert_total }
    @store.change_row(transfer.pk, note, expect: { 'state' => 'new', 'claimed' => row['claimed'] })
    row.merge(note)
  rescue StandardError => e
    give_back(transfer, row, 'transfer note', e, uncount: hour)
  end

  # No transfer starts before its alert is stored. When it cannot be, the
  # bytes and with them the crossing go back, so whichever transfer crosses
  # next reports it.
  def tell_owner(transfer, row)
    record(transfer, row, 'alert', row['alert_total'])
  rescue StandardError => e
    give_back(transfer, row, 'transfer row', e, uncount: row['counted_hour'])
  end

  def hold(transfer, row, result)
    begin
      record(transfer, row, 'hold', result.total + row['bytes'])
    rescue StandardError => e
      give_back(transfer, row, 'transfer row', e)
    end
    held = change(transfer.pk, { 'state' => 'held' }, from: 'new')
    stored = transfer.load.call
    close_hold(row, 'cancelled') unless held || stored['state'] == 'held'
    stored
  end

  def record(transfer, row, kind, total)
    target = transfer.direction == 'up' ? transfer.target : transfer.target.merge(row.slice('file', 'parts'))
    @notice.record(id: row[kind], kind: kind, direction: transfer.direction, party: row['party'], bytes: row['bytes'], total: total, target: target)
  end

  # Ends the hold row for good, whether or not it was approved yet.
  def close_hold(row, state) = %w[held approved].each { |from| @notice.move(row['hold'], from: from, to: state) }

  # Lets the next request take the row over at once, then answers `busy`. If
  # even that fails, the row waits out CLAIM_SECONDS instead.
  #
  # uncount is the hour the bytes were counted in. It takes them off the
  # window, but only once the row is known not to say they are counted. A fault can then count bytes twice, never zero
  # times.
  def give_back(transfer, row, what, error, uncount: nil)
    @log.call(JSON.generate(msg: what, err: error.class.name))
    begin
      set = uncount ? { 'claimed' => 0, 'counted' => 0, 'alert_total' => 0 } : { 'claimed' => 0 }
      cleared = @store.change_row(transfer.pk, set, expect: { 'state' => 'new', 'claimed' => row['claimed'] })
      @window.give_back(transfer.direction, row['bytes'], hour: uncount, tapped: row['tapped'] == 1) if uncount && cleared
    rescue StandardError => e
      @log.call(JSON.generate(msg: 'give back', err: e.class.name))
    end
    busy!
  end

  # Moves a waiting row on if it can move: an approved hold starts, a lapsed
  # one ends, and a start that was cut short is taken over.
  def advance(transfer, row)
    case row['state']
    when 'held' then release(transfer, row)
    when 'new' then take_over(transfer, row)
    else row
    end
  end

  def take_over(transfer, row)
    busy! if row['claimed'] > now - CLAIM_SECONDS
    # An approval does not outlive the row it was given for.
    if row['ttl'] <= now
      change(transfer.pk, { 'state' => 'cancelled' }, from: 'new')
      return transfer.load.call
    end
    claimed = @store.change_row(transfer.pk, { 'claimed' => now }, expect: { 'state' => 'new', 'claimed' => row['claimed'] })
    busy! unless claimed
    close_hold(row, 'started') if row['tapped'] == 1
    launch(transfer, row.merge('claimed' => now), again: true)
  end

  def release(transfer, row)
    hold = @notice.find(row['hold'])
    unless hold
      change(transfer.pk, { 'state' => 'cancelled' }, from: 'held')
      return transfer.load.call
    end
    return row unless hold['state'] == 'approved' && approves?(hold, transfer, row)

    # The row remembers the tap before the hold is spent, so a crash between
    # the two loses neither the approval nor the count.
    tap = { 'state' => 'new', 'tapped' => 1, 'counted' => 0, 'claimed' => now }
    busy! unless change(transfer.pk, tap, from: 'held')
    close_hold(row, 'started')
    launch(transfer, row.merge(tap))
  end

  # The approval must be for this party, this direction and this many bytes.
  def approves?(hold, transfer, row)
    hold.values_at('kind', 'direction', 'party', 'bytes') == [ 'hold', transfer.direction, row['party'], row['bytes'] ] &&
      transfer.target.all? { |name, value| hold[name] == value }
  end

  def retried_create(id, party, size)
    row = own(id, party)
    raise Refused.new(409, 'size_mismatch') unless row['size'] == size

    finished!(row = advance(upload(id), row))
    row
  end

  # An open grant with nothing left, or one asked for with other parameters, is
  # `grant_used`: the client picks a new id.
  def retried_download(id, party, file, count)
    grant = own_grant(id, party)
    raise Refused.new(409, 'grant_used') unless grant.values_at('file', 'parts') == [ file, count ]

    grant = advance(download(id), grant)
    return grant if grant['state'] == 'held'

    started!(grant)
    raise Refused.new(409, 'grant_used') if grant['left'].zero?

    grant
  end

  # Checks what S3 really holds against the server's own numbers, then
  # completes. Only the sizes S3 reports count here.
  def finish(id, row)
    layout = layout_of(row)
    parts = all_parts(id, row)
    unless parts.map { |p| p[:n] } == (1..row['parts']).to_a && parts.all? { |p| p[:size] == InboxRemote::Team.part_length(layout, p[:n]) } &&
           parts.sum { |p| p[:size] } == row['bytes']
      row = settle(id, row)
      return row if row['state'] == 'complete'

      change(file_pk(id), { 'state' => 'failed' }, from: 'completing')
      abort_upload(id, row)
      raise Refused.new(409, 'size_mismatch')
    end
    @bucket.complete(key: key(id, row), upload_id: row['upload_id'], object_size: row['bytes'], parts: parts)
    mark_complete(id, row)
  rescue Refused
    raise
  rescue StandardError => e
    # An earlier request may have finished it: then the upload is gone and the
    # object is there.
    row = settle(id, row)
    return row unless row['state'] == 'completing'

    @log.call(JSON.generate(msg: 'complete', err: e.class.name))
    busy! if row['upload_until'] + DAY > now
    change(file_pk(id), { 'state' => 'failed' }, from: 'completing')
    file(id)
  end

  def all_parts(id, row)
    parts = []
    loop do
      page = @bucket.parts(key: key(id, row), upload_id: row['upload_id'], after: parts.empty? ? 0 : parts.last[:n], max: LIST_PAGE)
      parts.concat(page)
      return parts if page.size < LIST_PAGE
    end
  end

  # A completing file whose object is there at the right size is complete.
  def settle(id, row)
    @bucket.exists?(key: key(id, row)) == row['bytes'] ? mark_complete(id, row) : row
  end

  # The 7 days start at the end of the upload window at the latest: S3 counts
  # its own deletion from the start of the upload.
  def mark_complete(id, row)
    expires = [ now, row['upload_until'] ].min + KEEP
    change(file_pk(id), { 'state' => 'complete', 'expires_at' => expires, 'ttl' => expires + DAY }, from: 'completing')
    file(id)
  end

  # Cancelling again also finishes a cancel that died before the hold closed.
  def stop(pk)
    InboxUsageWindow::TRIES.times do
      row = yield
      next unless ENDED.include?(row['state']) || change(pk, { 'state' => 'cancelled' }, from: row['state'])

      close_hold(row, 'cancelled')
      return ENDED.include?(row['state']) ? row : row.merge('state' => 'cancelled')
    end
    busy!
  end

  # Best effort: the bucket's lifecycle aborts whatever is left.
  def abort_upload(id, row)
    @bucket.abort(key: key(id, row), upload_id: row['upload_id']) if row['upload_id'] && !row['expires_at']
  rescue StandardError => e
    @log.call(JSON.generate(msg: 'abort', err: e.class.name))
  end

  # Takes parts and bytes off the grant, all or nothing.
  def take(id, count, bytes)
    InboxUsageWindow::TRIES.times do
      grant = grant(id)
      started!(grant)
      raise Refused.new(409, 'grant_used') if grant['left'] < count || grant['bytes_left'] < bytes

      set = { 'left' => grant['left'] - count, 'bytes_left' => grant['bytes_left'] - bytes, 'rev' => grant['rev'] + 1 }
      return if @store.change_row(grant_pk(id), set, expect: { 'rev' => grant['rev'], 'state' => 'open' })
    end
    busy!
  end

  def change(pk, set, from:) = @store.change_row(pk, set, expect: { 'state' => from })

  # Reading rows, with who may see them.

  def file(id) = (@store.row(file_pk(id)) if id.match?(ID)) || missing!
  def grant(id) = (@store.row(grant_pk(id)) if id.match?(ID)) || missing!

  def readable(id, party)
    row = file(id)
    raise Refused.new(403, 'not_recipient') unless row['party'] == party || row['wraps'].key?(party)

    row
  end

  def own(id, party)
    row = readable(id, party)
    raise Refused.new(403, 'forbidden') unless row['party'] == party

    row
  end

  def own_grant(id, party)
    row = grant(id)
    raise Refused.new(403, 'forbidden') unless row['party'] == party

    row
  end

  def open_upload(id, party)
    row = advance(upload(id), own(id, party))
    raise Refused.new(423, 'held', hold: row['hold']) if row['state'] == 'held'
    raise Refused.new(410, 'upload_closed') unless row['state'] == 'open' && row['upload_until'] > now

    row
  end

  def downloadable(id, party)
    row = readable(id, party)
    row = settle(id, row) if row['state'] == 'completing'
    raise Refused.new(410, 'expired') if ENDED.include?(row['state'])

    check_not_expired(row)
    # Not finished uploading yet.
    missing! unless row['state'] == 'complete'
    row
  end

  def started!(grant)
    raise Refused.new(423, 'held', hold: grant['hold']) if grant['state'] == 'held'
    raise Refused.new(410, 'expired') unless grant['state'] == 'open' && grant['until'] > now
  end

  def finished!(row)
    raise Refused.new(410, 'upload_closed') if ENDED.include?(row['state'])
  end

  def check_not_expired(row)
    raise Refused.new(410, 'expired') if row['expires_at'] && row['expires_at'] <= now
  end

  # Checking input.

  def checked_wraps(list)
    bad!('recipients is a list of wraps') unless list.is_a?(Array) && !list.empty? && list.all?(Hash)
    wraps = list.to_h { |wrap| [ wrap['party'], wrap.slice('party', *WRAP_LIMITS.keys) ] }
    bad!('each recipient is named once') unless wraps.size == list.size
    bad!('every recipient must be a current party') unless (wraps.keys - @parties).empty?
    good = wraps.values.all? { |wrap| WRAP_LIMITS.all? { |name, limit| wrap[name].is_a?(String) && wrap[name].bytesize.between?(1, limit) } }
    good ? wraps : bad!('a wrap has key, eph and box')
  end

  def layout_for(size)
    InboxRemote::Team.layout(size)
  rescue InboxRemote::Team::TooBig
    raise Refused.new(413, 'too_big', max_bytes: InboxRemote::Team::MAX_PART * InboxRemote::Team::MAX_PARTS)
  end

  # From the row, so a later change to the layout rule cannot move the parts
  # of a file that is already stored.
  def layout_of(row) = { size: row['size'], part_bytes: row['part_bytes'], parts: row['parts'], object_bytes: row['bytes'], prefix: row['prefix'] }

  def batch(input)
    list = (input || {})['parts']
    bad!("parts is a list of 1 to #{BATCH}") unless list.is_a?(Array) && list.size.between?(1, BATCH)
    list
  end

  def part_number(number, row)
    bad!("a part number is from 1 to #{row['parts']}") unless number.is_a?(Integer) && number.between?(1, row['parts'])
    number
  end

  def distinct!(numbers)
    bad!('each part is named once') unless numbers.uniq.size == numbers.size
  end

  def bad!(hint) = raise(Refused.new(400, 'bad_body', hint: hint))
  def busy! = raise(Refused.new(503, 'busy'))
  def missing! = raise(Refused.new(404, 'not_found'))

  # No URL outlives the access it was given for.
  def url_seconds(limit) = [ URL_SECONDS, limit - now ].min

  def upload_view(id, row)
    { id: id, state: row['state'], part_bytes: row['part_bytes'], parts: row['parts'], object_bytes: row['bytes'],
      upload_until: row['upload_until'] && iso(row['upload_until']), hold: (row['hold'] if row['state'] == 'held') }.compact
  end

  def grant_view(id, row)
    { id: id, state: row['state'], parts: row['parts'], hold: (row['hold'] if row['state'] == 'held') }.compact
  end

  def file_pk(id) = "file##{id}"
  def grant_pk(id) = "grant##{id}"
  def key(id, row) = "#{row['prefix']}/#{id}"
  def now = @now.call.to_i
  def iso(seconds) = Time.at(seconds).utc.iso8601
end
