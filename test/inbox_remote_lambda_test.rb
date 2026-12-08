# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "uri"
require "open3"
require "tmpdir"
require "fileutils"
require_relative "../scripts/inbox_remote/server"
require_relative "../scripts/inbox_remote/memory_dynamo"
require_relative "../inbox_remote/infra/lambda/handler"

# Ports the reference handler tests (internal/agentinbox/handler_test.go at the
# frozen sha) to the Ruby Lambda, against an in-memory DynamoDB client.
class InboxRemoteLambdaTest < Minitest::Test
  PATRICK = "p" * 40
  CONNER = "c" * 40
  RESTRICTIVE = { "read" => { "patrick" => [ "*" ], "conner" => %w[CONNER SHARED] },
                  "doc_write" => { "qa-handoff" => [ "patrick" ], "cf-min-version" => [ "patrick" ], "*" => [ "patrick" ] } }.freeze

  def setup
    @seq = 0
    build
  end

  def build(policy = nil)
    @logs = []
    @db = InboxRemote::MemoryDynamo.new
    clock = Time.utc(2026, 12, 8)
    store = InboxDynamoStore.new(table: "t", client: @db, now: -> { clock += 0.001 })
    @app = InboxApp.new(store: store, secrets: { "patrick" => PATRICK, "conner" => CONNER, "short" => "x" },
                        policy: InboxApp::Policy.new(policy && JSON.generate(policy)), log: ->(line) { @logs << line })
  end

  def event(method, target, body = "", headers = {})
    uri = URI("https://inbox.test#{target}")
    { "rawPath" => uri.path, "rawQueryString" => uri.query.to_s, "body" => body, "isBase64Encoded" => false,
      "headers" => headers, "requestContext" => { "http" => { "method" => method } } }
  end

  # Signed as secret's party, with a unique timestamp so two identical calls
  # are not replays of each other.
  def signed(method, target, secret, body = "")
    return event(method, target, body) if secret.nil?

    party = { PATRICK => "patrick", CONNER => "conner" }.fetch(secret, "patrick")
    @seq += 1
    ts = (Time.now.to_i - (@seq % 200)).to_s
    uri = URI("https://inbox.test#{target}")
    sig = InboxRemote::Signer.sign(secret, method, URI.decode_www_form_component(uri.path), URI.decode_www_form(uri.query.to_s), ts, body)
    event(method, target, body, "X-Inbox-Party" => party, "X-Inbox-Timestamp" => ts, "X-Inbox-Signature" => sig)
  end

  def call(ev) = @app.call(ev).then { |r| [ r[:statusCode], r[:body], r[:headers] ] }

  def run_signed(*args) = call(signed(*args))

  def test_rejects_missing_wrong_and_short_tokens
    [ nil, "nope", "x" ].each { |tok| assert_equal 401, run_signed("GET", "/whoami", tok).first, tok.inspect }
    code, body, = run_signed("GET", "/whoami", CONNER)
    assert_equal [ 200, "conner" ], [ code, JSON.parse(body)["party"] ]
  end

  def test_send_and_poll_by_cursor
    %w[one two three].each do |subj|
      assert_equal 201, run_signed("POST", "/messages/SHARED", PATRICK, %({"subject":"#{subj}","body":"secret-body-#{subj}"})).first
    end
    code, body, = run_signed("GET", "/messages/SHARED?limit=2", CONNER)
    first = JSON.parse(body)
    assert_equal 200, code
    assert_equal %w[one two], first["messages"].map { |m| m["subject"] }
    assert_equal "patrick", first["messages"].first["from"]
    _, body, = run_signed("GET", "/messages/SHARED?since=#{URI.encode_www_form_component(first['cursor'])}", CONNER)
    assert_equal %w[three], JSON.parse(body)["messages"].map { |m| m["subject"] }
    refute(@logs.any? { |l| l.include?("secret-body") || l.include?(PATRICK) }, "logs carry message content or a token")
  end

  def test_an_empty_poll_keeps_the_cursor
    _, body, = run_signed("GET", "/messages/QA?since=00000000000000000001%23ab", PATRICK)
    assert_equal({ "messages" => [], "cursor" => "00000000000000000001#ab" }, JSON.parse(body))
  end

  def test_doc_latest_version_wins_and_old_version_expires
    assert_equal 404, run_signed("GET", "/docs/handoff", PATRICK).first
    run_signed("PUT", "/docs/handoff", PATRICK, "v1 text")
    run_signed("PUT", "/docs/handoff", PATRICK, "v2 text")
    code, body, headers = run_signed("GET", "/docs/handoff", CONNER)
    assert_equal [ 200, "v2 text", "patrick" ], [ code, body, headers["x-doc-updated-by"] ]
    refute_empty headers["x-doc-version"]
    versions = @db.items["doc#handoff"]
    assert_equal InboxDynamoStore::DOC_VERSION_TTL, versions[0]["ttl"] - Time.utc(2026, 12, 8).to_i, "replaced version expires in 90 days"
    refute versions[1].key?("ttl"), "the latest version has no ttl"
  end

  def test_messages_expire_after_30_days
    run_signed("POST", "/messages/QA", PATRICK, '{"subject":"hi"}')
    item = @db.items["inbox#QA"].first
    assert_in_delta Time.utc(2026, 12, 8).to_i + InboxDynamoStore::MESSAGE_TTL, item["ttl"], 1
  end

  def test_open_by_default
    [ [ "PUT", "/docs/qa-handoff", "x" ], [ "PUT", "/docs/cf-min-version", "0.0.1" ], [ "GET", "/messages/PATRICK", "" ],
      [ "POST", "/messages/proj.QA", '{"subject":"hi"}' ], [ "GET", "/messages/proj.QA", "" ] ].each do |method, path, body|
      code, text, = run_signed(method, path, CONNER, body)
      assert_operator code, :<, 300, "#{method} #{path}: #{text}"
    end
    _, body, = run_signed("GET", "/messages/proj.QA", PATRICK)
    assert_equal "proj.QA", JSON.parse(body)["messages"].first["role"], "a dotted role is kept as sent"
  end

  def test_configured_list_denies
    build(RESTRICTIVE)
    [ [ "PUT", "/docs/qa-handoff", "x" ], [ "PUT", "/docs/cf-min-version", "0.0.1" ], [ "PUT", "/docs/other", "x" ],
      [ "GET", "/messages/PATRICK", "" ], [ "GET", "/messages/DRYRUN", "" ] ].each do |method, path, body|
      code, text, = run_signed(method, path, CONNER, body)
      assert_equal [ 403, "forbidden" ], [ code, JSON.parse(text)["error"] ], "#{method} #{path}"
    end
    [ [ "GET", "/messages/CONNER", CONNER, "" ], [ "POST", "/messages/PATRICK", CONNER, '{"subject":"hi"}' ],
      [ "GET", "/docs/none", CONNER, "" ], [ "GET", "/messages/CONNER", PATRICK, "" ],
      [ "PUT", "/docs/qa-handoff", PATRICK, "x" ] ].each do |method, path, tok, body|
      refute_includes [ 401, 403 ], run_signed(method, path, tok, body).first, "#{method} #{path}"
    end
  end

  def test_replay_is_rejected
    ev = signed("POST", "/messages/SHARED", PATRICK, '{"subject":"once"}')
    assert_equal 201, call(ev).first
    code, body, = call(ev)
    assert_equal [ 409, "replay" ], [ code, JSON.parse(body)["error"] ]
    assert_equal 1, @db.items["inbox#SHARED"].size
  end

  # A timestamp ahead of the server clock stays valid until ts + skew, so
  # the nonce must outlive now + skew; the fake sweeps expired items.
  def test_the_replay_nonce_outlives_a_future_timestamp
    now = Time.now
    db = InboxRemote::MemoryDynamo.new(clock: -> { now })
    app = InboxApp.new(store: InboxDynamoStore.new(table: "t", client: db), secrets: { "patrick" => PATRICK },
                       now: -> { now }, log: ->(_) { })
    ts = (now.to_i + 290).to_s
    sig = InboxRemote::Signer.sign(PATRICK, "GET", "/whoami", nil, ts, "")
    ev = event("GET", "/whoami", "", "X-Inbox-Party" => "patrick", "X-Inbox-Timestamp" => ts, "X-Inbox-Signature" => sig)
    assert_equal 200, app.call(ev)[:statusCode]
    assert_equal now.to_i + 290 + 300, db.items.values.flatten.first["ttl"]
    now += 400
    assert_equal 409, app.call(ev)[:statusCode], "still within skew of ts, so still a replay"
    now += 200
    assert_equal 401, app.call(ev)[:statusCode], "past ts + skew the signature is stale anyway"
  end

  def test_a_replayed_get_is_rejected_too
    ev = signed("GET", "/whoami", PATRICK)
    assert_equal 200, call(ev).first
    assert_equal 409, call(ev).first
  end

  def test_rejects_stale_timestamp
    ts = (Time.now.to_i - 600).to_s
    sig = InboxRemote::Signer.sign(PATRICK, "GET", "/whoami", nil, ts, "")
    ev = event("GET", "/whoami", "", "X-Inbox-Party" => "patrick", "X-Inbox-Timestamp" => ts, "X-Inbox-Signature" => sig)
    assert_equal 401, call(ev).first
  end

  def test_query_is_signed
    ts = Time.now.to_i.to_s
    try = lambda do |target|
      sig = InboxRemote::Signer.sign(PATRICK, "GET", "/messages/QA", { "limit" => "5" }, ts, "")
      call(event("GET", target, "", "X-Inbox-Party" => "patrick", "X-Inbox-Timestamp" => ts, "X-Inbox-Signature" => sig)).first
    end
    assert_equal 401, try.call("/messages/QA?limit=6"), "tampered query"
    assert_equal 401, try.call("/messages/QA"), "dropped query"
    assert_equal 200, try.call("/messages/QA?limit=5"), "signed query"
  end

  def test_canonical_target_sorts_keys
    query = URI.decode_www_form("since=a%23b&limit=5")
    assert_equal "/messages/QA?limit=5&since=a%23b", InboxRemote::Signer.target("/messages/QA", query)
  end

  def test_size_limits
    big = "a" * (InboxApp::MAX_BODY_BYTES + 1)
    code, body, = run_signed("PUT", "/docs/big", PATRICK, big)
    assert_equal [ 413, { "error" => "too_large", "max_bytes" => 65_536 } ], [ code, JSON.parse(body) ]
    # A declared Content-Length over the cap is refused before any read or auth.
    ev = event("PUT", "/docs/big", "small", "Content-Length" => (InboxApp::MAX_BODY_BYTES + 1).to_s)
    assert_equal 413, call(ev).first
    refute_equal 200, run_signed("GET", "/docs/..%2Fetc", PATRICK).first, "bad name accepted"
    code, body, = run_signed("POST", "/messages/QA", PATRICK, '{"body":"no subject"}')
    assert_equal [ 400, "bad_message" ], [ code, JSON.parse(body)["error"] ]
    assert_equal 400, run_signed("GET", "/messages/QA?limit=999", PATRICK).first
  end

  def test_bad_names_and_bodies
    assert_equal "bad_role", JSON.parse(run_signed("POST", "/messages/-x", PATRICK, '{"subject":"a"}')[1])["error"]
    assert_equal "bad_name", JSON.parse(run_signed("PUT", "/docs/.x", PATRICK, "x")[1])["error"]
    [ "[1]", "nope", '{"subject":1}', '{"subject":"a","body":2}' ].each do |raw|
      assert_equal 400, run_signed("POST", "/messages/QA", PATRICK, raw).first, raw
    end
    assert_equal 404, run_signed("GET", "/nowhere", PATRICK).first
  end

  def test_bad_percent_encoding_is_a_400_before_auth
    [ [ "/%zz", "" ], [ "/docs/a%", "" ] ].each do |path, query|
      ev = event("GET", "/whoami").merge("rawPath" => path, "rawQueryString" => query)
      code, body, = call(ev)
      assert_equal [ 400, { "error" => "bad_request" } ], [ code, JSON.parse(body) ], "#{path}?#{query}"
      assert_equal [ "GET", "unmatched", 400, "" ], JSON.parse(@logs.last).values_at("method", "route", "status", "party")
    end
  end

  def test_a_known_route_with_the_wrong_method_is_405
    code, body, headers = run_signed("DELETE", "/messages/QA", PATRICK)
    assert_equal [ 405, "Method Not Allowed\n", "GET, POST" ], [ code, body, headers["allow"] ]
    assert_equal [ 405, "GET" ], run_signed("POST", "/whoami", PATRICK, "{}").then { |c, _b, h| [ c, h["allow"] ] }
    assert_equal "GET, PUT", run_signed("POST", "/docs/x", PATRICK, "x")[2]["allow"]
    run_signed("PATCH", "/docs/x", PATRICK, "x")
    line = JSON.parse(@logs.last)
    assert_equal [ "PATCH", "unmatched", 405, "patrick" ], line.values_at("method", "route", "status", "party")
    assert_equal 401, call(event("DELETE", "/messages/QA")).first, "auth still comes first"
  end

  def test_logs_carry_method_route_status_and_party_only
    run_signed("POST", "/messages/QA", PATRICK, '{"subject":"private subject"}')
    line = JSON.parse(@logs.last)
    assert_equal({ "msg" => "request", "method" => "POST", "route" => "POST /messages/{role}", "status" => 201, "party" => "patrick" }, line)
    refute_includes @logs.join, "private subject"
  end

  def test_store_failure_is_internal_and_logs_no_content
    @db.define_singleton_method(:query) { |**| raise IOError, "boom with secret-body" }
    code, body, = run_signed("GET", "/messages/QA", PATRICK)
    assert_equal [ 500, "internal" ], [ code, JSON.parse(body)["error"] ]
    refute_includes @logs.join, "secret-body"
  end

  def test_the_client_signs_requests_the_server_accepts
    require_relative "../scripts/inbox_remote"
    transport = lambda do |method, uri, headers, body|
      ev = event(method, uri.request_uri, body.to_s, headers)
      r = @app.call(ev)
      [ r[:statusCode], r[:headers], r[:body] ]
    end
    config = InboxRemote::Config::Settings.new(endpoint: "https://inbox.test/", party: "patrick", secret: PATRICK)
    client = InboxRemote::Client.new(config, transport: transport, clock: -> { Time.now.to_i })
    assert_equal "patrick", client.whoami["party"]
    sent = client.post_message("proj.QA", subject: "hi", body: "there")
    client.post_message("proj.QA", subject: "next")
    polled = client.poll("proj.QA", since: sent["cursor"], limit: 5)
    assert_equal %w[next], polled["messages"].map { |m| m["subject"] }, "a cursor with # round-trips through the signed query"
    client.put_doc("handoff", "text")
    assert_equal [ "text", "patrick" ], client.get_doc("handoff").then { |d| [ d.text, d.updated_by ] }
  end

  # Signature test vectors, published with the frozen protocol.
  def test_signature_vectors_server_side
    vectors = JSON.parse(File.read(File.expand_path("fixtures/inbox_remote/vectors.json", __dir__)))
    secret = vectors.fetch("secret")
    vectors.fetch("vectors").each do |v|
      path, query = v.fetch("target").split("?", 2)
      assert_equal v.fetch("signature"),
                   InboxRemote::Signer.sign(secret, v.fetch("method"), path, URI.decode_www_form(query.to_s), v.fetch("timestamp"), v.fetch("body")),
                   v.fetch("target")
    end
  end

  # The vectors through the whole handler: a request carrying a vector's
  # signature authenticates at the vector's own time.
  def test_signature_vectors_authenticate_through_the_handler
    vectors = JSON.parse(File.read(File.expand_path("fixtures/inbox_remote/vectors.json", __dir__)))
    vectors.fetch("vectors").each do |v|
      app = InboxApp.new(store: InboxDynamoStore.new(table: "t", client: InboxRemote::MemoryDynamo.new), secrets: { "dryrun" => vectors.fetch("secret") },
                         now: -> { Time.at(v.fetch("timestamp").to_i) }, log: ->(_) { })
      ev = event(v.fetch("method"), v.fetch("target"), v.fetch("body"),
                 "X-Inbox-Party" => "dryrun", "X-Inbox-Timestamp" => v.fetch("timestamp"), "X-Inbox-Signature" => v.fetch("signature"))
      refute_equal 401, app.call(ev)[:statusCode], v.fetch("target")
    end
  end

  def test_secret_ids_parse_and_a_missing_secret_is_skipped
    assert_equal({ "a" => "arn:1", "b" => "x/y" }, parse_secret_ids(" a=arn:1, b=x/y "))
    assert_raises(ArgumentError) { parse_secret_ids("a") }
    not_found = Class.new(StandardError) { def self.name = "Aws::SecretsManager::Errors::ResourceNotFoundException" }
    client = Object.new
    client.define_singleton_method(:get_secret_value) do |secret_id:|
      raise not_found, "no value" if secret_id == "missing"
      raise IOError, "throttled" if secret_id == "flaky"

      Struct.new(:secret_string).new(" #{'s' * 40}\n")
    end
    out, = capture_io { @secrets = load_party_secrets("a=ok,b=missing", client: client) }
    assert_equal({ "a" => "s" * 40 }, @secrets)
    assert_includes out, '"party":"b"'
    # A transient failure is not a missing secret: it raises, so the handler
    # never memoizes an app that is missing that party.
    assert_raises(IOError) { capture_io { load_party_secrets("a=ok,c=flaky", client: client) } }
  end

  # Two senders can commit out of cursor order. A poll that returned the later
  # message would save its cursor and never see the earlier one, so a poll
  # holds back anything younger than the settle window.
  def test_a_poll_holds_back_messages_younger_than_the_settle_window
    clock = Time.utc(2026, 12, 8)
    store = InboxDynamoStore.new(table: "t", client: InboxRemote::MemoryDynamo.new, now: -> { clock }, settle: 2)
    old = store.put_message(role: "QA", from: "a", subject: "old", body: "1")
    clock += 3
    store.put_message(role: "QA", from: "b", subject: "young", body: "2")
    clock += 1
    assert_equal [ "old" ], store.messages("QA", "", 50).map { |m| m[:subject] }
    clock += 1
    assert_equal [ "young" ], store.messages("QA", old[:cursor], 50).map { |m| m[:subject] }
  end

  def test_polls_read_with_strong_consistency
    seen = nil
    db = InboxRemote::MemoryDynamo.new
    db.define_singleton_method(:query) { |**args| seen = args[:consistent_read]; super(**args) }
    InboxDynamoStore.new(table: "t", client: db).messages("QA", "", 50)
    assert_equal true, seen
  end

  # redeploy.sh's destroy guard, run with jq over a plan shaped like
  # `terraform show -json`: a delete of the URL, the function, its role or a
  # public permission, the table or a party secret is caught; an in-place
  # update is not. Replacing the function drops its URL with it, and replacing
  # a permission leaves the URL answering 403 until the create lands.
  def test_redeploy_refuses_a_plan_that_deletes_a_guarded_resource
    script = File.read(File.expand_path("../inbox_remote/infra/redeploy.sh", __dir__))
    filter = script[/^guarded='(.+)'$/, 1]
    change = ->(type, name, *actions) { { "type" => type, "address" => "#{type}.#{name}", "change" => { "actions" => actions } } }
    plan = { "resource_changes" => [
      change.call("aws_secretsmanager_secret", "party[\"alice\"]", "delete"),
      change.call("aws_dynamodb_table", "inbox", "delete", "create"),
      change.call("aws_lambda_function_url", "inbox", "update"),
      change.call("aws_lambda_function", "inbox", "delete", "create"),
      change.call("aws_lambda_permission", "url", "delete", "create"),
      change.call("aws_lambda_permission", "url_invoke", "update"),
      change.call("aws_iam_role", "inbox", "delete"),
      change.call("aws_iam_role_policy", "inbox", "delete", "create"),
      change.call("aws_secretsmanager_secret", "party[\"bob\"]", "no-op")
    ] }
    out = IO.popen([ "jq", "-r", filter ], "r+") do |io|
      io.write(JSON.generate(plan))
      io.close_write
      io.read
    end
    expected = [
      "aws_secretsmanager_secret.party[\"alice\"]", "aws_dynamodb_table.inbox", "aws_lambda_function.inbox",
      "aws_lambda_permission.url", "aws_iam_role.inbox"
    ]
    assert_equal expected, out.split("\n")
  end

  # An existing stack that ran the reference implementation is adopted by
  # import. Its permission statements keep their ids (a new id replaces the
  # statement), and the party list has no default (an apply that forgot it
  # would delete every secret).
  def test_terraform_keeps_the_reference_statement_ids_and_requires_parties
    infra = File.expand_path("../inbox_remote/infra", __dir__)
    ids = File.read(File.join(infra, "lambda.tf")).scan(/statement_id\s+= "([^"]+)"/).flatten
    assert_equal %w[FunctionURLAllowPublicAccess FunctionURLAllowInvokeViaUrl], ids
    parties = File.read(File.join(infra, "variables.tf"))[/variable "parties" \{.*?\n\}\n/m]
    refute_match(/^\s*default\s*=/, parties)
  end

  # build.sh installs from a pinned image and a committed lockfile, and
  # refuses to build without the lockfile.
  def test_build_is_pinned_and_needs_the_lockfile
    infra = File.expand_path("../inbox_remote/infra", __dir__)
    script = File.read(File.join(infra, "build.sh"))
    assert_match(%r{image="\$\{CF_LAMBDA_BUILD_IMAGE:-public\.ecr\.aws/sam/build-ruby3\.4@sha256:[0-9a-f]{64}\}"}, script)
    assert_includes script, "deployment true"
    lock = File.read(File.join(infra, "lambda", "Gemfile.lock"))
    assert_includes lock[/^PLATFORMS\n(?:  .+\n)+/], "  aarch64-linux\n"
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "inbox_remote/infra/lambda"))
      FileUtils.cp(File.join(infra, "build.sh"), File.join(dir, "inbox_remote/infra"))
      FileUtils.cp(File.join(infra, "lambda", "Gemfile"), File.join(dir, "inbox_remote/infra/lambda"))
      out, status = Open3.capture2e({ "CF_SKIP_GEMS" => "1" }, "bash", File.join(dir, "inbox_remote/infra/build.sh"))
      refute status.success?
      assert_includes out, "Gemfile.lock is missing"
      refute File.exist?(File.join(dir, "inbox_remote/infra/build")), "nothing staged"
    end
  end
end
