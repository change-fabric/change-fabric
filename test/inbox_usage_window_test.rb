# frozen_string_literal: true

require "minitest/autorun"
require_relative "../scripts/inbox_remote/usage_window"

class InboxUsageWindowTest < Minitest::Test
  ALERT = 50
  HOLD = 250

  # A store with the compare-and-swap InboxUsageWindow needs.
  class Store
    attr_accessor :items, :lose_next

    def initialize = (@items = {}; @lose_next = 0)

    def usage(direction) = @items[direction]&.then { |i| Marshal.load(Marshal.dump(i)) }

    def swap_usage(direction, buckets, from:)
      if @lose_next.positive?
        @lose_next -= 1
        return false
      end
      return false unless (@items[direction]&.fetch("version") || 0) == from

      @items[direction] = { "version" => from + 1, "buckets" => buckets }
      true
    end
  end

  def setup
    @store = Store.new
    @time = Time.utc(2026, 12, 22, 12)
    @window = InboxUsageWindow.new(store: @store, alert_bytes: ALERT, hold_bytes: HOLD, now: -> { @time })
  end

  def test_bytes_go_back_to_the_hour_they_came_from_and_never_below_zero
    first = @window.reserve("up", 100)
    @time += 3600
    second = @window.reserve("up", 30, tapped: true)
    buckets = -> { @store.items["up"]["buckets"].values.map { |b| b.values_at("all", "tapped") } }
    @window.give_back("up", 100, hour: first.hour, tapped: false)
    assert_equal [ [ 0, 0 ], [ 30, 30 ] ], buckets.call
    @window.give_back("up", 100, hour: first.hour, tapped: false)
    @window.give_back("up", 31, hour: second.hour, tapped: true)
    @window.give_back("up", 1, hour: second.hour + 1, tapped: false)
    @window.give_back("up", 1, hour: nil, tapped: false)
    assert_equal [ [ 0, 0 ], [ 30, 30 ] ], buckets.call, "bytes that are not there are not taken"
    @time += 26 * 3600
    @window.give_back("up", 30, hour: second.hour, tapped: true)
    assert_empty buckets.call
  end

  def test_exactly_at_alert_threshold
    assert_equal false, @window.reserve("up", ALERT - 1).alert
    assert_equal true, @window.reserve("up", 1).alert
    assert_equal false, @window.reserve("up", 1).alert
  end

  def test_exactly_at_hold_threshold_waits
    assert_equal false, @window.reserve("up", HOLD - 1).held
    result = @window.reserve("up", 1)
    assert result.held
    assert_equal HOLD - 1, result.total
  end

  def test_held_reserve_records_nothing
    @window.reserve("up", 200)
    assert @window.reserve("up", 100).held
    assert_equal 200, @window.reserve("up", 10).total - 10
  end

  def test_small_transfer_passes_while_big_one_waits
    @window.reserve("up", 200)
    assert @window.reserve("up", 100).held
    refute @window.reserve("up", 10).held
  end

  def test_race_first_swap_fails_and_retries
    @store.lose_next = 1
    assert_equal 30, @window.reserve("up", 30).total
    assert_equal 30, @store.items["up"]["buckets"].values.sum { |b| b["all"] }
  end

  def test_race_gives_up
    @store.lose_next = 99
    assert_raises(InboxUsageWindow::Contended) { @window.reserve("up", 1) }
  end

  def test_tapped_bytes_count_toward_alert_not_next_hold
    result = @window.reserve("up", 300, tapped: true)
    refute result.held
    assert result.alert
    assert_equal 300, result.total
    refute @window.reserve("up", 100).held
    assert @window.reserve("up", 200).held
  end

  def test_hour_ages_out
    @window.reserve("up", 200)
    @time += 23 * 3600
    assert @window.reserve("up", 100).held
    @time += 2 * 3600
    result = @window.reserve("up", 100)
    refute result.held
    assert_equal 100, result.total
  end

  def test_up_and_down_are_apart
    @window.reserve("up", 200)
    result = @window.reserve("down", 200)
    refute result.held
    assert_equal 200, result.total
  end
end
