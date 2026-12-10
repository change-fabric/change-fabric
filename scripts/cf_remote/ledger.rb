# frozen_string_literal: true

require_relative 'store'

module CfRemote
  # Spending plus the estimate would pass the month's cap.
  class OverCap < StandardError; end

  # Month-to-date spend per channel at `ledger/<yyyy-mm>.json`:
  # { channel => { 'usd' => total, 'attempts' => [...] } }. The cap is one
  # account-wide figure across channels. Appends use If-Match so concurrent
  # writers never drop an entry. Shared implementation until the compute
  # channels' ledger lands.
  class Ledger
    def initialize(store)
      @store = store
    end

    def key(month) = "ledger/#{month}.json"

    def read(month) = @store.get(key(month))&.first || {}

    def spent(month) = read(month).values.sum { |c| c['usd'].to_f }

    # Raises OverCap when spent plus estimate exceeds cap. Read-only.
    def check!(month:, estimate_usd:, cap_usd:)
      total = spent(month)
      return total if total + estimate_usd <= cap_usd

      raise OverCap, format('month %<m>s: spent %<s>.2f + estimate %<e>.2f exceeds cap %<c>.2f USD',
                            m: month, s: total, e: estimate_usd, c: cap_usd)
    end

    def append(month:, channel:, entry:, tries: 5)
      tries.times do
        data, etag = @store.get(key(month))
        data ||= {}
        row = data[channel] ||= { 'usd' => 0.0, 'attempts' => [] }
        row['attempts'] << entry
        row['usd'] = (row['usd'].to_f + entry.fetch('usd')).round(4)
        return etag ? @store.put(key(month), data, if_match: etag) : @store.put(key(month), data, if_none_match: true)
      rescue Conflict
        next
      end
      raise Conflict, "ledger #{month} kept changing; entry not written"
    end
  end
end
