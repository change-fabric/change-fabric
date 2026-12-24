# frozen_string_literal: true

require 'time'
require_relative 'store'

module CfRemote
  # Spending plus the estimate would pass the month's cap.
  class OverCap < StandardError; end

  # Month-to-date spend per channel at `ledger/<yyyy-mm>.json`:
  # { channel => { 'usd' => completed total, 'attempts' => [...],
  #                'open' => { id => { 'runner', 'estimate_usd', 'expires_at',
  #                                    'month' } } } }.
  # A request reserves the worst case of all its runners in one write before
  # it launches, and the cap counts completed spend plus every reservation not
  # yet expired, so two requests cannot both be admitted against the same
  # headroom. Completion replaces a reservation with the actual cost, once per
  # run_ref. A reservation is cancelled only when its runner certainly never
  # launched; any other failure leaves it to expire, so the one failure mode
  # is over-reserving, and it heals. Every change is one read-modify-write
  # under If-Match, retried on conflict. The cap is one account-wide figure
  # across channels. Shared implementation until the compute channels' ledger
  # lands.
  class Ledger
    TRIES = 5

    def initialize(store)
      @store = store
    end

    def key(month) = "ledger/#{month}.json"

    def read(month) = @store.get(key(month))&.first || {}

    # Completed spend plus reservations still live at now.
    def spent(month, now:) = committed(read(month), now)

    def reserved(month, now:) = read(month).values.sum { |c| open_total(c, now) }

    # [channel, id, reservation] for every reservation past its expires_at.
    def expired(month, now:)
      read(month).flat_map do |channel, c|
        (c['open'] || {}).reject { |_, o| live?(o, now) }.map { |id, o| [ channel, id, o ] }
      end
    end

    # Reserves every entry ({ 'id', 'runner', 'estimate_usd', 'expires_at' })
    # in one conditional write, or raises OverCap and writes nothing, so a
    # request never holds part of its reservations.
    def reserve_all!(month:, channel:, entries:, cap_usd:, now:)
      estimate = entries.sum { |e| e.fetch('estimate_usd') }
      update(month) do |data|
        total = committed(data, now)
        if total + estimate > cap_usd
          raise OverCap, format('month %<m>s: spent %<s>.2f + estimate %<e>.2f exceeds cap %<c>.2f USD',
                                m: month, s: total, e: estimate, c: cap_usd)
        end
        open = row(data, channel)['open']
        entries.each { |e| open[e.fetch('id')] = e.except('id').merge('month' => month) }
      end
    end

    # Drops every expired reservation; returns how many.
    def close_expired(month:, now:)
      closed = 0
      update(month) do |data|
        closed = 0
        data.each_value do |c|
          open = c['open'] || {}
          before = open.size
          open.select! { |_, o| live?(o, now) }
          closed += before - open.size
        end
      end
      closed
    end

    # Moves a reservation to its run_ref once the run has one.
    def rekey(month:, channel:, from:, to:)
      update(month) do |data|
        open = row(data, channel)['open']
        open[to] = open.delete(from) if open.key?(from)
      end
    end

    def cancel(month:, channel:, id:)
      update(month) { |data| row(data, channel)['open'].delete(id) }
    end

    # True when run_ref holds a reservation or a recorded cost in month.
    def knows?(month:, channel:, run_ref:)
      r = read(month)[channel] || {}
      (r['open'] || {}).key?(run_ref) || Array(r['attempts']).any? { |a| a['run_ref'] == run_ref }
    end

    # Records a finished run's cost and drops its reservation. A run_ref
    # already recorded is left alone, so a second waiter charges nothing.
    def complete(month:, channel:, entry:)
      recorded = true
      update(month) do |data|
        r = row(data, channel)
        recorded = r['attempts'].none? { |a| a['run_ref'] == entry.fetch('run_ref') }
        next unless recorded

        r['open'].delete(entry['run_ref'])
        r['attempts'] << entry
        r['usd'] = (r['usd'].to_f + entry.fetch('usd')).round(4)
      end
      recorded
    end

    private

    def committed(data, now)
      data.values.sum { |c| c['usd'].to_f + open_total(c, now) }
    end

    # An open reservation counts against the cap until it expires: a run that
    # launched but whose bookkeeping failed is over-reserved for at most its
    # longest run plus a margin, then heals.
    def live?(reservation, now)
      expires = reservation['expires_at']
      expires.nil? || Time.iso8601(expires) > now
    rescue ArgumentError
      true
    end

    def open_total(row, now) = (row['open'] || {}).values.select { |o| live?(o, now) }.sum { |o| o['estimate_usd'].to_f }

    def row(data, channel)
      r = data[channel] ||= {}
      r['usd'] ||= 0.0
      r['attempts'] ||= []
      r['open'] ||= {}
      r
    end

    def update(month)
      TRIES.times do
        data, etag = @store.get(key(month))
        data ||= {}
        yield data
        return etag ? @store.put(key(month), data, if_match: etag) : @store.put(key(month), data, if_none_match: true)
      rescue Conflict
        next
      end
      raise Conflict, "ledger #{month} kept changing; not written"
    end
  end
end
