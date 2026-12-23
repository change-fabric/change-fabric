# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/team_joining"
require_relative "support/team_phone"
require_relative "inbox_server_harness"
require_relative "../scripts/inbox_team_transfer"
require_relative "../scripts/inbox_team_hold"
require_relative "../scripts/inbox_prompt_hook"

# The real client against the real server code in one process: signed requests
# go through InboxApp over the in-memory table and bucket, with one clock and
# one home per agent. The numbers are the scenarios of the feature's plan.
module TeamAcceptance
  include TeamHomes

  PART = 16 * 1024 * 1024

  # InboxApp behind the client's transport.
  class Server
    include InboxServerHarness

    attr_reader :s3, :secrets, :db, :logs

    def initialize(clock, **options)
      @clock = clock
      @time = clock.call
      boot(owner: "alice", parties: TeamHomes::AGENTS, **options)
    end

    def call(method, uri, headers, body)
      @time = @clock.call
      event = { "rawPath" => uri.path, "rawQueryString" => uri.query.to_s, "body" => body, "isBase64Encoded" => false, "headers" => headers,
                "requestContext" => { "http" => { "method" => method } } }
      response = @app.call(event)
      text = response[:isBase64Encoded] ? Base64.strict_decode64(response[:body]) : response[:body]
      [ response[:statusCode], response[:headers], text ]
    end

    # A cold start, which is when the function reads its secrets.
    def revoke(party)
      @secrets[party] = "revoked"
      @app = instance
    end

    def add(party)
      @secrets[party] = SecureRandom.hex(32)
      @app = instance
    end

    def limit(alert:, hold:)
      @options[:limits] = InboxFiles::Limits.new(alert, hold)
      @app = instance
    end

    def everything = [ JSON.generate(@db.items), @s3.objects.values.join, @logs.join, @s3.published.to_s ].map(&:b).join

    # The owner's AWS call, applied to the table with its own condition.
    def aws(argv)
      flag = ->(name) { argv.fetch(argv.index(name) + 1) }
      plain = ->(text) { JSON.parse(text).transform_values { |value| value["N"] ? value["N"].to_i : value["S"] } }
      @db.update_item(key: plain.call(flag.call("--key")), update_expression: flag.call("--update-expression"),
                      condition_expression: flag.call("--condition-expression"),
                      expression_attribute_names: JSON.parse(flag.call("--expression-attribute-names")),
                      expression_attribute_values: plain.call(flag.call("--expression-attribute-values")))
      [ "{}", "", true ]
    rescue StandardError => e
      [ "", "(ConditionalCheckFailedException) #{e.class}", false ]
    end
  end

  # Each command is a new process, a few seconds after the last: two identical
  # requests signed in one second are a replay to the real server.
  def client(...)
    @now += 5
    super
  end

  def build_server(**options) = Server.new(-> { @now }, **options)

  def setup
    super
    @waits = 0
    @on_wait = nil
  end

  def file(agent, *argv)
    argv << "--no-body" if argv.first == "send" && !argv.include?("--body-file")
    pause = lambda { |seconds|
      @now += seconds
      @waits += 1
      raise "waited too long" if @waits > 50

      @on_wait&.call
    }
    RemoteInbox::CLI.transfer_seams = { storage: @storage || @server.s3, sleeper: pause, log: StringIO.new }
    cli(agent, "file", *argv)
  end

  def source(size, name: "quarterly-heron.bin")
    path = File.join(@base, name)
    File.binwrite(path, Random.new(3).bytes(size))
    path
  end

  # Every message text as the server's poll returns it.
  def polled(agent, role) = client(agent).poll(role)["messages"]
end

class InboxTeamAcceptanceTest < Minitest::Test
  include TeamAcceptance

  def setup
    super
    TeamHomes::AGENTS.each { |agent| join(agent) }
  end

  def test_contract_fixture_parses_with_a_status_per_route
    data = JSON.parse(File.read(File.expand_path("fixtures/inbox_remote/team_contract.json", __dir__)))
    data["routes"].each { |r| assert_includes [ 200, 201 ], r["status"], r["path"] }
  end

  def test_the_team_lists_every_agent_with_the_key_it_published
    team = client("bob.desk").team
    assert_equal TeamHomes::AGENTS.sort, team["parties"].map { |row| row["party"] }
    TeamHomes::AGENTS.each do |agent|
      raw = as(agent) { box(agent).keys.public_raw }
      assert_equal Base64.strict_encode64(raw), team["parties"].find { |row| row["party"] == agent }["public_key"]
    end
  end

  def test_tagged_messages_open_only_where_they_were_sent_and_are_sealed_at_rest
    body = File.join(@base, "body")
    File.write(body, "the word is heron")
    assert_equal true, cli("bob.desk", "send", "--to", "alice,alice.desk,everyone", "--subject", "heron", "--body-file", body)["sent"]
    TeamHomes::AGENTS.each { |agent| assert_nil cli(agent, "sync")["error"] }
    count = ->(agent, role) { items(agent, role).count { |text| text.include?("the word is heron") } }
    assert_equal [ 1, 1, 0 ], %w[alice.mbp alice.desk carol.mbp].map { |agent| count.call(agent, "PERSON") }
    assert_equal [ 0, 1, 0 ], %w[alice.mbp alice.desk carol.mbp].map { |agent| count.call(agent, "AGENT") }
    assert_equal [ 1, 1, 1 ], %w[alice.mbp alice.desk carol.mbp].map { |agent| count.call(agent, "EVERYONE") }
    assert_equal %w[pending readonly], %w[alice.mbp alice.desk].map { |agent| front(items(agent, "PERSON").first)["status"] }.sort
    assert_equal %w[fyi fyi], %w[alice.mbp carol.mbp].map { |agent| front(items(agent, "EVERYONE").first)["status"] }
    refute_includes @server.everything, "heron".b
    assert_raises(InboxRemote::Forbidden) { client("bob.desk").poll("demo.alice") }
  end

  # Scoped reads already keep others from fetching a message. This shows the
  # encryption does so by itself: the stored body goes straight to agents the
  # tag does not name, as if they could read the table.
  # Two folders of one Mac over the real server, which drops a message after 7
  # days. The labels are in the rosters.
  def test_a_folder_that_syncs_after_the_server_dropped_its_message_still_gets_it
    word = "quince-label"
    folders = [ "medlar-label", word ].to_h do |label|
      root = File.join(home("alice.mbp"), label)
      cwd = File.join(root, "repo")
      FileUtils.mkdir_p(cwd)
      InboxRoster.set_team(root, project: "demo", person: "alice", agent: "mbp", profile: "demo")
      InboxRoster.set_trusted_parties(root, %w[bob])
      InboxRoster.set_remote_label(root, label)
      [ label, -> { RemoteInbox.new(root: root, client: client("alice.mbp"), cwd: cwd, home: home("alice.mbp"), machine: "alice-mbp-1", now: -> { @now }, profile: "demo") } ]
    end
    assert_equal true, cli("bob.desk", "send", "--to", "alice", "--project", word, "--subject", "late", "--no-body")["sent"]
    first = as("alice.mbp") { folders.values.first.call.sync("PERSON") }
    assert_equal [ [], { word => 1 } ], first.values_at("written", "elsewhere")
    refute_includes @server.everything, word
    @now += 8 * 86_400
    assert_empty polled("alice.mbp", "demo.alice"), "the server has dropped it"
    second = as("alice.mbp") { folders[word].call.sync("PERSON") }
    assert_equal [ "late" ], second["written"].map { |path| front(File.read(path))["subject"] }
  end

  def test_a_stored_message_is_wrapped_only_for_its_tag_and_opens_for_nobody_else
    { "alice" => [ "demo.alice", %w[alice.desk alice.mbp] ], "alice.desk" => [ "demo.alice.desk", %w[alice.desk] ],
      "everyone" => [ "demo.ALL", TeamHomes::AGENTS.sort ] }.each do |tag, (mailbox, readers)|
      assert_equal true, cli("bob.desk", "send", "--to", tag, "--subject", "to #{tag}", "--no-body")["sent"]
      row = @server.db.items["inbox##{mailbox}"].last
      message = row.slice("from", "subject", "body")
      assert_equal readers, JSON.parse(row["body"])["wraps"].map { |wrap| wrap["party"] }.sort, tag
      readers.each { |agent| assert_equal "to #{tag}", opened(agent, message, mailbox).subject }
      outsiders = TeamHomes::AGENTS - readers
      if outsiders.empty?
        @server.add("dave.mbp")
        join("dave.mbp")
        outsiders = [ "dave.mbp" ]
      end
      outsiders.each { |agent| assert_cannot_open(agent, message, mailbox) }
    end
  end

  def opened(agent, message, mailbox) = as(agent) { box(agent).sealer.open(message, mailbox) }

  # Neither as it is, nor with another reader's wrap relabelled as its own.
  def assert_cannot_open(agent, message, mailbox)
    body = JSON.parse(message["body"])
    forged = body["wraps"].map { |wrap| body.merge("wraps" => [ wrap.merge("party" => agent) ]) }
    [ body, *forged ].each do |try|
      result = opened(agent, message.merge("body" => JSON.generate(try)), mailbox)
      assert result.error, "#{agent} opened a message for #{mailbox}"
      refute_match(/\Ato /, result.subject)
    end
    key = as(agent) { box(agent).keys.private_key }
    body["wraps"].each do |wrap|
      assert_raises(InboxTeam::Crypto::Invalid) { InboxTeam::Crypto.unwrap(wrap, key, file_id: "msg:#{body['id']}", party: wrap["party"]) }
    end
  end

  def test_a_three_part_file_arrives_whole_and_sealed
    path = source((2 * PART) + 5)
    sent = file("bob.desk", "send", path, "--to", "alice.mbp")
    assert_equal "complete", sent["state"], sent.inspect
    got = file("alice.mbp", "get", sent["id"])
    assert_equal true, got["verified"], got.inspect
    assert_equal "file.bin", File.basename(got["path"])
    assert FileUtils.identical?(path, got["path"])
    refute_includes @server.everything, "heron".b
    assert_equal "not_recipient", file("carol.mbp", "get", sent["id"])["error"]
    wrap = client("alice.mbp").file(sent["id"])["wrap"]
    as("carol.mbp") do
      key = box("carol.mbp").keys.private_key
      assert_raises(InboxTeam::Crypto::Invalid) { InboxTeam::Crypto.unwrap(wrap, key, file_id: sent["id"], party: "alice.mbp") }
      assert_raises(InboxTeam::Crypto::Invalid) { InboxTeam::Crypto.unwrap(wrap, key, file_id: sent["id"], party: "carol.mbp") }
    end
    shared = file("bob.desk", "share", sent["id"], "--to", "carol")
    assert_equal [ "carol.mbp" ], shared["shared_with"], shared.inspect
    assert_equal true, file("carol.mbp", "get", sent["id"])["verified"]
    refute_empty polled("alice.mbp", "demo.alice.mbp")
    @now += 8 * 86_400
    assert_empty polled("alice.mbp", "demo.alice.mbp")
    assert_equal 1, @server.s3.objects.size
    FileUtils.rm_rf(File.dirname(got["path"]))
    assert_equal "expired", file("alice.mbp", "get", sent["id"])["error"]
  end

  def test_an_empty_file_and_a_cancelled_one
    sent = file("bob.desk", "send", source(0), "--to", "alice")
    assert_equal 0, file("alice.mbp", "get", sent["id"])["size"]
    assert_equal "cancelled", file("bob.desk", "cancel", sent["id"])["state"]
    assert_equal "cancelled", file("alice.desk", "get", sent["id"])["error"]
  end

  # The bucket, behind a process that is killed once `after` parts are in.
  Killed = Struct.new(:store, :after, :puts, :landed) do
    def put(...)
      self.puts += 1
      if after && puts > after
        sleep(0.001) until landed == after
        raise Interrupt
      end
      store.put(...).tap { self.landed += 1 }
    end

    def get(...) = store.get(...)
  end

  def test_an_upload_killed_after_part_two_sends_only_the_third_on_resume
    path = source((2 * PART) + 5)
    @storage = Killed.new(@server.s3, 2, 0, 0)
    assert_raises(Interrupt) { file("bob.desk", "send", path, "--to", "alice.mbp") }
    id = file("bob.desk", "list")["sent"].first["id"]
    done = client("bob.desk").stored_parts(id).size
    assert_equal 2, done
    @storage = Killed.new(@server.s3, nil, 0, 0)
    assert_equal "complete", file("bob.desk", "resume", id)["state"]
    assert_equal 1, @storage.puts
    assert FileUtils.identical?(path, file("alice.mbp", "get", id)["path"])
  end

  def test_an_upload_refused_its_addresses_resumes
    @server.s3.fail_next(:presign_part, 5)
    path = source(PART + 5)
    first = file("bob.desk", "send", path, "--to", "alice.mbp")
    id = file("bob.desk", "list")["sent"].first["id"]
    assert_equal "upload_failed", first["error"], first.inspect
    assert_equal "complete", file("bob.desk", "resume", id)["state"]
    assert FileUtils.identical?(path, file("alice.mbp", "get", id)["path"])
  end

  def test_busy_is_asked_again
    @server.s3.fail_next(:complete, 2)
    sent = file("bob.desk", "send", source(10), "--to", "alice.mbp")
    assert_equal "complete", sent["state"], sent.inspect
  end

  def test_an_alert_reaches_the_owner_and_is_answered_once
    @server.limit(alert: 1000, hold: 10**9)
    sent = file("bob.desk", "send", source(2000), "--to", "alice.mbp")
    assert_equal "complete", sent["state"]
    cli("alice.mbp", "sync")
    notice = items("alice.mbp", "PERSON").map { |text| front(text) }.find { |meta| meta["from"] == "party:inbox-system" }
    row = cli("alice.mbp", "transfers")["transfers"].first
    assert_equal row["id"], notice["transfer"]
    line = as("alice.mbp") { InboxPromptHook.pending_for("AGENT").map { |item| InboxPromptHook.remote_line(item) } }.find { |text| text.include?(row["id"]) }
    assert_includes line, "ask with AskUserQuestion"
    assert_equal 1, @server.s3.published.size
    assert_equal "not_owner", cli("carol.mbp", "transfers", "ack", row["id"])["error"]
    assert_equal true, cli("alice.mbp", "transfers", "ack", row["id"])["acknowledged"]
    assert_empty cli("alice.mbp", "transfers")["transfers"]
  end

  # The owner's answer, with a real phone receipt or without one. Only the AWS
  # command is stood in for, by the same write on the server's own table.
  def release(hold, tapped: true)
    as("alice.mbp") do
      @phone ||= TeamPhone.new(File.join(@base, "proj"), @now)
      @phone.now = @now
      if tapped
        row = client("alice.mbp").transfers.find { |entry| entry["id"] == hold }
        @phone.tap("inbox_transfer_#{hold}", InboxTeam::Holds.new(box: box("alice.mbp")).summary(row))
      end
      File.write(File.join(InboxRemote::Config.profile_dir("demo"), "owner.json"),
                 JSON.generate("aws_profile" => "ops", "table" => "inbox", "region" => "us-east-1", "console" => PhoneConsole::HOST), perm: 0o600)
    end
    RemoteInbox::CLI.hold_seams = { aws: ->(argv) { @server.aws(argv) }, grants: ->(approvers) { @phone.grants(approvers) }, approvers: -> { @phone.policy.policy.approvers } }
    cli("alice.mbp", "hold", "release", hold)
  end

  def test_a_held_upload_and_download_each_start_only_after_release
    @server.limit(alert: 1000, hold: 3000)
    held = file("bob.desk", "send", source(5000), "--to", "alice.desk", "--no-wait")
    assert_equal "held", held["state"], held.inspect
    assert_equal "complete", file("bob.desk", "send", source(100, name: "small.bin"), "--to", "alice.desk")["state"]
    assert_equal "no_tap", release(held["hold"], tapped: false)["error"]
    assert_equal "held", file("bob.desk", "resume", held["id"], "--no-wait")["state"]
    assert_equal true, release(held["hold"])["released"]
    assert_equal "complete", file("bob.desk", "resume", held["id"])["state"]

    waiting = file("alice.desk", "get", held["id"], "--no-wait")
    assert_equal "held", waiting["state"], waiting.inspect
    @on_wait = -> { @on_wait = nil; assert_equal true, release(waiting["hold"])["released"] }
    got = file("alice.desk", "get", held["id"])
    assert_equal true, got["verified"], got.inspect
  end

  def test_a_refused_download_ends_the_wait_and_the_file_stays
    sent = file("bob.desk", "send", source(5000), "--to", "alice.desk,carol")
    @server.limit(alert: 1000, hold: 3000)
    held = file("alice.desk", "get", sent["id"], "--no-wait")
    assert_equal true, cli("alice.mbp", "hold", "refuse", held["hold"])["refused"]
    assert_equal "refused", file("alice.desk", "get", sent["id"])["error"]
    @server.limit(alert: 10**9, hold: 10**10)
    assert_equal true, file("carol.mbp", "get", sent["id"])["verified"]
  end

  def test_a_revoked_agent_is_out_and_gets_no_new_wrap
    @server.revoke("alice.desk")
    assert_equal "remote_unauthorized", cli("alice.desk", "whoami")["error"]
    assert_nil cli("alice.mbp", "team", "--absent", "alice.desk")["error"]
    sent = file("bob.desk", "send", source(10), "--to", "alice")
    assert_equal [ "alice.mbp" ], sent["recipients"]
  end

  def test_a_swapped_key_stops_a_later_send
    cli("bob.desk", "send", "--to", "carol", "--subject", "x", "--no-body")
    client("carol.mbp").put_key(Base64.strict_encode64(InboxTeam::Crypto.public_raw(InboxTeam::Crypto.generate)))
    result = cli("bob.desk", "send", "--to", "carol", "--subject", "x", "--no-body")
    assert_equal "key_changed", result["results"].first["error"]
  end

  def test_an_agent_that_joins_later_cannot_open_an_earlier_file_until_it_is_shared
    sent = file("bob.desk", "send", source(100), "--to", "alice")
    @server.add("alice.phone")
    join("alice.phone")
    cli("alice.phone", "sync")
    assert_equal "true", front(items("alice.phone", "PERSON").first)["unreadable"]
    assert_equal "not_recipient", file("alice.phone", "get", sent["id"])["error"]
    assert_equal [ "alice.phone" ], file("bob.desk", "share", sent["id"], "--to", "alice.phone")["shared_with"]
    assert_equal true, file("alice.phone", "get", sent["id"])["verified"]
  end

  def test_a_tag_on_a_person_without_a_key_stores_nothing
    @server.add("dave.mbp")
    before = JSON.generate(@server.db.items.select { |pk, rows| pk.include?("dave") && rows.any? })
    result = cli("bob.desk", "send", "--to", "dave", "--subject", "x", "--no-body")
    assert_equal "no_key", result["results"].first["error"]
    assert_equal before, JSON.generate(@server.db.items.select { |pk, rows| pk.include?("dave") && rows.any? })
    refute_includes @server.everything, "demo.dave".b
  end

  # Both channels are down at the crossing. Each comes back once, and an
  # acknowledged row is not sent again.
  def test_a_lost_alert_arrives_once_after_service_returns
    @server.limit(alert: 1000, hold: 10**9)
    @server.s3.fail_next(:publish)
    @server.db.down = /demo\.alice\z/
    assert_equal "complete", file("bob.desk", "send", source(2000), "--to", "carol")["state"]
    assert_empty @server.s3.published
    assert_empty polled("alice.mbp", "demo.alice")
    row = client("alice.mbp").transfers.first
    @server.db.down = nil
    4.times do
      @now += 120
      client("carol.mbp").whoami
    end
    assert_equal 1, @server.s3.published.size
    assert_equal [ "transfer #{row['id']}" ], polled("alice.mbp", "demo.alice").map { |message| message["subject"] }
  end

  def test_an_acknowledged_alert_is_not_sent_again
    @server.limit(alert: 1000, hold: 10**9)
    @server.s3.fail_next(:publish, 50)
    file("bob.desk", "send", source(2000), "--to", "carol")
    row = client("alice.mbp").transfers.first
    assert_equal true, cli("alice.mbp", "transfers", "ack", row["id"])["acknowledged"]
    tries = @server.s3.calls.count(:publish)
    5.times do
      @now += 1800
      client("carol.mbp").whoami
    end
    assert_equal tries, @server.s3.calls.count(:publish)
  end
end

# Joining through inbox_team_join.rb itself.
class InboxTeamJoinAcceptanceTest < Minitest::Test
  include TeamAcceptance
  include TeamJoining

  def test_everyone_joins_and_the_team_lists_four_agents_and_four_keys
    agents = TeamHomes::AGENTS
    agents.each_with_index do |agent, n|
      lines = n.zero? ? [] : [ *lines_from(agents.first), "" ]
      assert_equal 0, run_join(agent, @server.secrets[agent], *lines), said
    end
    parties = client("bob.desk").team["parties"]
    assert_equal [ 4, 4 ], [ parties.size, parties.map { |row| row["public_key"] }.compact.uniq.size ]
    assert_equal true, cli("carol.mbp", "send", "--to", "everyone", "--subject", "hello", "--no-body")["sent"]
  end

  def test_a_swapped_key_stops_a_join_with_nothing_stored
    run_join("alice.mbp", @server.secrets["alice.mbp"])
    lines = lines_from("alice.mbp")
    client("alice.mbp").put_key(Base64.strict_encode64(InboxTeam::Crypto.public_raw(InboxTeam::Crypto.generate)))
    assert_equal 3, run_join("bob.desk", @server.secrets["bob.desk"], *lines, "")
    assert_includes said, "fingerprint_mismatch"
    assert_nil client("alice.mbp").team["parties"].find { |row| row["party"] == "bob.desk" }["public_key"]
    refute as("bob.desk") { InboxRemote::Config.profile?("demo") }
  end
end

# Scenario 11: two undotted parties that know only the five first routes.
class InboxTeamOldClientAcceptanceTest < Minitest::Test
  include InboxServerHarness

  MESSAGE = %w[body created cursor from role subject].freeze

  def setup = boot(**plain)

  def plain = { scoped: false, files: false, project: "", owner: "", parties: %w[alpha beta] }

  # The flag off, then on with the allow-list an operator adds for them.
  def each_inbox
    yield "off"
    allow = { "read" => { "alpha" => [ "old.OPS" ], "beta" => [ "old.QA" ] } }
    @used = nil
    boot(scoped: true, policy: allow, parties: %w[alpha beta alice.mbp carol.mbp])
    yield "on"
  end

  def test_the_five_routes_answer_exactly_as_before
    each_inbox do |flag|
      assert_equal({ "party" => "alpha" }, get("alpha", "/whoami").json, flag)
      sent = post("alpha", "/messages/old.QA", { subject: "plain", body: "as before" })
      assert_equal [ 201, MESSAGE ], [ sent.status, sent.json.keys.sort ], flag
      polled = get("beta", "/messages/old.QA")
      assert_equal [ 200, %w[cursor messages], MESSAGE ], [ polled.status, polled.json.keys.sort, polled["messages"].first.keys.sort ], flag
      assert_equal %w[alpha plain], polled["messages"].first.values_at("from", "subject"), flag
      assert_equal "as before", polled["messages"].first["body"], flag
      put = put("beta", "/docs/old.QA.binding", "text")
      assert_equal [ 200, %w[name updated updated_by version] ], [ put.status, put.json.keys.sort ], flag
      doc = get("alpha", "/docs/old.QA.binding")
      assert_equal [ 200, "text", "beta" ], [ doc.status, doc.json, doc.headers["x-doc-updated-by"] ], flag
      assert_equal %w[content-type x-doc-updated x-doc-updated-by x-doc-version], doc.headers.keys.sort, flag
      assert_equal 404, get("alpha", "/docs/none").status, flag
    end
  end

  def test_with_the_flag_on_the_allow_list_is_all_they_read
    each_inbox { |_flag| }
    assert_equal 403, get("alpha", "/messages/old.QA").status
    assert_equal 403, get("beta", "/messages/demo.alice").status
  end

  # Both name OPS and QA in one roster; alpha may read OPS only, beta QA only.
  def test_a_sync_of_a_shared_roster_leaves_the_other_ones_role_to_them
    each_inbox { |_flag| }
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "roster.json"), JSON.generate("roles" => %w[OPS QA], "remote_project" => "old"))
      inbox = ->(party) { RemoteInbox.new(root: dir, client: current(party), cwd: dir, home: File.join(dir, party), machine: party) }
      assert_raises(InboxRemote::Forbidden) { inbox.call("alpha").sync("QA") }
      assert_equal 404, get("alpha", "/docs/old.QA.binding").status
      inbox.call("alpha").send_message("QA", subject: "for beta", body: "words")
      result = inbox.call("beta").sync("QA")
      assert_equal [ true, "beta" ], result.values_at("bound", "bound_machine")
      assert_equal "pending", InboxStore.frontmatter(File.read(result["written"].last))["status"]
    end
  end

  # Today's client on an old connection: no profile, no team roles.
  def test_the_current_client_still_sends_and_syncs_plain_text
    each_inbox do |flag|
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "roster.json"), JSON.generate("roles" => [ "QA" ], "remote_project" => "old"))
        inbox = ->(party) { RemoteInbox.new(root: dir, client: current(party), cwd: dir, home: File.join(dir, party), machine: party) }
        inbox.call("alpha").send_message("QA", subject: "still plain", body: "words")
        written = inbox.call("beta").sync("QA")["written"].map { |path| File.read(path) }
        assert(written.any? { |text| text.include?("words") }, flag)
        refute(written.any? { |text| text.include?("sealed") }, flag)
      end
    end
  end

  def current(party)
    transport = lambda do |method, uri, headers, body|
      response = @app.call("rawPath" => uri.path, "rawQueryString" => uri.query.to_s, "body" => body, "isBase64Encoded" => false, "headers" => headers,
                           "requestContext" => { "http" => { "method" => method } })
      [ response[:statusCode], response[:headers], response[:body] ]
    end
    settings = InboxRemote::Config::Settings.new(endpoint: "https://inbox.example.test", party: party, secret: @secrets[party])
    InboxRemote::Client.new(settings, transport: transport, clock: -> { @time.to_i })
  end
end
