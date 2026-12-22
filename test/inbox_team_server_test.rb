# frozen_string_literal: true

require "minitest/autorun"
require_relative "inbox_server_harness"
require_relative "../inbox_remote/infra/lambda/handler"

# Server side of the team inbox without files: scoped reads, the team list,
# keys, 7 day expiry and the settings the function starts with.
class InboxTeamServerTest < Minitest::Test
  include InboxServerHarness

  D = InboxRemote::MemoryDynamo
  DAY = 86_400
  CONTRACT = JSON.parse(File.read(File.expand_path("fixtures/inbox_remote/team_contract.json", __dir__)))

  def setup = boot

  def contract(method, path) = CONTRACT["routes"].find { |r| r["method"] == method && r["path"] == path }

  # The in-memory DynamoDB itself.

  def test_put_item_replaces_same_key_and_checks_version
    db = D.new
    db.put_item(item: { "pk" => "usage#up", "sk" => "-", "version" => 0 }, condition_expression: "attribute_not_exists(pk)")
    db.put_item(item: { "pk" => "usage#up", "sk" => "-", "version" => 1 }, condition_expression: "attribute_not_exists(pk) OR version = :v",
                expression_attribute_values: { ":v" => 0 })
    assert_equal [ 1 ], db.items["usage#up"].map { |i| i["version"] }
    assert_raises(D::ConditionalCheckFailedException) do
      db.put_item(item: { "pk" => "usage#up", "sk" => "-", "version" => 9 }, condition_expression: "version = :v",
                  expression_attribute_values: { ":v" => 0 })
    end
    assert_raises(D::ConditionalCheckFailedException) do
      db.put_item(item: { "pk" => "usage#up", "sk" => "-" }, condition_expression: "attribute_not_exists(pk)")
    end
  end

  def test_condition_on_state_with_names
    db = D.new
    db.put_item(item: { "pk" => "file#1", "sk" => "-", "state" => "held" })
    db.update_item(key: { "pk" => "file#1", "sk" => "-" }, update_expression: "SET #s = :n, bytes = :b",
                   condition_expression: "#s = :o", expression_attribute_names: { "#s" => "state" },
                   expression_attribute_values: { ":n" => "approved", ":o" => "held", ":b" => 5 })
    assert_equal({ "state" => "approved", "bytes" => 5 }, db.items["file#1"].first.slice("state", "bytes"))
    assert_raises(D::ConditionalCheckFailedException) do
      db.update_item(key: { "pk" => "file#1", "sk" => "-" }, update_expression: "SET #s = :n", condition_expression: "#s = :o",
                     expression_attribute_names: { "#s" => "state" }, expression_attribute_values: { ":n" => "x", ":o" => "held" })
    end
  end

  def test_plain_ttl_set_still_works
    db = D.new
    db.put_item(item: { "pk" => "doc#a", "sk" => "v#1" })
    db.update_item(key: { "pk" => "doc#a", "sk" => "v#1" }, update_expression: "SET #t = :t",
                   expression_attribute_names: { "#t" => "ttl" }, expression_attribute_values: { ":t" => 99 })
    assert_equal 99, db.items["doc#a"].first["ttl"]
  end

  # Scoped reads.

  def test_a_party_polls_only_its_own_mailboxes
    %w[demo.ALL demo.alice demo.alice.mbp].each { |role| assert_equal 200, get("alice.mbp", "/messages/#{role}").status, role }
    %w[demo.bob demo.bob.mbp demo.alice.desk demo.carol demo.QA QA ALL alice other.alice demo.all demo.ALL.x].each do |role|
      reply = get("alice.mbp", "/messages/#{role}")
      assert_equal [ 403, "forbidden" ], [ reply.status, reply.error ], role
    end
    assert_equal 403, get("carol.mbp", "/messages/demo.bob").status, "the owner is no exception"
  end

  def test_sending_and_docs_stay_open_when_scoped
    assert_equal 201, post("alice.mbp", "/messages/demo.bob", { subject: "s", body: "b" }).status
    assert_equal 200, put("alice.mbp", "/docs/demo.notes", "text").status
    assert_equal 200, get("bob.mbp", "/docs/demo.notes").status
  end

  # The two docs a client writes to claim a role.
  def claims(party, role) = %w[binding b.mbp].map { |doc| put(party, "/docs/#{role}.#{doc}", "claim").status }

  def test_a_party_claims_only_a_role_it_may_poll
    boot(policy: { "read" => { "alice.mbp" => [ "demo.QA" ] } })
    %w[demo.ALL demo.alice demo.alice.mbp demo.QA].each { |role| assert_equal [ 200, 200 ], claims("alice.mbp", role), role }
    %w[demo.bob demo.bob.mbp demo.OPS QA].each { |role| assert_equal [ 403, 403 ], claims("alice.mbp", role), role }
    assert_empty @db.items["doc#demo.bob.binding"]
    assert_equal 200, put("alice.mbp", "/docs/demo.bob.notes", "text").status
  end

  def test_a_claim_still_needs_the_doc_list_and_scoped_off_changes_nothing
    boot(policy: { "doc_write" => { "demo.alice.binding" => [ "bob.mbp" ] } })
    assert_equal [ 403, 200 ], claims("alice.mbp", "demo.alice")
    assert_equal 403, put("bob.mbp", "/docs/demo.alice.binding", "claim").status, "listed, but it may not poll the role"
    boot(scoped: false)
    assert_equal [ 200, 200 ], claims("alice.mbp", "demo.bob")
  end

  def test_scoped_off_leaves_every_mailbox_open
    boot(scoped: false)
    %w[demo.bob demo.QA QA].each { |role| assert_equal 200, get("alice.mbp", "/messages/#{role}").status, role }
    boot(scoped: false, policy: { "read" => { "alice.mbp" => [ "demo.QA" ] } })
    assert_equal 200, get("alice.mbp", "/messages/demo.QA").status
    assert_equal 403, get("alice.mbp", "/messages/demo.alice").status, "with the flag off an allow-list means exactly what it did"
  end

  def test_the_allow_list_adds_a_legacy_role_to_the_scoped_mailboxes
    boot(policy: { "read" => { "bob" => [ "demo.QA" ], "carol.mbp" => [ "*" ] } }, parties: PARTIES + [ "bob" ])
    assert_equal [ 200, 200, 200, 403 ], %w[demo.QA demo.bob demo.ALL demo.alice].map { |role| get("bob", "/messages/#{role}").status }
    assert_equal 200, get("carol.mbp", "/messages/demo.alice").status, "* is every role"
    assert_equal 403, get("alice.mbp", "/messages/demo.QA").status
  end

  # A project may hold dots, so nothing about it is read from the role.
  def test_a_dotted_project_name
    boot(project: "demo.app")
    assert_equal 200, get("alice.mbp", "/messages/demo.app.alice").status
    assert_equal 200, get("alice.mbp", "/messages/demo.app.ALL").status
    [ "demo.app", "demo.alice", "demo.app.bob", "demo.app.alice.desk" ].each { |role| assert_equal 403, get("alice.mbp", "/messages/#{role}").status, role }
  end

  def test_scoped_reads_without_a_project_do_not_start
    assert_raises(ArgumentError) { InboxApp::Policy.new(nil, scoped: true) }
    assert_raises(ArgumentError) { build_inbox_app({ "INBOX_TABLE" => "t", "INBOX_SCOPED_READS" => "true" }, secrets: {}) }
  end

  # The team list and keys.

  def test_team_lists_parties_with_a_live_secret_and_their_newest_key
    @secrets["dave.mbp"] = "revoked"
    @app = instance
    first, second = "a" * 32, "b" * 32
    [ first, second ].each { |raw| assert_equal 200, put("alice.mbp", "/keys", { public_key: [ raw ].pack("m0") }).status }
    team = get("bob.mbp", "/team")
    assert_equal contract("GET", "/team")["response"].keys, team.json.keys
    assert_equal [ "demo", "carol", true, true ], team.json.values_at("project", "owner", "scoped", "files")
    assert_equal({ "alert_bytes" => 10**12, "hold_bytes" => 2 * 10**12 }, team["limits"])
    assert_equal %w[alice.desk alice.mbp bob.mbp carol.mbp], team["parties"].map { |p| p["party"] }
    alice = team["parties"][1]
    assert_equal contract("GET", "/team")["response"]["parties"].first.keys, alice.keys
    assert_equal [ "alice", [ second ].pack("m0"), "2026-12-22T12:00:00Z" ], alice.values_at("person", "public_key", "key_created")
    assert_nil team["parties"][0]["public_key"], "no key published yet"
    assert_equal 2, @db.items["key#alice.mbp"].size
    refute(@db.items["key#alice.mbp"].any? { |it| it.key?("ttl") }, "keys never expire")
  end

  def test_a_party_publishes_only_its_own_key
    key = [ "k" * 32 ].pack("m0")
    reply = put("alice.mbp", "/keys", { public_key: key, party: "bob.mbp" })
    assert_equal contract("PUT", "/keys")["response"].keys, reply.json.keys
    assert_equal "alice.mbp", reply["party"]
    assert_empty @db.items["key#bob.mbp"]
  end

  def test_only_32_bytes_is_a_key
    bad = [ "a" * 31, "a" * 33, "" ].map { |raw| { public_key: [ raw ].pack("m0") } }
    bad += [ { public_key: "not base64!" }, { public_key: 5 }, { public_key: nil }, {}, [], "nope", "\xff" ]
    bad.each { |input| assert_equal [ 400, "bad_body" ], put("alice.mbp", "/keys", input).then { |r| [ r.status, r.error ] }, input.inspect }
    assert_empty @db.items["key#alice.mbp"]
  end

  def test_nobody_signs_as_the_server
    @secrets[InboxOwnerNotice::SENDER] = "s" * 40
    @secrets["inbox-system.mbp"] = "s" * 40
    @app = instance
    assert_equal [ 401, 401 ], [ get(InboxOwnerNotice::SENDER, "/whoami").status, get("inbox-system.mbp", "/whoami").status ]
    client = Object.new
    client.define_singleton_method(:get_secret_value) { |**| Struct.new(:secret_string).new("s" * 40) }
    assert_equal [ "alice" ], load_party_secrets("inbox-system=a,alice=b", client: client).keys
  end

  def test_a_two_party_inbox_answers_the_team_routes_harmlessly
    boot(scoped: false, files: false, project: nil, owner: nil, parties: %w[alice bob])
    assert_equal [ nil.to_s, nil.to_s, false, false ], get("alice", "/team").json.values_at("project", "owner", "scoped", "files")
    assert_equal({ "transfers" => [] }, get("alice", "/transfers").json)
    assert_equal 404, post("alice", "/transfers/1111111111111111/ack").status
    assert_equal 200, get("alice", "/messages/QA").status
  end

  # Expiry.

  def send_to(role, count = 1, body: "b")
    count.times { |i| assert_equal 201, post("alice.mbp", "/messages/#{role}", { subject: "s#{i}", body: body }).status }
  end

  def test_a_message_can_be_read_for_7_days
    send_to("demo.bob")
    assert_equal 7 * DAY, @db.items["inbox#demo.bob"].first["ttl"] - @time.to_i
    later(7 * DAY - 1)
    assert_equal 1, get("bob.mbp", "/messages/demo.bob")["messages"].size
    later(1)
    assert_empty get("bob.mbp", "/messages/demo.bob")["messages"], "the row is still there"
    assert_equal 1, @db.items["inbox#demo.bob"].size
  end

  def test_expired_rows_ahead_of_live_ones_do_not_shorten_a_page
    send_to("demo.bob", 150)
    later(7 * DAY)
    send_to("demo.bob", 60, body: "live")
    page = get("bob.mbp", "/messages/demo.bob?limit=50")
    assert_equal 50, page["messages"].size, "a full page, so the client asks again"
    assert_equal [ "live" ], page["messages"].map { |m| m["body"] }.uniq
    rest = get("bob.mbp", "/messages/demo.bob?limit=50&since=#{URI.encode_www_form_component(page['cursor'])}")
    assert_equal 10, rest["messages"].size
    assert_equal 1, get("bob.mbp", "/messages/demo.bob?limit=1")["messages"].size
  end

  def test_a_row_stored_with_the_old_30_day_ttl_still_arrives
    send_to("demo.bob")
    @db.items["inbox#demo.bob"].first["ttl"] = @time.to_i + 30 * DAY
    later(20 * DAY)
    assert_equal 1, get("bob.mbp", "/messages/demo.bob")["messages"].size
  end

  # DynamoDB ends a query page at 1 MB; the poll reads on.
  def test_a_page_over_1_mb_is_still_full
    send_to("demo.bob", 30, body: "x" * 60_000)
    assert_equal 30, get("bob.mbp", "/messages/demo.bob?limit=30")["messages"].size
  end

  def test_a_poll_stops_before_the_response_limit
    send_to("demo.bob", 100, body: "x" * 60_000)
    page = get("bob.mbp", "/messages/demo.bob?limit=100")
    assert_operator page["messages"].size, :<, 60
    assert_operator page["messages"].sum { |m| m["body"].size }, :>=, InboxDynamoStore::POLL_BYTES
    seen = page["messages"].size
    seen += (page = get("bob.mbp", "/messages/demo.bob?limit=100&since=#{URI.encode_www_form_component(page['cursor'])}"))["messages"].size while page["messages"].any?
    assert_equal 100, seen, "nothing is lost between pages"
  end

  # The reply is JSON inside Lambda's own JSON, so a quote takes four bytes.
  def test_a_poll_of_text_that_escapes_stays_under_the_lambda_limit
    # As many as fit in one 64 KB request.
    { '"' => 30_000, "\\" => 30_000, "\n" => 30_000, "\u0001" => 10_000 }.each do |char, count|
      boot
      send_to("demo.bob", 100, body: char * count)
      seen = 0
      cursor = ""
      loop do
        page = get("bob.mbp", "/messages/demo.bob?limit=100&since=#{URI.encode_www_form_component(cursor)}")
        break if page["messages"].empty?

        assert_operator JSON.generate(JSON.generate(page.json)).bytesize, :<, 5 * 1024 * 1024, char.inspect
        seen += page["messages"].size
        cursor = page["cursor"]
      end
      assert_equal 100, seen, char.inspect
    end
  end

  # The stand-in table shows nothing to a read that may be stale, so every
  # protocol test fails if its read loses the flag. This one names them all.
  def test_every_read_is_strongly_consistent_and_uses_no_index
    reads = []
    real = @db.method(:query)
    @db.define_singleton_method(:query) { |**args| reads << args; real.call(**args) }
    s = store
    [ -> { s.latest_doc("demo.alice.b.mbp") }, -> { s.latest_key("alice.mbp") }, -> { s.messages("demo.alice", "", 10) }, -> { s.row("file#1") },
      -> { s.rows("transfer") }, -> { s.usage("up") } ].each do |read|
      reads.clear
      read.call
      refute_empty reads
      assert(reads.all? { |args| args[:consistent_read] == true && !args.key?(:index_name) }, reads.inspect)
    end
  end

  def test_an_expired_doc_is_missing_and_a_current_one_never_expires
    put("alice.mbp", "/docs/demo.notes", "text")
    later(400 * DAY)
    assert_equal 200, get("alice.mbp", "/docs/demo.notes").status
    @db.items["doc#demo.notes"].first["ttl"] = @time.to_i
    assert_equal 404, get("alice.mbp", "/docs/demo.notes").status
  end

  # The settings the function starts with.

  FULL = { "INBOX_TABLE" => "t", "INBOX_PROJECT" => "demo", "INBOX_OWNER" => "carol", "INBOX_SCOPED_READS" => "true", "INBOX_FILES" => "true",
           "INBOX_BUCKET" => "b", "INBOX_TOPIC_ARN" => "arn", "INBOX_ALERT_BYTES" => "100000000", "INBOX_HOLD_BYTES" => "200000000" }.freeze

  def test_the_function_starts_with_the_old_settings_and_with_the_new_ones
    assert_kind_of InboxApp, build_inbox_app({ "INBOX_TABLE" => "t" }, secrets: {})
    assert_kind_of InboxApp, build_inbox_app(FULL, secrets: {})
    assert_equal [ 50 * 10**9, 250 * 10**9 ], inbox_limits({}).to_a
    assert_equal [ 100_000_000, 200_000_000 ], inbox_limits(FULL).to_a
  end

  def test_a_wrong_setting_stops_the_function
    [ { "INBOX_SCOPED_READS" => "yes" }, { "INBOX_FILES" => "1" }, { "INBOX_BUCKET" => "" }, { "INBOX_OWNER" => "" }, { "INBOX_PROJECT" => "" },
      { "INBOX_ALERT_BYTES" => "50GB" }, { "INBOX_ALERT_BYTES" => "0" }, { "INBOX_HOLD_BYTES" => "99" } ].each do |change|
      assert_raises(ArgumentError, change.inspect) { build_inbox_app(FULL.merge(change), secrets: {}) }
    end
  end
end
