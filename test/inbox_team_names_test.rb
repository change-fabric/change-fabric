# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../scripts/inbox_remote/team"

class InboxTeamNamesTest < Minitest::Test
  T = InboxRemote::Team

  def test_person_and_validity
    assert_equal "alice", T.person("alice.mbp")
    assert_equal "alice", T.person("alice")
    assert T.valid_party?("alice.mbp")
    assert T.valid_party?("alice")
    refute T.valid_party?("Alice.mbp")
    refute T.valid_party?("alice.mbp.x")
    refute T.valid_party?("1alice")
    refute T.valid_party?("a" * 13)
    refute T.valid_party?("alice." + "a" * 17)
    refute T.valid_party?("")
  end

  def test_reserved
    %w[all everyone inbox-system everyone.x].each { |p| assert T.reserved?(p), p }
    refute T.reserved?("alice.mbp")
  end

  def test_mailboxes
    assert_equal [ "demo.ALL" ], T.mailboxes("demo", "everyone")
    assert_equal [ "demo.alice" ], T.mailboxes("demo", "alice")
    assert_equal [ "demo.alice.mbp" ], T.mailboxes("demo", "alice.mbp")
  end

  def test_layout_small_and_empty
    l = T.layout(0)
    assert_equal 1, l[:parts]
    assert_equal 28, l[:object_bytes]
    assert_equal 28, T.part_length(l, 1)
    assert_equal 0..27, T.part_range(l, 1)
    assert_equal "s", l[:prefix]
  end

  def test_layout_parts_and_ranges_cover_the_object
    size = 40 * T::MIB + 5
    l = T.layout(size)
    assert_equal 16 * T::MIB, l[:part_bytes]
    assert_equal 3, l[:parts]
    lengths = (1..3).map { |n| T.part_length(l, n) }
    assert_equal l[:object_bytes], lengths.sum
    assert_equal 8 * T::MIB + 5 + 28, lengths.last
    assert_equal 0, T.part_range(l, 1).begin
    assert_equal T.part_range(l, 1).end + 1, T.part_range(l, 2).begin
    assert_equal l[:object_bytes] - 1, T.part_range(l, 3).end
  end

  def test_layout_exact_boundary
    l = T.layout(32 * T::MIB)
    assert_equal 2, l[:parts]
    assert_equal 16 * T::MIB + 28, T.part_length(l, 2)
  end

  def test_one_terabyte
    l = T.layout(10**12)
    assert_equal 8997, l[:parts]
    assert_equal "l", l[:prefix]
    assert_operator l[:parts], :<=, 9000
    assert_equal 106 * T::MIB, l[:part_bytes]
  end

  def test_prefix_switches_at_ten_gigabytes
    assert_equal "s", T.layout(10 * 1000**3 - 1)[:prefix]
    assert_equal "l", T.layout(10 * 1000**3)[:prefix]
  end

  def test_too_big_and_bad_part_numbers
    assert_raises(T::TooBig) { T.layout(T::MAX_PART * T::MAX_PARTS + 1) }
    assert_raises(ArgumentError) { T.layout(-1) }
    l = T.layout(10)
    assert_raises(ArgumentError) { T.part_length(l, 0) }
    assert_raises(ArgumentError) { T.part_length(l, 2) }
  end

  def test_contract_fixture_lists_every_new_route
    data = JSON.parse(File.read(File.expand_path("fixtures/inbox_remote/team_contract.json", __dir__)))
    assert_equal 14, data["routes"].size
    assert_equal 9, data["errors"].size
    data["routes"].each { |r| refute_nil r["response"], r["path"] }
  end
end
