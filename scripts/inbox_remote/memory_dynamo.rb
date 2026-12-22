# frozen_string_literal: true

module InboxRemote
  # An in-memory stand-in for the DynamoDB client InboxDynamoStore uses, for tests
  # and `remote selftest`. Keeps items per pk in insert order, enough for
  # put_item (replacing a row with the same pk and sk, with attribute_not_exists,
  # version and state conditions), update_item with plain SET forms, and query,
  # which ends a page at PAGE_BYTES with a last_evaluated_key as DynamoDB does.
  class MemoryDynamo
    class ConditionalCheckFailedException < StandardError; end
    Output = Struct.new(:items, :last_evaluated_key)
    PAGE_BYTES = 1024 * 1024

    attr_reader :items

    # clock gives the time TTL deletion runs at: an item whose ttl has passed
    # is gone, as DynamoDB's sweep would eventually make it.
    def initialize(clock: nil)
      @items = Hash.new { |h, k| h[k] = [] }
      @clock = clock
    end

    def put_item(item:, condition_expression: nil, expression_attribute_values: nil, expression_attribute_names: nil, **)
      expire!
      current = find(item['pk'], item['sk'])
      check!(current, condition_expression, expression_attribute_values, expression_attribute_names)
      if current
        current.replace(item.dup)
      else
        @items[item['pk']] << item.dup
      end
    end

    def expire!
      return unless @clock

      now = @clock.call.to_i
      @items.each_value { |list| list.reject! { |it| it['ttl'] && it['ttl'] <= now } }
    end

    # Applies `SET a = :x, #b = :y`. Anything else is a test error, not a silent no-op.
    def update_item(key:, expression_attribute_values: {}, update_expression: nil, expression_attribute_names: nil,
                    condition_expression: nil, **)
      expire!
      current = find(key['pk'], key['sk'])
      check!(current, condition_expression, expression_attribute_values, expression_attribute_names)
      return unless current

      assignments(update_expression, expression_attribute_names).each do |name, value|
        current[name] = expression_attribute_values.fetch(value)
      end
    end

    # A read that is not strongly consistent may miss a row just written. Here
    # it misses every row, so code that forgets to ask for one fails its tests.
    def query(expression_attribute_values:, limit: nil, scan_index_forward: true, consistent_read: false, **)
      return Output.new([], nil) unless consistent_read

      vals = expression_attribute_values
      out = @items[vals[':pk']].select do |it|
        (!vals.key?(':since') || it['sk'] > vals[':since']) && (!vals.key?(':v') || it['sk'].start_with?(vals[':v'])) &&
          (!vals.key?(':sk') || it['sk'] == vals[':sk'])
      end
      out = out.sort_by { |it| it['sk'] }
      out = out.reverse unless scan_index_forward
      page = page_of(out, limit)
      Output.new(page, page.size < out.size ? page.last.slice('pk', 'sk') : nil)
    end

    private

    # The item that crosses the byte limit is the last one of its page.
    def page_of(items, limit)
      bytes = 0
      items.first(limit || items.size).take_while do |it|
        room = bytes < PAGE_BYTES
        bytes += it.sum { |name, value| name.bytesize + value.to_s.bytesize }
        room
      end
    end

    def find(pk, sk) = @items[pk].find { |it| it['sk'] == sk }

    def assignments(expression, names)
      body = expression.to_s.strip.sub(/\ASET\s+/i, '')
      raise ArgumentError, "unsupported update expression: #{expression}" if body.empty? || body == expression.to_s.strip

      body.split(',').map do |part|
        name, value = part.split('=').map(&:strip)
        raise ArgumentError, "unsupported update expression: #{expression}" unless value&.start_with?(':')

        [ (names || {}).fetch(name, name), value ]
      end
    end

    # A condition is `clause (AND clause)*` where a clause may be OR-joined:
    # attribute_not_exists(pk), attribute_exists(pk), or `name = :value`.
    def check!(current, expression, values, names)
      return if expression.nil?

      ok = expression.split(/\s+AND\s+/i).all? do |group|
        group.split(/\s+OR\s+/i).any? { |clause| clause_true?(current, clause.strip, values || {}, names || {}) }
      end
      raise ConditionalCheckFailedException unless ok
    end

    def clause_true?(current, clause, values, names)
      case clause
      when /\Aattribute_not_exists\(\w+\)\z/ then current.nil?
      when /\Aattribute_exists\(\w+\)\z/ then !current.nil?
      when /\A(#?\w+)\s*=\s*(:\w+)\z/
        name = names.fetch(::Regexp.last_match(1), ::Regexp.last_match(1))
        !current.nil? && current[name] == values.fetch(::Regexp.last_match(2))
      else raise ArgumentError, "unsupported condition: #{clause}"
      end
    end
  end
end
