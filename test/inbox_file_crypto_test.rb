# frozen_string_literal: true

require "minitest/autorun"
require_relative "../scripts/inbox_remote/file_crypto"

class InboxFileCryptoTest < Minitest::Test
  C = InboxRemote::FileCrypto
  FID = "f" * 32
  # Fixed vector: private key is 32 bytes of 0x01, file key 32 bytes of 0x02.
  VECTOR_PRIVATE = ([ "302e020100300506032b656e04220420" ].pack("H*") + ("\x01".b * 32)).freeze
  VECTOR = {
    "wrap" => { "party" => "bob.mbp", "key" => "1a92-f238-52dc-908d-9731-6a3b-1357-8281",
                "eph" => "Naj2WldqkFMRNUyfRgx0zLpofz2nkdnT51KSmr3hbnM=",
                "box" => "9+onERjlh/lbn0EEOjvPqwX6Wvau5MmGuPXC4lQD0GgkHUM4qxVS4Ai9QSHuKFpX1eSZNPkpeaVsnWjn" },
    "part" => "Q+QxlMm4cr1EVectsJgg5zGhmVz+kcSe4kNinyGWd5aqWE4oZxwu0w=="
  }.freeze

  def setup
    @bob = C.generate
    @bob_raw = C.public_raw(@bob)
    @key = C.new_file_key
  end

  def test_file_round_trip
    wrapped = C.wrap(@key, @bob_raw, file_id: FID, party: "bob.mbp")
    key = C.unwrap(wrapped, @bob, file_id: FID, party: "bob.mbp")
    assert_equal @key, key
    blob = C.seal_part(key, "payload", file_id: FID, number: 2, parts: 3, size: 7)
    assert_equal 7 + C::OVERHEAD, blob.bytesize
    assert_equal "payload", C.open_part(key, blob, file_id: FID, number: 2, parts: 3, size: 7)
    text = C.seal_manifest(key, { "name" => "a.txt", "size" => 7 }, file_id: FID)
    assert_equal "a.txt", C.open_manifest(key, text, file_id: FID)["name"]
  end

  def test_empty_part
    blob = C.seal_part(@key, "", file_id: FID, number: 1, parts: 1, size: 0)
    assert_equal C::OVERHEAD, blob.bytesize
    assert_equal "", C.open_part(@key, blob, file_id: FID, number: 1, parts: 1, size: 0)
  end

  def test_wrong_recipient_cannot_unwrap
    wrapped = C.wrap(@key, @bob_raw, file_id: FID, party: "bob.mbp")
    assert_raises(C::Invalid) { C.unwrap(wrapped, C.generate, file_id: FID, party: "bob.mbp") }
  end

  def test_swapped_party_or_file_does_not_unwrap
    wrapped = C.wrap(@key, @bob_raw, file_id: FID, party: "bob.mbp")
    assert_raises(C::Invalid) { C.unwrap(wrapped, @bob, file_id: FID, party: "carol.mbp") }
    assert_raises(C::Invalid) { C.unwrap(wrapped, @bob, file_id: "e" * 32, party: "bob.mbp") }
  end

  def test_moved_part_does_not_open
    blob = C.seal_part(@key, "data", file_id: FID, number: 1, parts: 2, size: 8)
    assert_raises(C::Invalid) { C.open_part(@key, blob, file_id: FID, number: 2, parts: 2, size: 8) }
    assert_raises(C::Invalid) { C.open_part(@key, blob, file_id: "e" * 32, number: 1, parts: 2, size: 8) }
    assert_raises(C::Invalid) { C.open_part(@key, blob, file_id: FID, number: 1, parts: 3, size: 8) }
  end

  def test_truncated_blob
    assert_raises(C::Invalid) { C.open_part(@key, "x".b * 27, file_id: FID, number: 1, parts: 1, size: 0) }
    blob = C.seal_part(@key, "data", file_id: FID, number: 1, parts: 1, size: 4)
    assert_raises(C::Invalid) { C.open_part(@key, blob.byteslice(0, blob.bytesize - 1), file_id: FID, number: 1, parts: 1, size: 4) }
  end

  def test_changed_byte
    blob = C.seal_part(@key, "data", file_id: FID, number: 1, parts: 1, size: 4)
    [ 0, 13, blob.bytesize - 1 ].each do |i|
      bad = blob.dup
      bad.setbyte(i, bad.getbyte(i) ^ 1)
      assert_raises(C::Invalid) { C.open_part(@key, bad, file_id: FID, number: 1, parts: 1, size: 4) }
    end
  end

  def test_zero_and_short_public_keys_are_refused
    assert_raises(C::Invalid) { C.public_from("short") }
    zero = "\x00".b * 32
    assert_raises(StandardError) { C.wrap(@key, zero, file_id: FID, party: "bob.mbp") }
  end

  def test_fingerprint_format
    fp = C.fingerprint(@bob_raw)
    assert_match(/\A(\h{4}-){7}\h{4}\z/, fp)
    assert_equal fp, C.fingerprint(@bob_raw)
    refute_equal fp, C.fingerprint(C.public_raw(C.generate))
  end

  def test_message_round_trip
    key = C.new_file_key
    text = C.seal_message(key, { "subject" => "s", "body" => "b" }, id: "m1", from: "alice.mbp", mailbox: "demo.bob")
    refute_includes text, "subject"
    assert_equal "b", C.open_message(key, text, id: "m1", from: "alice.mbp", mailbox: "demo.bob")["body"]
  end

  def test_message_moved_to_another_mailbox_or_sender
    key = C.new_file_key
    text = C.seal_message(key, { "body" => "b" }, id: "m1", from: "alice.mbp", mailbox: "demo.bob")
    assert_raises(C::Invalid) { C.open_message(key, text, id: "m1", from: "alice.mbp", mailbox: "demo.carol") }
    assert_raises(C::Invalid) { C.open_message(key, text, id: "m1", from: "carol.mbp", mailbox: "demo.bob") }
    assert_raises(C::Invalid) { C.open_message(key, text, id: "m2", from: "alice.mbp", mailbox: "demo.bob") }
  end

  def test_bad_base64
    assert_raises(C::Invalid) { C.open_message(@key, "not base64!", id: "m", from: "a", mailbox: "b") }
  end

  def test_fixed_vector_opens
    private_key = OpenSSL::PKey.read(VECTOR_PRIVATE)
    assert_equal VECTOR["wrap"]["key"], C.fingerprint(C.public_raw(private_key))
    key = C.unwrap(VECTOR["wrap"], private_key, file_id: FID, party: "bob.mbp")
    assert_equal "\x02".b * 32, key
    blob = VECTOR["part"].unpack1("m0")
    assert_equal "hello vector", C.open_part(key, blob, file_id: FID, number: 1, parts: 1, size: 12)
  end
end
