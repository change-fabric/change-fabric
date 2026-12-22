# frozen_string_literal: true

# Rolling 24 hour byte totals for the whole inbox, one per direction ("up",
# "down"), in one DynamoDB item each: 25 hourly buckets and a version. Every
# reserve is a compare-and-swap on the version, so two transfers racing for
# the last bytes cannot both pass. `tapped` bytes were approved by the owner:
# they count toward the alert, never toward the next hold.
class InboxUsageWindow
  HOURS = 24
  TRIES = 8
  Contended = Class.new(StandardError)
  Result = Struct.new(:held, :alert, :total, :hour, keyword_init: true)

  def initialize(store:, alert_bytes:, hold_bytes:, now: -> { Time.now.utc })
    @store, @alert, @hold, @now = store, alert_bytes, hold_bytes, now
  end

  # tapped: true skips the hold check. A held reserve records nothing. The
  # result's `hour` names the bucket, for give_back.
  def reserve(direction, bytes, tapped: false)
    update(direction) do |buckets, hour|
      total = sum(buckets, 'all')
      return Result.new(held: true, alert: false, total: total) if !tapped && total - sum(buckets, 'tapped') + bytes >= @hold

      bucket = (buckets[hour] ||= { 'all' => 0, 'tapped' => 0 })
      bucket['all'] += bytes
      bucket['tapped'] += bytes if tapped
      Result.new(held: false, alert: total < @alert && total + bytes >= @alert, total: total + bytes, hour: hour.to_i)
    end
  end

  # Takes bytes off the bucket they were counted in. When they are not there,
  # because the hour has left the window, nothing changes: a bucket below zero
  # would let later transfers past the hold.
  def give_back(direction, bytes, hour:, tapped:)
    update(direction) do |buckets, _now|
      bucket = buckets[hour.to_i.to_s]
      keys = tapped ? %w[all tapped] : %w[all]
      keys.each { |key| bucket[key] -= bytes } if bucket && keys.all? { |key| bucket[key].to_i >= bytes }
    end
  end

  private

  def update(direction)
    TRIES.times do
      item = @store.usage(direction) || { 'version' => 0, 'buckets' => {} }
      hour = @now.call.to_i / 3600
      buckets = item['buckets'].select { |h, _| h.to_i >= hour - HOURS }.transform_values(&:dup)
      result = yield(buckets, hour.to_s)
      return result if @store.swap_usage(direction, buckets, from: item['version'].to_i)
    end
    raise Contended
  end

  def sum(buckets, key) = buckets.values.sum { |b| b[key].to_i }
end
