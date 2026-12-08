# frozen_string_literal: true

module InboxRemote
  # An in-memory stand-in for the DynamoDB client InboxDynamoStore uses, for tests
  # and `remote selftest`. Keeps items per pk in insert order (sk order
  # here), enough for put_item (with attribute_not_exists), update_item SET
  # ttl, and query.
  class MemoryDynamo
    class ConditionalCheckFailedException < StandardError; end
    Output = Struct.new(:items)

    attr_reader :items

    # clock gives the time TTL deletion runs at: an item whose ttl has passed
    # is gone, as DynamoDB's sweep would eventually make it.
    def initialize(clock: nil)
      @items = Hash.new { |h, k| h[k] = [] }
      @clock = clock
    end

    def put_item(item:, condition_expression: nil, **)
      expire!
      raise ConditionalCheckFailedException if condition_expression == 'attribute_not_exists(pk)' && @items[item['pk']].any?

      @items[item['pk']] << item.dup
    end

    def expire!
      return unless @clock

      now = @clock.call.to_i
      @items.each_value { |list| list.reject! { |it| it['ttl'] && it['ttl'] <= now } }
    end

    def update_item(key:, expression_attribute_values:, **)
      @items[key['pk']].each { |it| it['ttl'] = expression_attribute_values[':t'] if it['sk'] == key['sk'] }
    end

    def query(expression_attribute_values:, limit: nil, scan_index_forward: true, **)
      vals = expression_attribute_values
      out = @items[vals[':pk']].select do |it|
        (!vals.key?(':since') || it['sk'] > vals[':since']) && (!vals.key?(':v') || it['sk'].start_with?(vals[':v']))
      end
      out = out.reverse unless scan_index_forward
      Output.new(limit ? out.first(limit) : out)
    end
  end
end
