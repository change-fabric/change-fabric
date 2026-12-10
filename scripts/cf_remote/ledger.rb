# frozen_string_literal: true

require_relative 'store'

module CfRemote
  # Spending plus the estimate would pass the month's cap.
  class OverCap < StandardError; end

  # Month-to-date spend per channel at `ledger/<yyyy-mm>.json`:
  # { channel => { 'usd' => completed total, 'attempts' => [...],
  #                'open' => { id => { 'runner', 'estimate_usd' } } } }.
  # A request reserves its worst case under 'open' before it launches, and the
  # cap counts completed spend plus every open reservation, so two requests
  # cannot both be admitted against the same headroom. Completion replaces the
  # reservation with the actual cost, once per run_ref. Every change is one
  # read-modify-write under If-Match, retried on conflict. The cap is one
  # account-wide figure across channels. Shared implementation until the
  # compute channels' ledger lands.
  class Ledger
    TRIES = 5

    def initialize(store)
      @store = store
    end

    def key(month) = "ledger/#{month}.json"

    def read(month) = @store.get(key(month))&.first || {}

    # Completed spend plus open reservations.
    def spent(month) = committed(read(month))

    def reserved(month) = read(month).values.sum { |c| open_total(c) }

    # Reserves estimate_usd under id, or raises OverCap without writing.
    def reserve!(month:, channel:, id:, runner:, estimate_usd:, cap_usd:)
      update(month) do |data|
        total = committed(data)
        if total + estimate_usd > cap_usd
          raise OverCap, format('month %<m>s: spent %<s>.2f + estimate %<e>.2f exceeds cap %<c>.2f USD',
                                m: month, s: total, e: estimate_usd, c: cap_usd)
        end
        row(data, channel)['open'][id] = { 'runner' => runner, 'estimate_usd' => estimate_usd, 'month' => month }
      end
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

    def committed(data)
      data.values.sum { |c| c['usd'].to_f + open_total(c) }
    end

    def open_total(row) = (row['open'] || {}).values.sum { |o| o['estimate_usd'].to_f }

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
