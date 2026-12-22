# frozen_string_literal: true

require "minitest/autorun"
require_relative "inbox_server_harness"
require_relative "../scripts/inbox_remote/file_store"

# The in-memory S3 and SNS the server tests build on.
class InboxMemoryFilesTest < Minitest::Test
  def setup
    @now = Time.utc(2026, 12, 22)
    @s3 = InboxRemote::MemoryFiles.new(clock: -> { @now })
    @key = "s/#{'a' * 32}"
    @upload = @s3.create_multipart(key: @key)
  end

  def sha(body) = Digest::SHA256.base64digest(body)

  def put(number, body, length: body.bytesize, sha256: sha(body), ttl: 900)
    signed = @s3.presign_part(key: @key, upload_id: @upload, number: number, length: length, sha256: sha256, ttl: ttl)
    @s3.put(signed[:url], body, signed[:headers].merge("content-length" => body.bytesize.to_s))
  end

  def test_part_round_trip_and_completion
    assert_equal 200, put(1, "aaaa").code
    assert_equal 200, put(2, "bb").code
    assert_equal [ [ 1, 4 ], [ 2, 2 ] ], @s3.parts(key: @key, upload_id: @upload).map { |p| [ p[:n], p[:size] ] }
    @s3.complete(key: @key, upload_id: @upload, object_size: 6)
    assert_equal 6, @s3.exists?(key: @key)
    range = @s3.presign_range(key: @key, range: 4..5)
    assert_equal "bb", @s3.get(range[:url], "bytes=4-5").body
    assert_equal 403, @s3.get(range[:url], "bytes=0-5").code
  end

  def test_wrong_length_and_checksum_are_refused
    assert_equal 403, put(1, "aaaa", length: 3).code
    assert_equal 400, put(1, "aaaa", sha256: sha("other")).code
  end

  def test_url_expires_by_clock
    signed = @s3.presign_part(key: @key, upload_id: @upload, number: 1, length: 1, sha256: sha("a"), ttl: 60)
    @now += 61
    assert_equal 403, @s3.put(signed[:url], "a", signed[:headers]).code
  end

  def test_complete_needs_consecutive_parts_and_right_size
    put(1, "aa")
    put(3, "cc")
    assert_raises(InboxRemote::MemoryFiles::Failure) { @s3.complete(key: @key, upload_id: @upload, object_size: 4) }
  end

  def test_can_be_told_to_fail_and_records_sns
    @s3.fail_next(:publish)
    assert_raises(InboxRemote::MemoryFiles::Failure) { @s3.publish(topic: "t", subject: "s", message: "m") }
    @s3.publish(topic: "t", subject: "s", message: "m")
    assert_equal 1, @s3.published.size
  end
end

# The file, download, threshold and owner-notice routes, over the in-memory
# stores. Sizes are small and the thresholds are set to match.
class InboxFilesServerTest < Minitest::Test
  include InboxServerHarness

  DAY = 86_400
  MIB = 1024 * 1024
  PART = 16 * MIB
  STORED = PART + 28
  ID = "0123456789abcdef0123456789abcdef"
  CONTRACT = JSON.parse(File.read(File.expand_path("fixtures/inbox_remote/team_contract.json", __dir__)))

  class << self
    attr_accessor :current
  end

  def setup = boot

  def contract(method, path) = CONTRACT["routes"].find { |r| r["method"] == method && r["path"] == path }["response"]
  def fid(number) = format("%032x", number)
  def file_row(id = ID) = @db.items["file##{id}"].first
  def transfers = @db.items["transfer"]
  def pair(reply) = [ reply.status, reply.error ]

  def create(size, id: ID, by: "alice.mbp", to: %w[alice.mbp bob.mbp], app: @app)
    post(by, "/files", { id: id, size: size, recipients: wraps(*to) }, app: app)
  end

  # Zero bytes of the right stored length: the server never looks inside.
  def bodies(size)
    layout = InboxRemote::Team.layout(size)
    (1..layout[:parts]).to_h { |n| [ n, "\0" * InboxRemote::Team.part_length(layout, n) ] }
  end

  def upload(parts, id: ID, by: "alice.mbp")
    parts.each_slice(10) do |slice|
      reply = post(by, "/files/#{id}/parts", { parts: slice.map { |n, body| { n: n, sha256: sha(body) } } })
      assert_equal 200, reply.status, reply.json.inspect
      reply["parts"].each { |part| assert_equal 200, @s3.put(part["url"], parts[part["n"]], part["headers"]).code }
    end
  end

  def complete(id: ID, by: "alice.mbp", manifest: "QUJD") = post(by, "/files/#{id}/complete", { manifest: manifest })

  # A new grant id each time unless one is given.
  def download(parts, grant: fid(@grants = (@grants || 1000) + 1), id: ID, by: "bob.mbp", app: @app)
    post(by, "/files/#{id}/downloads", { id: grant, parts: parts }, app: app)
  end

  def finished(size = 100, id: ID, **o)
    assert_equal "open", create(size, id: id, **o)["state"]
    upload(bodies(size), id: id)
    assert_equal "complete", complete(id: id)["state"]
  end

  # What the owner's release step does, from the owner's AWS account.
  def approve(hold)
    row = transfers.find { |t| t["sk"] == hold }
    @db.update_item(key: { "pk" => "transfer", "sk" => hold }, update_expression: "SET #s = :a", condition_expression: "#s = :h AND #b = :b AND party = :p",
                    expression_attribute_names: { "#s" => "state", "#b" => "bytes" },
                    expression_attribute_values: { ":a" => "approved", ":h" => "held", ":b" => row["bytes"], ":p" => row["party"] })
  end

  # Upload, from create to complete.

  def test_the_whole_path_matches_the_contract
    size = 2 * PART
    made = create(size)
    assert_equal 201, made.status
    assert_equal contract("POST", "/files").keys.sort, made.json.keys.sort
    assert_equal [ ID, "open", PART, 2, size + 56, "2026-12-23T12:00:00Z" ], made.json.values_at("id", "state", "part_bytes", "parts", "object_bytes", "upload_until")
    parts = bodies(size)
    signed = post("alice.mbp", "/files/#{ID}/parts", { parts: [ { n: 1, sha256: sha(parts[1]) } ] })
    want = contract("POST", "/files/#{ID}/parts")["parts"].first
    assert_equal [ want.keys, want["headers"].keys ], [ signed["parts"].first.keys, signed["parts"].first["headers"].keys ]
    assert_equal STORED.to_s, signed["parts"].first["headers"]["content-length"]
    upload(parts)
    listed = get("alice.mbp", "/files/#{ID}/parts?after=1")
    assert_equal({ "parts" => [ { "n" => 2, "size" => STORED, "sha256" => sha(parts[2]) } ] }, listed.json)
    done = complete
    assert_equal contract("POST", "/files/#{ID}/complete").keys, done.json.keys
    assert_equal [ 200, "complete", "2026-12-29T12:00:00Z" ], [ done.status, done["state"], done["expires_at"] ]
    shown = get("bob.mbp", "/files/#{ID}")
    assert_empty contract("GET", "/files/#{ID}").keys - shown.json.keys
    assert_equal [ "complete", size, "QUJD", "bob.mbp" ], [ shown["state"], shown["size"], shown["manifest"], shown["wrap"]["party"] ]
    grant = download(2, id: ID, by: "bob.mbp")
    assert_equal [ 201, contract("POST", "/files/#{ID}/downloads").keys, "open" ], [ grant.status, grant.json.keys, grant["state"] ]
    urls = post("bob.mbp", "/downloads/#{grant['id']}/parts", { parts: [ 1, 2 ] })
    assert_equal contract("POST", "/downloads/fedcba9876543210fedcba9876543210/parts")["parts"].first["headers"], urls["parts"].first["headers"]
    got = urls["parts"].sum { |p| @s3.get(p["url"], p["headers"]["range"]).body.bytesize }
    assert_equal size + 56, got
  end

  def test_an_empty_file_is_one_part
    finished(0)
    assert_equal 28, @s3.exists?(key: "s/#{ID}")
  end

  def test_the_key_and_window_follow_the_declared_size
    assert_equal "2026-12-23T12:00:00Z", create(10 * 1000**3 - 1, id: fid(1))["upload_until"]
    assert_equal "2026-12-29T12:00:00Z", create(10 * 1000**3, id: fid(2))["upload_until"]
    assert_equal %w[s l], [ file_row(fid(1))["prefix"], file_row(fid(2))["prefix"] ]
  end

  def test_bad_input_is_refused_and_stores_nothing
    good = { id: ID, size: 5, recipients: wraps("bob.mbp") }
    [ { id: "x" }, { id: ID.upcase }, { id: "#{ID}\n" }, { id: nil }, { size: -1 }, { size: 1.5 }, { size: "5" }, { size: nil }, { recipients: [] }, { recipients: nil },
      { recipients: [ "bob.mbp" ] }, { recipients: wraps("nobody") }, { recipients: wraps("bob.mbp", "bob.mbp") }, { recipients: [ { party: "bob.mbp" } ] },
      { recipients: [ WRAP.merge("party" => "bob.mbp", "box" => "A" * 129) ] } ].each do |change|
      assert_equal [ 400, "bad_body" ], pair(post("alice.mbp", "/files", good.merge(change))), change.inspect
    end
    [ "", "[]", "nope", "\xff" ].each { |raw| assert_equal 400, post("alice.mbp", "/files", raw).status }
    too_big = post("alice.mbp", "/files", good.merge(size: 9000 * 512 * MIB + 1))
    assert_equal [ 413, "too_big", 9000 * 512 * MIB ], [ too_big.status, too_big.error, too_big["max_bytes"] ]
    assert_nil file_row
    assert_equal 404, get("alice.mbp", "/files/nope").status
    assert_equal 404, get("alice.mbp", "/files/#{fid(9)}").status
  end

  def test_bad_part_requests
    create(2 * PART)
    ok = { n: 1, sha256: sha("x") }
    [ nil, {}, { parts: [] }, { parts: [ ok ] * 2 }, { parts: [ ok ] * 11 }, { parts: [ ok.merge(n: 0) ] }, { parts: [ ok.merge(n: 3) ] }, { parts: [ ok.merge(n: "1") ] },
      { parts: [ ok.merge(sha256: "zz") ] }, { parts: [ ok.merge(sha256: "QUJD") ] }, { parts: [ 1 ] } ].each do |input|
      assert_equal [ 400, "bad_body" ], pair(post("alice.mbp", "/files/#{ID}/parts", input)), input.inspect
    end
    assert_equal 400, get("alice.mbp", "/files/#{ID}/parts?after=-1").status
  end

  def test_a_retried_create_returns_the_first_row_and_counts_once
    create(100)
    again = create(100)
    assert_equal [ 201, "open" ], [ again.status, again["state"] ]
    assert_equal 1, @s3.calls.count(:create_multipart)
    assert_equal 128, @db.items["usage#up"].first["buckets"].values.first["all"]
    assert_equal [ 409, "size_mismatch" ], pair(create(101))
    assert_equal [ 403, "forbidden" ], pair(create(100, by: "bob.mbp"))
    assert_equal [ 403, "not_recipient" ], pair(create(100, by: "carol.mbp"))
  end

  def test_a_start_that_died_is_taken_over_once_it_is_stale
    boot(alert: 100, hold: 1000)
    create(200)
    file_row.merge!("state" => "new", "claimed" => @time.to_i)
    transfers.clear
    assert_equal [ 503, "busy" ], pair(create(200))
    later(InboxFiles::CLAIM_SECONDS)
    assert_equal "open", create(200)["state"]
    assert_equal [ "alert" ], transfers.map { |t| t["kind"] }, "the crossing was used up by the dead request, and is still reported"
  end

  # Size enforcement.

  def test_a_url_takes_only_the_length_the_server_worked_out
    create(100)
    long = "\0" * 5000
    part = post("alice.mbp", "/files/#{ID}/parts", { parts: [ { n: 1, sha256: sha(long), size: 5000, length: 5000 } ] })["parts"].first
    assert_equal "128", part["headers"]["content-length"]
    assert_equal 403, @s3.put(part["url"], long, part["headers"].merge("content-length" => "5000")).code
  end

  def plant(number, body)
    upload = @s3.instance_variable_get(:@uploads).values.last
    upload[:parts][number] = body
  end

  def test_an_oversized_part_in_s3_fails_the_upload
    create(PART + 5)
    upload(bodies(PART + 5))
    plant(2, "\0" * 5000)
    assert_equal [ 409, "size_mismatch" ], pair(complete)
    assert_equal "failed", file_row["state"]
    assert_includes @s3.calls, :abort
    refute_includes @s3.calls, :complete
    assert_equal [ 410, "upload_closed" ], pair(complete)
  end

  def test_the_right_total_in_wrong_parts_fails_too
    create(PART + 5)
    plant(1, "\0" * (STORED - 1))
    plant(2, "\0" * 34)
    assert_equal [ 409, "size_mismatch" ], pair(complete)
  end

  def test_a_missing_or_extra_part_fails_the_upload
    create(PART + 5)
    upload(bodies(PART + 5).slice(1))
    assert_equal [ 409, "size_mismatch" ], pair(complete)
    create(5, id: fid(2))
    upload(bodies(5), id: fid(2))
    plant(2, "x")
    assert_equal [ 409, "size_mismatch" ], pair(complete(id: fid(2)))
  end

  def test_completion_reads_every_page_of_parts
    size = 1001 * PART
    create(size)
    # Only the sizes matter, so the list is stubbed instead of 16 GB stored.
    pages = []
    @s3.define_singleton_method(:parts) do |after:, max:, **|
      pages << after
      ((after + 1)..[ after + max, 1001 ].min).map { |n| { n: n, size: STORED, sha256: "x", etag: "e" } }
    end
    seen = nil
    @s3.define_singleton_method(:complete) { |object_size:, parts:, **| seen = [ object_size, parts.size ] }
    assert_equal "complete", complete["state"]
    assert_equal [ [ 0, 1000 ], [ size + 28 * 1001, 1001 ] ], [ pages, seen ]
  end

  # Completion.

  def test_complete_is_idempotent_and_keeps_the_first_manifest
    finished
    later(3600)
    again = complete(manifest: "REVG")
    assert_equal [ 200, "complete", "2026-12-29T12:00:00Z" ], [ again.status, again["state"], again["expires_at"] ]
    assert_equal "QUJD", get("bob.mbp", "/files/#{ID}")["manifest"]
    assert_equal 1, @s3.calls.count(:complete)
  end

  def test_a_bad_manifest_changes_nothing
    create(5)
    upload(bodies(5))
    [ nil, {}, { manifest: "" }, { manifest: "not base64!" }, { manifest: 5 }, { manifest: "A" * 20_000 } ].each do |input|
      assert_equal [ 400, "bad_body" ], pair(post("alice.mbp", "/files/#{ID}/complete", input))
    end
    assert_equal "open", file_row["state"]
  end

  def test_a_completion_that_outlasts_the_request_is_finished_by_the_next_call
    create(100)
    upload(bodies(100))
    @s3.fail_next(:complete)
    assert_equal [ 503, "busy" ], pair(complete)
    assert_equal "completing", file_row["state"]
    assert_equal "completing", get("bob.mbp", "/files/#{ID}")["state"]
    assert_equal 404, download(1, id: ID, by: "bob.mbp").status
    assert_equal "complete", complete["state"]

    create(100, id: fid(2))
    upload(bodies(100), id: fid(2))
    real = @s3.method(:complete)
    @s3.define_singleton_method(:complete) { |**args| real.call(**args); raise "the answer was lost" }
    assert_equal "complete", complete(id: fid(2))["state"], "the object is there, so it is done"
  end

  def test_a_get_finishes_a_completed_object
    create(100)
    upload(bodies(100))
    file_row.merge!("state" => "completing", "manifest" => "QUJD")
    @s3.complete(key: "s/#{ID}", upload_id: file_row["upload_id"], object_size: 128)
    assert_equal "complete", get("bob.mbp", "/files/#{ID}")["state"]
  end

  def test_an_object_of_the_wrong_size_never_counts_as_complete
    create(100)
    file_row.merge!("state" => "completing", "manifest" => "QUJD")
    @s3.objects["s/#{ID}"] = "x" * 129
    assert_equal "completing", get("bob.mbp", "/files/#{ID}")["state"]
  end

  # Expiry.

  def test_the_upload_deadline
    create(100)
    upload(bodies(100))
    later(DAY - 60)
    url = post("alice.mbp", "/files/#{ID}/parts", { parts: [ { n: 1, sha256: sha("\0" * 128) } ] })["parts"].first
    later(61)
    assert_equal 403, @s3.put(url["url"], "\0" * 128, url["headers"]).code, "no URL outlives the window"
    [ post("alice.mbp", "/files/#{ID}/parts", { parts: [ { n: 1, sha256: sha("x") } ] }), get("alice.mbp", "/files/#{ID}/parts"), complete ].each do |reply|
      assert_equal [ 410, "upload_closed" ], pair(reply)
    end
  end

  def test_a_file_can_be_read_for_7_days_after_it_completes
    finished
    grant = download(1, id: ID, by: "bob.mbp")["id"]
    later(6 * DAY)
    held = post("bob.mbp", "/downloads/#{grant}/parts", { parts: [ 1 ] })
    assert_equal [ 410, "expired" ], pair(held), "the grant itself lasts 2 days"
    grant = download(1, id: ID, by: "bob.mbp")["id"]
    later(DAY - 60)
    url = post("bob.mbp", "/downloads/#{grant}/parts", { parts: [ 1 ] })["parts"].first
    later(61)
    assert_equal 403, @s3.get(url["url"], url["headers"]["range"]).code, "no URL outlives the file"
    [ get("bob.mbp", "/files/#{ID}"), get("alice.mbp", "/files/#{ID}"), complete, download(1, id: ID, by: "bob.mbp"),
      post("bob.mbp", "/downloads/#{grant}/parts", { parts: [ 1 ] }), post("alice.mbp", "/files/#{ID}/wraps", { recipients: wraps("carol.mbp") }) ].each do |reply|
      assert_equal [ 410, "expired" ], pair(reply)
    end
    assert_equal 128, @s3.exists?(key: "s/#{ID}"), "the object is still there"
  end

  # Who may do what.

  def test_only_the_sender_and_the_tagged_reach_a_file
    finished
    assert_equal [ 200, 200 ], [ get("alice.mbp", "/files/#{ID}").status, get("bob.mbp", "/files/#{ID}").status ]
    %w[carol.mbp alice.desk].each do |party|
      assert_equal [ 403, "not_recipient" ], pair(get(party, "/files/#{ID}")), "#{party} is not tagged, owner or not"
      assert_equal [ 403, "not_recipient" ], pair(post(party, "/files/#{ID}/downloads", { parts: 1 }))
      assert_equal [ 403, "not_recipient" ], pair(post(party, "/files/#{ID}/wraps", { recipients: wraps(party) }))
    end
    boot(scoped: false)
    finished
    assert_equal [ 403, "not_recipient" ], pair(get("carol.mbp", "/files/#{ID}")), "the flag does not matter for files"
  end

  def test_a_recipient_cannot_use_the_senders_routes
    create(100)
    [ post("bob.mbp", "/files/#{ID}/parts", { parts: [ { n: 1, sha256: sha("x") } ] }), get("bob.mbp", "/files/#{ID}/parts"), complete(by: "bob.mbp"),
      post("bob.mbp", "/files/#{ID}/wraps", { recipients: wraps("carol.mbp") }), post("bob.mbp", "/files/#{ID}/cancel") ].each do |reply|
      assert_equal [ 403, "forbidden" ], pair(reply)
    end
  end

  def test_each_reader_gets_only_its_own_wrap
    create(100, to: %w[bob.mbp carol.mbp])
    assert_nil get("alice.mbp", "/files/#{ID}")["wrap"]
    text = JSON.generate(get("bob.mbp", "/files/#{ID}").json)
    refute_includes text, "carol"
  end

  def test_the_sender_adds_and_replaces_recipients
    finished
    reply = post("alice.mbp", "/files/#{ID}/wraps", { recipients: [ WRAP.merge("party" => "carol.mbp"), WRAP.merge("party" => "bob.mbp", "box" => "TkVX") ] })
    assert_equal({ "id" => ID, "added" => %w[carol.mbp bob.mbp] }, reply.json)
    assert_equal 200, get("carol.mbp", "/files/#{ID}").status
    assert_equal "TkVX", get("bob.mbp", "/files/#{ID}")["wrap"]["box"]
    assert_equal 400, post("alice.mbp", "/files/#{ID}/wraps", { recipients: wraps("nobody") }).status
  end

  def test_cancel_by_the_sender_the_owner_and_a_stranger
    create(100)
    assert_equal [ 403, "not_recipient" ], pair(post("alice.desk", "/files/#{ID}/cancel"))
    assert_equal({ "id" => ID, "state" => "cancelled" }, post("alice.mbp", "/files/#{ID}/cancel").json)
    assert_includes @s3.calls, :abort
    assert_equal 200, post("alice.mbp", "/files/#{ID}/cancel").status, "twice is harmless"
    assert_equal [ 410, "upload_closed" ], pair(complete)
    assert_equal [ 410, "upload_closed" ], pair(create(100))

    finished(100, id: fid(2))
    grant = download(1, id: fid(2), by: "bob.mbp")["id"]
    assert_equal "cancelled", post("carol.mbp", "/files/#{fid(2)}/cancel")["state"], "the owner, on a finished file"
    assert_equal [ 410, "expired" ], pair(post("bob.mbp", "/downloads/#{grant}/parts", { parts: [ 1 ] }))
  end

  def test_cancel_survives_an_s3_failure
    create(100)
    @s3.fail_next(:abort)
    assert_equal "cancelled", post("alice.mbp", "/files/#{ID}/cancel")["state"]
  end

  # Downloads.

  def test_a_grant_is_used_up
    finished(PART + 5)
    grant = download(2, id: ID, by: "bob.mbp")["id"]
    path = "/downloads/#{grant}/parts"
    assert_equal 200, post("bob.mbp", path, { parts: [ 1 ] }).status
    assert_equal [ 409, "grant_used" ], pair(post("bob.mbp", path, { parts: [ 1 ] })), "a second full part is more bytes than were counted"
    assert_equal 200, post("bob.mbp", path, { parts: [ 2 ] }).status
    assert_equal [ 409, "grant_used" ], pair(post("bob.mbp", path, { parts: [ 2 ] }))
    assert_equal STORED + 33, @db.items["usage#down"].first["buckets"].values.first["all"]
  end

  def test_two_requests_racing_for_the_last_part_of_a_grant
    finished
    path = "/downloads/#{download(1, id: ID, by: "bob.mbp")['id']}/parts"
    second = instance
    real = @db.method(:update_item)
    test, raced, other = self, false, nil
    # The second request runs between the first one's read and its write.
    @db.define_singleton_method(:update_item) do |**args|
      unless raced
        raced = true
        other = test.post("bob.mbp", path, { parts: [ 1 ] }, app: second)
      end
      real.call(**args)
    end
    first = post("bob.mbp", path, { parts: [ 1 ] })
    assert_equal [ 409, 200 ], [ first.status, other.status ]
    assert_equal 1, @s3.calls.count(:presign_range)
  end

  def test_a_grant_belongs_to_one_party
    finished
    grant = download(1, id: ID, by: "bob.mbp")["id"]
    assert_equal [ 403, "forbidden" ], pair(post("alice.mbp", "/downloads/#{grant}/parts", { parts: [ 1 ] }))
    assert_equal [ 403, "forbidden" ], pair(post("alice.mbp", "/downloads/#{grant}/cancel"))
    assert_equal({ "id" => grant, "state" => "cancelled" }, post("carol.mbp", "/downloads/#{grant}/cancel").json)
    assert_equal [ 410, "expired" ], pair(post("bob.mbp", "/downloads/#{grant}/parts", { parts: [ 1 ] }))
    [ 0, 2, "1", nil ].each { |count| assert_equal 400, download(count, id: ID, by: "bob.mbp").status }
  end

  # Thresholds.

  def test_at_under_and_over_both_thresholds
    boot(alert: 1000, hold: 2000)
    assert_equal "open", create(1000 - 28 - 1)["state"]
    assert_empty transfers, "one byte under"
    boot(alert: 1000, hold: 2000)
    assert_equal "open", create(1000 - 28)["state"]
    assert_equal [ [ "alert", 1000 ] ], transfers.map { |t| t.values_at("kind", "total") }, "exactly at"
    assert_equal "open", create(1000 - 28 - 1, id: fid(2))["state"], "1999 in all"
    assert_equal 1, transfers.size, "one alert per crossing"
    boot(alert: 1000, hold: 2000)
    held = create(2000 - 28)
    assert_equal [ 201, "held", transfers.first["sk"] ], [ held.status, held["state"], held["hold"] ]
    assert_equal [ [ "hold", 2000 ] ], transfers.map { |t| t.values_at("kind", "total") }
    refute_includes @s3.calls, :create_multipart
    assert_equal "held", create(5000, id: fid(3))["state"], "over"
  end

  def test_only_the_crossing_transfer_waits
    boot(alert: 1000, hold: 2000)
    assert_equal "held", create(5000)["state"]
    assert_equal "open", create(100, id: fid(2), by: "bob.mbp")["state"]
    assert_equal "open", create(100, id: fid(3))["state"]
    reply = post("alice.mbp", "/files/#{ID}/parts", { parts: [ { n: 1, sha256: sha("x") } ] })
    assert_equal [ 423, "held", transfers.first["sk"] ], [ reply.status, reply.error, reply["hold"] ]
    assert_equal [ 423, "held" ], pair(complete)
  end

  def test_two_creates_racing_for_the_last_bytes
    boot(alert: 1000, hold: 2000)
    other = nil
    second = instance
    @db.before_swap = -> { other = create(1000, id: fid(2), by: "bob.mbp", app: second) }
    first = create(1000)
    assert_equal %w[held open], [ first["state"], other["state"] ]
  end

  def test_a_contended_window_is_busy_and_the_retry_works
    count = 0
    real = @db.method(:put_item)
    @db.define_singleton_method(:put_item) do |item:, **args|
      raise InboxRemote::MemoryDynamo::ConditionalCheckFailedException if item["pk"] == "usage#up" && (count += 1) <= 8

      real.call(item: item, **args)
    end
    assert_equal [ 503, "busy" ], pair(create(100))
    assert_equal "open", create(100)["state"], "at once, not after the stale-claim wait"
  end

  def test_an_approved_upload_starts_and_counts_as_tapped
    boot(alert: 10_000, hold: 2000 + 10_000)
    hold = create(20_000)["hold"]
    assert_equal "held", create(20_000)["state"]
    approve(hold)
    assert_equal "open", get("alice.mbp", "/files/#{ID}")["state"]
    assert_equal "started", transfers.find { |t| t["sk"] == hold }["state"]
    assert_equal %w[alert hold], transfers.map { |t| t["kind"] }.sort, "tapped bytes still count toward the alert"
    upload(bodies(20_000))
    assert_equal "complete", complete["state"]
    assert_equal "open", create(5000, id: fid(2))["state"], "tapped bytes do not hold the next one"
  end

  def test_an_approval_covers_only_what_was_shown
    boot(alert: 1000, hold: 2000)
    { "bytes" => 5029, "party" => "bob.mbp", "direction" => "down", "file" => fid(7), "kind" => "alert" }.each_with_index do |(field, value), i|
      id = fid(i + 1)
      hold = create(5000, id: id)["hold"]
      approve(hold)
      transfers.find { |t| t["sk"] == hold }[field] = value
      assert_equal "held", get("alice.mbp", "/files/#{id}")["state"], field
    end
    assert_equal [ 409, "size_mismatch" ], pair(create(9000, id: fid(1))), "nor can the file grow under a hold"
    refute_includes @s3.calls, :create_multipart
  end

  def test_one_approval_starts_one_transfer
    boot(alert: 1000, hold: 2000)
    approve(create(5000)["hold"])
    create(5000)
    assert_equal "held", create(5000, id: fid(2))["state"]
    assert_equal 1, @s3.calls.count(:create_multipart)
  end

  def test_an_approval_survives_a_crash_before_the_start
    boot(alert: 1000, hold: 2000)
    approve(create(5000)["hold"])
    @db.down = /\Ausage#/
    assert_equal [ 503, "busy" ], pair(create(5000))
    @db.down = nil
    assert_equal "open", create(5000)["state"], "the owner is not asked twice"
  end

  # No request a party can sign turns a hold into an approval.
  def test_no_route_approves_a_hold
    boot(alert: 1000, hold: 2000)
    hold = create(5000)["hold"]
    %w[alice.mbp carol.mbp].each do |party|
      %w[approve release state ack].each { |verb| post(party, "/transfers/#{hold}/#{verb}", { state: "approved" }) }
      %w[PUT PATCH POST].each { |m| request(party, m, "/transfers/#{hold}", { state: "approved" }) }
    end
    post("alice.mbp", "/files", { id: ID, size: 5000, recipients: wraps("bob.mbp"), tapped: 1, state: "open", hold: "x" })
    assert_equal "held", transfers.first["state"]
    assert_equal "held", file_row["state"]
  end

  def test_a_hold_lapses_after_7_days
    boot(alert: 1000, hold: 2000)
    hold = create(5000)["hold"]
    later(7 * DAY)
    assert_equal [ 410, "upload_closed" ], pair(create(5000))
    assert_empty get("carol.mbp", "/transfers")["transfers"]
    assert_equal "held", transfers.find { |t| t["sk"] == hold }["state"]
  end

  def test_the_owner_refuses_a_hold
    boot(alert: 1000, hold: 2000)
    hold = create(5000)["hold"]
    assert_equal "cancelled", post("carol.mbp", "/files/#{ID}/cancel")["state"]
    assert_equal "cancelled", transfers.first["state"]
    assert_raises(InboxRemote::MemoryDynamo::ConditionalCheckFailedException) { approve(hold) }
    assert_equal [ 410, "upload_closed" ], pair(create(5000))
  end

  def test_a_held_download
    boot(alert: 1000, hold: 2000)
    finished(1500)
    first = download(1, id: ID, by: "bob.mbp")
    assert_equal "open", first["state"], "uploads and downloads are counted apart"
    held = download(1, id: ID, by: "bob.mbp")
    assert_equal [ 201, "held" ], [ held.status, held["state"] ]
    again = download(1, grant: held["id"])
    assert_equal held.json, again.json, "polling does not make a new hold"
    path = "/downloads/#{held['id']}/parts"
    assert_equal [ 423, "held" ], pair(post("bob.mbp", path, { parts: [ 1 ] }))
    row = get("carol.mbp", "/transfers")["transfers"].find { |t| t["kind"] == "hold" }
    assert_equal [ ID, held["id"], "down", 1528 ], row.values_at("file", "download", "direction", "bytes")
    approve(held["hold"])
    assert_equal "open", download(1, grant: held["id"])["state"]
    assert_equal 200, post("bob.mbp", path, { parts: [ 1 ] }).status
  end

  # Failures at the start.

  def test_a_failed_transfer_row_stops_the_transfer
    { 1000 => "alert", 5000 => "hold" }.each do |size, kind|
      boot(alert: 1000, hold: 2000)
      @db.down = /\Atransfer\z/
      assert_equal [ 503, "busy" ], pair(create(size)), kind
      refute_includes @s3.calls, :create_multipart
      @db.down = nil
      post("alice.mbp", "/files/#{ID}/cancel")
      create(size, id: fid(2))
      assert_equal [ kind ], transfers.map { |t| t["kind"] }, "the crossing is given back, so the next one still reports it"
    end
  end

  def counted(direction) = @db.items["usage##{direction}"].first["buckets"].values.sum { |b| b["all"] }

  def test_an_s3_fault_leaves_an_upload_that_can_be_retried_and_counts_once
    @s3.fail_next(:create_multipart, 2)
    2.times { assert_equal [ 503, "busy" ], pair(create(100)) }
    assert_equal "open", create(100)["state"], "at once, with the same id"
    assert_equal 128, counted("up")
  end

  def test_an_s3_fault_after_the_tap_keeps_the_approval
    boot(alert: 1000, hold: 2000)
    hold = create(5000)["hold"]
    approve(hold)
    @s3.fail_next(:create_multipart)
    assert_equal [ 503, "busy" ], pair(create(5000))
    assert_equal "open", create(5000)["state"]
    assert_equal 5028, counted("up")
    assert_equal "started", transfers.find { |t| t["sk"] == hold }["state"]
    assert_equal "held", create(5000, id: fid(2))["state"], "and it covers nothing else"
  end

  def test_a_start_retried_after_the_window_moved_on_is_counted_again
    @s3.fail_next(:create_multipart)
    create(100)
    later(DAY + 3600)
    assert_equal "open", create(100)["state"]
    assert_equal [ (@time.to_i / 3600).to_s ], @db.items["usage#up"].first["buckets"].keys, "in the window it now starts in"
    assert_equal 128, counted("up")
  end

  # An alert that cannot be stored gives the bytes back. They leave the hour
  # they were counted in, or a bucket below zero would let later transfers
  # past the hold.
  def test_bytes_given_back_in_a_later_hour_leave_no_extra_room
    boot(alert: 100, hold: 1000)
    @s3.fail_next(:create_multipart)
    assert_equal [ 503, "busy" ], pair(create(872))
    @db.items["transfer"].clear
    later(20 * 3600)
    @db.down = /\Atransfer/
    assert_equal [ 503, "busy" ], pair(create(872))
    assert_equal [ 0 ], buckets("up")
    @db.down = nil
    later(6 * 3600)
    assert_equal %w[open held held], (2..4).map { |n| create(872, id: fid(n))["state"] }
  end

  def test_bytes_counted_just_before_the_hour_are_given_back_to_that_hour
    boot(alert: 100, hold: 1000)
    later(3599)
    real = @db.method(:update_item)
    test = self
    @db.define_singleton_method(:update_item) { |**args| real.call(**args).tap { test.later(1) if args[:expression_attribute_values].value?(test.now) } }
    @db.down = /\Atransfer/
    assert_equal [ 503, "busy" ], pair(create(872))
    assert_equal [ 0 ], buckets("up")
  end

  def now = @time.to_i

  def buckets(direction) = @db.items["usage##{direction}"].first["buckets"].values.map { |b| b["all"] }

  # A cancelled transfer keeps its bytes in the window, whatever else failed.
  def test_a_cancel_during_a_failed_start_keeps_the_count
    boot(alert: 100, hold: 2000)
    test = self
    real = @db.method(:put_item)
    @db.define_singleton_method(:put_item) do |item:, **args|
      if item["pk"] == "transfer"
        test.file_row["state"] = "cancelled"
        raise "down"
      end
      real.call(item: item, **args)
    end
    assert_equal [ 503, "busy" ], pair(create(200))
    assert_equal 228, counted("up")
  end

  # Fails the first update of a row that sets `value`, before or after it lands.
  def fail_update(value, landed: false, error: InboxServerHarness::Dynamo::Down)
    real = @db.method(:update_item)
    failed = false
    @db.define_singleton_method(:update_item) do |**args|
      hit = !failed && args[:expression_attribute_values].value?(value)
      failed ||= hit
      raise error if hit && !landed

      real.call(**args)
      raise error if hit
    end
  end

  # Whatever fails around the count, a transfer that starts has been counted.
  def test_a_fault_around_the_count_never_leaves_a_start_uncounted
    [ [ false, false ], [ true, false ], [ true, true ] ].each do |landed, down|
      boot
      real = @db.method(:update_item)
      left = down ? 2 : 1
      @db.define_singleton_method(:update_item) do |**args|
        hit = args[:key]["pk"].start_with?("file#") && left.positive?
        left -= 1 if hit
        raise "down" if hit && !landed

        real.call(**args) unless hit && left.zero? && down
        raise "down" if hit
      end
      assert_equal [ 503, "busy" ], pair(create(100))
      later(InboxFiles::CLAIM_SECONDS)
      assert_equal "open", create(100)["state"]
      assert_equal 128, counted("up"), [ landed, down ].inspect
    end
  end

  def test_a_crash_between_the_tap_and_the_hold_row_closes_the_hold_later
    boot(alert: 1000, hold: 2000)
    finished(1500)
    download(1)
    held = download(1)
    approve(held["hold"])
    fail_update("started")
    path = "/downloads/#{held['id']}/parts"
    assert_equal 500, post("bob.mbp", path, { parts: [ 1 ] }).status
    later(InboxFiles::CLAIM_SECONDS)
    assert_equal 200, post("bob.mbp", path, { parts: [ 1 ] }).status
    assert_equal "started", transfers.find { |t| t["sk"] == held["hold"] }["state"]
    assert_equal [ 409, "grant_used" ], pair(download(1, grant: held["id"])), "a used grant is not handed back"
    refute_equal held["id"], download(1)["id"]
  end

  def test_cancelling_after_such_a_crash_closes_the_hold_too
    boot(alert: 1000, hold: 2000)
    hold = create(5000)["hold"]
    approve(hold)
    fail_update("started")
    create(5000)
    post("alice.mbp", "/files/#{ID}/cancel")
    assert_equal "cancelled", transfers.first["state"]
    assert_empty get("carol.mbp", "/transfers")["transfers"]
  end

  def test_a_cancel_that_died_before_the_hold_row_can_be_repeated
    boot(alert: 1000, hold: 2000)
    hold = create(5000)["hold"]
    real = @db.method(:update_item)
    down = true
    @db.define_singleton_method(:update_item) { |**args| down && args[:key]["pk"] == "transfer" ? raise("down") : real.call(**args) }
    assert_equal 500, post("alice.mbp", "/files/#{ID}/cancel").status
    down = false
    assert_equal 200, post("alice.mbp", "/files/#{ID}/cancel").status
    assert_equal "cancelled", transfers.find { |t| t["sk"] == hold }["state"]
  end

  def test_a_hold_whose_file_row_was_not_marked_closes_if_the_retry_passes
    boot(alert: 1000, hold: 2000)
    create(900)
    fail_update("held")
    assert_equal 500, create(1500, id: fid(2)).status
    assert_equal %w[held], transfers.map { |t| t["state"] }
    later(DAY + 3600)
    assert_equal "open", create(1500, id: fid(2))["state"], "the window has emptied"
    assert_equal "cancelled", transfers.find { |t| t["kind"] == "hold" }["state"], "so there is nothing left to ask"
  end

  # The SDK retries a write whose answer was lost, and then sees its own row.
  def test_an_open_whose_answer_was_lost_does_not_abort_its_own_upload
    fail_update("open", landed: true, error: InboxRemote::MemoryDynamo::ConditionalCheckFailedException)
    assert_equal "open", create(100)["state"]
    refute_includes @s3.calls, :abort
    upload(bodies(100))
    assert_equal "complete", complete["state"]
  end

  def test_a_row_past_its_time_does_not_start
    boot(alert: 1000, hold: 2000)
    approve(create(5000)["hold"])
    @s3.fail_next(:create_multipart)
    create(5000)
    later(8 * DAY)
    assert_equal [ 410, "upload_closed" ], pair(create(5000))
  end

  # Download ids are the client's, so a lost answer costs nothing.

  def test_a_repeated_download_request_is_the_same_grant
    finished(PART + 5)
    first = download(1, grant: fid(50))
    assert_equal fid(50), first["id"]
    2.times { assert_equal first.json, download(1, grant: fid(50)).json }
    assert_equal STORED, counted("down")
    assert_equal [ 409, "grant_used" ], pair(download(2, grant: fid(50))), "other parameters"
    finished(PART + 5, id: fid(2))
    assert_equal [ 409, "grant_used" ], pair(download(1, grant: fid(50), id: fid(2))), "another file"
    assert_equal [ 403, "forbidden" ], pair(download(1, grant: fid(50), by: "alice.mbp"))
    [ nil, "x", fid(50).upcase.tr("0", "A"), 5 ].each { |id| assert_equal [ 400, "bad_body" ], pair(download(1, grant: id)) }
    post("bob.mbp", "/downloads/#{fid(50)}/cancel")
    assert_equal [ 410, "expired" ], pair(download(1, grant: fid(50)))
    download(1, grant: fid(51))
    later(2 * DAY)
    assert_equal [ 410, "expired" ], pair(download(1, grant: fid(51)))
  end

  # Telling the owner.

  def owner_mail = @db.items["inbox#demo.carol"]

  def test_an_alert_sends_one_email_and_one_message
    boot(alert: 1000, hold: 200_000)
    create(1000)
    assert_equal 1, @s3.published.size
    mail = @s3.published.first
    assert_equal [ "topic", "cf inbox demo: transfer alert" ], mail.values_at(:topic, :subject)
    assert_includes mail[:message], "alice.mbp"
    assert_includes mail[:message], transfers.first["sk"]
    assert_equal [ "inbox-system", "transfer #{transfers.first['sk']}" ], owner_mail.first.values_at("from", "subject")
    assert_equal({ "transfer" => transfers.first["sk"], "kind" => "alert", "bytes" => 1028 }, JSON.parse(owner_mail.first["body"]))
    later(3600)
    get("bob.mbp", "/whoami")
    assert_equal [ 1, 1 ], [ @s3.published.size, owner_mail.size ]
  end

  def test_a_hold_asks_for_approval
    boot(alert: 1000, hold: 2000)
    create(5000)
    assert_equal "cf inbox demo: approval needed", @s3.published.first[:subject]
    want = CONTRACT["system_message"]
    assert_equal want.slice("from").values + [ "transfer #{transfers.first['sk']}" ], owner_mail.first.values_at("from", "subject")
    assert_equal JSON.parse(want["body"]).merge("transfer" => transfers.first["sk"], "bytes" => 5028), JSON.parse(owner_mail.first["body"])
  end

  def test_email_down_then_back
    boot(alert: 1000, hold: 200_000)
    @s3.fail_next(:publish, 2)
    assert_equal "open", create(1000)["state"], "a failed email never stops an upload"
    assert_equal %w[pending sent], transfers.first.values_at("email", "notice")
    later(59)
    get("bob.mbp", "/whoami")
    assert_equal 1, @s3.calls.count(:publish), "not due yet"
    later(60)
    get("bob.mbp", "/whoami")
    assert_equal 2, @s3.calls.count(:publish)
    later(60)
    get("bob.mbp", "/whoami")
    assert_equal 2, @s3.calls.count(:publish), "the wait doubled"
    later(60)
    get("bob.mbp", "/whoami")
    assert_equal [ 1, 1 ], [ @s3.published.size, owner_mail.size ]
    assert_equal %w[sent sent], transfers.first.values_at("email", "notice")
  end

  def test_owner_message_down_then_back
    boot(alert: 1000, hold: 200_000)
    @db.down = /\Ainbox#/
    create(1000)
    assert_equal %w[sent pending], transfers.first.values_at("email", "notice")
    @db.down = nil
    later(61)
    get("bob.mbp", "/whoami")
    assert_equal [ 1, 1 ], [ @s3.published.size, owner_mail.size ]
  end

  def test_the_wait_grows_to_30_minutes_and_stops_when_the_row_lapses
    boot(alert: 1000, hold: 200_000)
    @s3.fail_next(:publish, 10_000)
    create(1000)
    gaps = 8.times.map do
      row = transfers.first
      gap = row["next_at"] - @time.to_i
      later(gap)
      get("bob.mbp", "/whoami")
      gap
    end
    assert_equal [ 60, 120, 240, 480, 960, 1800, 1800, 1800 ], gaps
    later(7 * DAY)
    before = @s3.calls.count(:publish)
    get("bob.mbp", "/whoami")
    assert_equal before, @s3.calls.count(:publish)
  end

  def test_two_instances_retrying_at_once_send_once
    boot(alert: 1000, hold: 200_000)
    @s3.fail_next(:publish)
    create(1000)
    later(61)
    second = instance
    raced = false
    # The second instance runs its whole pass between the first one's read of
    # the rows and its claim.
    rows = @db.method(:query)
    test = self
    @db.define_singleton_method(:query) do |**args|
      out = rows.call(**args)
      if args[:expression_attribute_values][":pk"] == "transfer" && !raced
        raced = true
        test.get("bob.mbp", "/whoami", app: second)
      end
      out
    end
    get("alice.mbp", "/whoami")
    assert raced
    assert_equal 1, @s3.published.size
  end

  def test_an_instance_looks_at_most_once_a_minute
    looks = 0
    real = @db.method(:query)
    @db.define_singleton_method(:query) { |**args| looks += 1 if args[:expression_attribute_values][":pk"] == "transfer"; real.call(**args) }
    3.times { get("bob.mbp", "/whoami") }
    assert_equal 1, looks
    request("nobody", "GET", "/whoami")
    later(60)
    request("nobody", "GET", "/whoami")
    assert_equal 1, looks, "only signed requests drive it"
    get("bob.mbp", "/whoami")
    assert_equal 2, looks
  end

  # A mail service that hangs costs one request a bounded wait.
  def test_a_slow_mail_service_delays_one_request_by_about_two_seconds
    boot(alert: 1000, hold: 200_000)
    create(1000)
    8.times { |i| @db.items["transfer"] << transfers.first.merge("sk" => format("%016x", i), "tries" => 0, "next_at" => 0, "email" => "pending", "notice" => "pending") }
    tries = 0
    @s3.define_singleton_method(:publish) { |**| (tries += 1) && sleep(30) }
    @app = instance
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_equal 201, post("bob.mbp", "/messages/demo.alice", { subject: "s", body: "b" }).status
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 3
    assert_equal 1, tries
    assert_equal 2, owner_mail.size, "the message does not wait for the email"
    get("bob.mbp", "/whoami")
    assert_equal 1, tries, "and the next request is not held up"
  end

  def test_due_rows_go_out_one_per_request
    boot(alert: 1000, hold: 200_000)
    create(1000)
    3.times { |i| @db.items["transfer"] << transfers.first.merge("sk" => format("%016x", i), "tries" => 0, "next_at" => 0, "email" => "pending", "notice" => "pending") }
    later(60)
    counts = 4.times.map { get("bob.mbp", "/whoami") && @s3.published.size }
    assert_equal [ 2, 3, 4, 4 ], counts
  end

  def test_the_owner_is_told_after_the_transfer_is_stored
    boot(alert: 1000, hold: 200_000)
    seen = nil
    @s3.define_singleton_method(:publish) { |**| seen = InboxFilesServerTest.current.file_row["state"] }
    self.class.current = self
    create(1000)
    assert_equal "open", seen
  end

  def test_acknowledgement_stops_the_retries
    boot(alert: 1000, hold: 200_000)
    @s3.fail_next(:publish)
    create(1000)
    id = transfers.first["sk"]
    assert_equal [ 403, "forbidden" ], pair(post("alice.mbp", "/transfers/#{id}/ack"))
    assert_equal 404, post("carol.mbp", "/transfers/#{'0' * 16}/ack").status
    assert_equal({ "id" => id, "acknowledged" => true }, post("carol.mbp", "/transfers/#{id}/ack").json)
    later(3600)
    get("bob.mbp", "/whoami")
    assert_empty @s3.published
    assert_empty get("carol.mbp", "/transfers")["transfers"]
  end

  def test_the_owner_sees_every_transfer_and_others_their_own
    boot(alert: 1000, hold: 2000)
    create(5000)
    create(5000, id: fid(2), by: "bob.mbp")
    assert_equal %w[alice.mbp bob.mbp], get("carol.mbp", "/transfers")["transfers"].map { |t| t["party"] }.sort
    mine = get("alice.mbp", "/transfers")["transfers"]
    assert_equal [ "alice.mbp" ], mine.map { |t| t["party"] }
    assert_empty contract("GET", "/transfers")["transfers"].first.keys - mine.first.keys
    assert_equal [ ID, 5028, "2026-12-22T12:00:00Z", false ], mine.first.values_at("file", "bytes", "created", "acknowledged")
    post("carol.mbp", "/transfers/#{mine.first['id']}/ack")
    assert_equal true, get("alice.mbp", "/transfers")["transfers"].first["acknowledged"], "a hold is listed until it is decided"
  end

  def test_no_email_without_a_topic
    boot(alert: 1000, hold: 200_000)
    @app.instance_variable_get(:@notice).instance_variable_set(:@topic, "")
    create(1000)
    assert_equal %w[off sent], transfers.first.values_at("email", "notice")
  end

  # Switches and logs.

  def test_files_switched_off
    boot(files: false)
    [ create(5), get("alice.mbp", "/files/#{ID}"), post("alice.mbp", "/files/#{ID}/parts"), get("alice.mbp", "/files/#{ID}/parts"), complete,
      post("alice.mbp", "/files/#{ID}/wraps"), post("alice.mbp", "/files/#{ID}/downloads"), post("alice.mbp", "/files/#{ID}/cancel"),
      post("alice.mbp", "/downloads/#{ID}/parts"), post("alice.mbp", "/downloads/#{ID}/cancel") ].each do |reply|
      assert_equal [ 404, "no_files" ], pair(reply)
    end
    assert_equal false, get("alice.mbp", "/team")["files"]
    assert_equal 401, request("nobody", "POST", "/files", {}).status, "auth comes first"
    assert_equal 405, request("alice.mbp", "DELETE", "/files/#{ID}").status
  end

  def test_logs_name_routes_and_error_classes_only
    boot(alert: 1000, hold: 2000)
    @s3.fail_next(:publish)
    finished(1000)
    create(5000, id: fid(2))
    @s3.fail_next(:presign_part)
    create(10, id: fid(3))
    assert_equal 500, post("alice.mbp", "/files/#{fid(3)}/parts", { parts: [ { n: 1, sha256: sha("x") } ] }).status
    @db.down = /\Atransfer\z/
    create(9000, id: fid(4))
    text = @logs.join("\n")
    [ ID, fid(2), "QUJD", "REVG", "aaaa-bbbb", "bob.mbp", "secret text", "failed\"", "amazonaws", *@secrets.values, *transfers.map { |t| t["sk"] } ].each { |s| refute_includes text, s }
    assert_equal %w[msg err].sort, @logs.map { |l| JSON.parse(l) }.reject { |l| l["msg"] == "request" }.flat_map(&:keys).uniq.sort
    assert_includes text, "POST /files/{id}/complete"
  end
end

# The S3 calls themselves, against a recording client: the arguments are what
# the size rules rest on.
class InboxFileStoreTest < Minitest::Test
  class Recorder
    attr_reader :calls

    def initialize(answers = {})
      @answers, @calls = answers, []
    end

    def respond_to_missing?(*) = true

    def method_missing(name, *args, **kwargs)
      @calls << [ name, *args, kwargs ]
      answer = @answers[name]
      answer.is_a?(Exception) ? raise(answer) : answer
    end
  end

  Upload = Struct.new(:upload_id)
  Page = Struct.new(:parts)
  Part = Struct.new(:part_number, :size, :checksum_sha256, :etag)
  module Errors
    Forbidden = Class.new(StandardError)
    SlowDown = Class.new(StandardError)
  end

  def store(answers = {}, presigner: nil)
    @client = Recorder.new(answers)
    InboxFileStore.new(bucket: "b", client: @client).tap { |s| s.instance_variable_set(:@presigner, presigner) if presigner }
  end

  def test_a_part_url_signs_the_exact_length_and_checksum
    signer = Recorder.new(presigned_request: [ "https://url", { "x-amz-checksum-sha256" => "sum" } ])
    signed = store(presigner: signer).presign_part(key: "s/1", upload_id: "u", number: 2, length: 128, sha256: "sum", ttl: 900)
    assert_equal [ :presigned_request, :upload_part, { bucket: "b", key: "s/1", upload_id: "u", part_number: 2, content_length: 128, checksum_sha256: "sum",
                                                       whitelist_headers: [ "content-length" ], expires_in: 900 } ], signer.calls.first
    assert_equal({ url: "https://url", headers: { "x-amz-checksum-sha256" => "sum", "content-length" => "128" } }, signed)
  end

  def test_a_range_url_signs_the_exact_range
    signer = Recorder.new(presigned_request: [ "https://url", {} ])
    signed = store(presigner: signer).presign_range(key: "s/1", range: 10..19, ttl: 60)
    assert_equal [ :presigned_request, :get_object, { bucket: "b", key: "s/1", range: "bytes=10-19", expires_in: 60 } ], signer.calls.first
    assert_equal({ "range" => "bytes=10-19" }, signed[:headers])
  end

  def test_create_list_and_complete
    files = store({ create_multipart_upload: Upload.new("u"), list_parts: Page.new([ Part.new(1, 5, "sum", "tag") ]) })
    assert_equal "u", files.create_multipart(key: "s/1")
    assert_equal "SHA256", @client.calls.last.last[:checksum_algorithm]
    parts = files.parts(key: "s/1", upload_id: "u", after: 3)
    assert_equal [ { n: 1, size: 5, sha256: "sum", etag: "tag" } ], parts
    assert_equal [ 3, 1000 ], @client.calls.last.last.values_at(:part_number_marker, :max_parts)
    files.complete(key: "s/1", upload_id: "u", object_size: 5, parts: parts)
    sent = @client.calls.last.last
    assert_equal [ 5, [ { part_number: 1, etag: "tag", checksum_sha256: "sum" } ] ], [ sent[:mpu_object_size], sent[:multipart_upload][:parts] ]
  end

  def test_a_missing_object_is_nil_and_an_outage_is_not
    assert_nil store({ head_object: Errors::Forbidden.new }).exists?(key: "s/1")
    assert_raises(Errors::SlowDown) { store({ head_object: Errors::SlowDown.new }).exists?(key: "s/1") }
  end
end
