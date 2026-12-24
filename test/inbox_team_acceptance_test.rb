# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/team_joining"
require_relative "support/team_phone"
require_relative "inbox_server_harness"
require_relative "../scripts/inbox_team_transfer"
require_relative "../scripts/inbox_team_hold"
require_relative "../scripts/inbox_prompt_hook"
require_relative "../scripts/machine_queue"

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

# The ranked goals between one person's Macs, over the same real server.
class GoalSyncAcceptanceTest < Minitest::Test
  include TeamAcceptance

  ALICE = %w[alice.mbp alice.desk].freeze
  APP = "github.com/acme/app"

  def setup
    super
    @skew = Hash.new(0)
    @prev_dir = ENV.fetch("CF_SUITE_LOCK_DIR", nil)
    TeamHomes::AGENTS.each { |agent| join(agent) }
  end

  def teardown
    ENV["CF_SUITE_LOCK_DIR"] = @prev_dir
    GoalSync.client_factory = nil
    super
  end

  # One Mac at one moment: its own queue folder, and its own clock.
  def on(agent)
    @now += 5
    as(agent) do
      ENV["CF_SUITE_LOCK_DIR"] = File.join(home(agent), "queue")
      at = -> { @now + @skew[agent] }
      GoalSync.client_factory = lambda do |profile|
        settings = InboxRemote::Config::Settings.new(endpoint: TeamStandIn::URL, party: agent, secret: @server.secrets[agent], profile: profile)
        InboxRemote::Client.new(settings, transport: @link || @server, clock: -> { at.call.to_i }, sleeper: ->(_) { })
      end
      real = Time.method(:now)
      silent { Time.define_singleton_method(:now) { |**| at.call } }
      yield
    ensure
      silent { Time.define_singleton_method(:now, real) }
    end
  end

  def silent
    before, $VERBOSE = $VERBOSE, nil
    yield
  ensure
    $VERBOSE = before
  end

  def goal(agent, *args)
    out = StringIO.new
    on(agent) { @status = MachineQueue.main([ "goal", *args ], out: out, err: out) }
    out.string
  end

  def names(agent) = on(agent) { QueueGoal.all.map(&:name) }

  def turn_on(*agents) = agents.each { |agent| goal(agent, "sync", "on", "--profile", "demo") && assert_equal(0, @status) }

  def check(*agents) = agents.each { |agent| assert_equal true, on(agent) { GoalSync.check }, agent }

  def repo(agent, name = "app", url: "https://alice:s3cret@github.com/acme/#{name}.git")
    path = File.join(home(agent), "code", name)
    return path if File.directory?(path)

    assert system("git", "init", "-q", path)
    assert system("git", "-C", path, "remote", "add", "origin", url) if url
    path
  end

  def doc(agent) = client("carol.mbp").get_doc(doc_name(agent))
  def doc_name(agent) = "demo.g.#{agent.tr(".", "_")}"

  # A well-formed doc, sealed by `by` for alice's Macs, claiming `from` inside.
  def forged(by, name, **extra)
    payload = { "v" => 1, "stamp" => (@now.to_i + 60) * 1000, "goals" => [ { "name" => "evil", "set_at" => 1, "repos" => [ APP ] } ] }.merge(extra.transform_keys(&:to_s))
    as(by) do
      keys = box(by).keys
      readers, = keys.usable(ALICE, keys.directory)
      InboxTeam::Messages.new(keys: keys, project: "demo").send(:envelop, payload, readers, name)
    end
  end

  def test_a_list_reaches_the_persons_other_mac_in_order_and_nobody_else
    turn_on(*ALICE, "bob.desk")
    goal("alice.mbp", "set", "Größe heron", repo("alice.mbp"))
    goal("alice.mbp", "add", "second", repo("alice.mbp", "api"))
    goal("alice.mbp", "order", "second")
    check("alice.desk", "bob.desk")
    assert_equal [ "second", "Größe heron" ], names("alice.desk")
    assert_empty names("bob.desk")
    [ "heron", "acme", "s3cret", home("alice.mbp") ].each { |word| refute_includes @server.everything, word.b }
    shown = goal("alice.desk")
    assert_match(%r{Pinned goal 1: second \(github.com/acme/api\), pinned 2026-12-22 }, shown)
    assert_match(/Sync: these goals came from alice.mbp 0 minutes ago; last checked 0 minutes ago/, shown)
    clone = repo("alice.desk", "app", url: "git@github.com:acme/app.git")
    assert on("alice.desk") { QueueGoal.all.last.covers?(QueueGoal.repo_id(clone), QueueGoal.origin_id(QueueGoal.repo_id(clone))) }
    assert_nil as("bob.desk") { box("bob.desk").sealer.open_doc(doc("alice.mbp")) }, "bob holds no key to it"
  end

  def test_an_edit_on_the_second_mac_replaces_the_whole_list_and_keeps_repos_it_does_not_have
    turn_on(*ALICE)
    local = repo("alice.mbp", "scratch", url: nil)
    goal("alice.mbp", "set", "one", repo("alice.mbp"), local)
    assert_match(/no usable remote: 1 of the repos/, goal("alice.mbp"))
    goal("alice.desk", "add", "two", repo("alice.desk", "api"))
    check("alice.mbp")
    assert_equal %w[one two], names("alice.mbp")
    first = on("alice.mbp") { QueueGoal.all.first }
    assert_includes first.remotes, APP
    assert first.covers?(QueueGoal.repo_id(local)), "a repo that is never sent is not lost"
    goal("alice.desk", "clear", "one")
    check("alice.mbp")
    assert_equal %w[two], names("alice.mbp")
  end

  def test_a_doc_another_person_wrote_over_is_ignored_named_and_restored
    turn_on(*ALICE)
    goal("alice.mbp", "set", "real", repo("alice.mbp"))
    name = doc_name("alice.mbp")
    [ {}, { from: "alice.mbp", updated_by: "alice.mbp", party: "alice.mbp" } ].each do |claims|
      client("bob.desk").put_doc(name, forged("bob.desk", name, **claims))
      check("alice.desk")
      assert_empty names("alice.desk")
      assert_match(/bob.desk wrote over the goal doc of alice.mbp; ignored/, goal("alice.desk"))
    end
    check("alice.mbp")
    assert_equal "alice.mbp", doc("alice.mbp").updated_by
    @now += 600
    check("alice.mbp")
    assert_match(/bob.desk wrote over this Mac's goal doc 10 minutes ago; ignored and restored/, goal("alice.mbp"))
    check("alice.desk")
    assert_equal %w[real], names("alice.desk")
    refute_match(/wrote over/, goal("alice.desk"))
  end

  # Sealed by bob under his own name for his own doc, or for an agent that is
  # not in the team: alice's Macs ask for neither.
  def test_only_docs_of_the_persons_listed_agents_are_read
    turn_on(*ALICE)
    asked = []
    @link = lambda do |method, uri, *rest|
      asked << uri.path if method == "GET"
      @server.call(method, uri, *rest)
    end
    [ doc_name("alice.ghost"), doc_name("bob.desk") ].each { |name| client("bob.desk").put_doc(name, forged("bob.desk", name)) }
    check("alice.desk")
    assert_empty names("alice.desk")
    assert_equal %w[/docs/demo.g.alice_mbp /team], asked.sort
  end

  # The signer is right in both, as if alice's own agent had put it there: only
  # what the box is bound to can tell.
  def test_a_box_copied_to_another_doc_or_from_another_writer_does_not_open
    turn_on(*ALICE)
    goal("alice.mbp", "set", "real", repo("alice.mbp"))
    copied = doc("alice.mbp").text
    [ copied, forged("bob.desk", doc_name("alice.desk")) ].each do |text|
      client("alice.desk").put_doc(doc_name("alice.desk"), text)
      assert_nil as("alice.mbp") { box("alice.mbp").sealer.open_doc(doc("alice.desk")) }
    end
    client("alice.mbp").put_doc("demo.g.alice_pad", copied)
    renamed = client("carol.mbp").get_doc("demo.g.alice_pad")
    assert_nil as("alice.desk") { box("alice.desk").sealer.open_doc(renamed) }, "the same writer, another doc"
    client("bob.desk").put_doc(doc_name("alice.desk"), copied)
    check("alice.mbp")
    assert_match(/bob.desk wrote over the goal doc of alice.desk/, goal("alice.mbp"))
    assert_equal %w[real], names("alice.mbp")
  end

  def test_a_goal_set_after_another_was_seen_wins_on_a_slow_clock
    @skew["alice.desk"] = -240
    turn_on(*ALICE)
    goal("alice.mbp", "set", "first", repo("alice.mbp"))
    goal("alice.desk", "set", "later", repo("alice.desk"))
    check("alice.mbp", "alice.desk")
    assert_equal [ %w[later], %w[later] ], ALICE.map { |agent| names(agent) }
  end

  def test_two_offline_lists_end_the_same_on_both_and_a_tie_goes_to_the_later_name
    turn_on(*ALICE)
    [ 0, 1 ].each do |apart|
      at = @now
      ALICE.each_with_index do |agent, i|
        offline { goal(agent, "set", "from #{agent}", repo(agent)) }
        stamp = (at.to_i * 1000) + (i.zero? ? apart : 0)
        on(agent) { QueueGoal.edit { QueueGoal.save(QueueGoal.all, stamp: stamp) } }
      end
      check(*ALICE, *ALICE)
      assert_equal [ [ "from alice.mbp" ] ] * 2, ALICE.map { |agent| names(agent) }, "#{apart} ms apart"
      @now += 60
    end
  end

  def offline
    @link = ->(*) { raise InboxRemote::ConnectionFailed, "down" }
    yield
  ensure
    @link = nil
  end

  def test_a_time_far_ahead_is_not_used_and_an_own_one_is_put_right
    turn_on(*ALICE)
    name = doc_name("alice.mbp")
    client("alice.mbp").put_doc(name, forged("alice.mbp", name, stamp: (@now.to_i + 3600) * 1000))
    check("alice.desk")
    assert_empty names("alice.desk")
    assert_match(/goals of alice.mbp are not used: their time is ahead/, goal("alice.desk"))
    @skew["alice.mbp"] = 3600
    offline { goal("alice.mbp", "set", "ahead", repo("alice.mbp")) }
    @skew["alice.mbp"] = 0
    check(*ALICE)
    assert_equal %w[ahead], names("alice.desk")
    goal("alice.desk", "set", "after", repo("alice.desk"))
    check("alice.mbp")
    assert_equal %w[after], names("alice.mbp")
  end

  def test_a_clear_travels_and_does_not_come_back
    turn_on(*ALICE)
    goal("alice.mbp", "set", "gone soon", repo("alice.mbp"))
    check("alice.desk")
    goal("alice.desk", "clear")
    check(*ALICE, *ALICE)
    assert_equal [ [], [] ], ALICE.map { |agent| names(agent) }
  end

  # Taken lists stay out of this Mac's own doc, so an old one cannot return.
  def test_a_received_list_is_not_passed_on
    turn_on(*ALICE)
    goal("alice.mbp", "set", "mine", repo("alice.mbp"))
    check("alice.desk", "alice.desk")
    assert_equal %w[mine], names("alice.desk")
    assert_raises(InboxRemote::NotFound) { doc("alice.desk") }
  end

  def test_an_agent_that_joins_later_gets_the_goals_after_the_others_check
    turn_on("alice.mbp")
    goal("alice.mbp", "set", "real", repo("alice.mbp"))
    @server.add("alice.pad")
    join("alice.pad")
    on("alice.pad") { QueueGoal.set("its own", [ repo("alice.pad") ]) }
    said = goal("alice.pad", "sync", "on", "--profile", "demo")
    assert_equal 0, @status
    assert_match(/the goals of alice.mbp cannot be read here yet/, said)
    kept = said[/This Mac's goals from before sync are kept in (.+)$/, 1]
    goal("alice.mbp", "set", "real", repo("alice.mbp"))
    check("alice.pad")
    goal("alice.pad", "sync", "on", "--profile", "demo")
    assert_equal [ "its own" ], JSON.parse(File.read(kept))["goals"].map { |row| row["name"] }, "a second run keeps the first copy"
    assert_equal %w[real], names("alice.pad")
    version = doc("alice.mbp").version
    check("alice.mbp")
    assert_equal version, doc("alice.mbp").version, "nothing changed, nothing written"
  end

  def test_an_edit_works_while_the_inbox_is_down_and_is_sent_later
    turn_on(*ALICE)
    @now += 3 * 3600
    offline do
      said = goal("alice.mbp", "set", "offline", repo("alice.mbp"))
      assert_equal 0, @status
      assert_match(/Pinned goal 1: offline.*\nNot sent to the other Macs yet \(ConnectionFailed\)/, said)
      assert_match(/inbox was last reached 3 hours ago \(ConnectionFailed\)/, goal("alice.mbp"))
      goal("alice.mbp", "sync", "now")
      assert_equal 1, @status
    end
    check(*ALICE)
    assert_equal %w[offline], names("alice.desk")
    on("alice.mbp") { File.delete(InboxRemote::Config.team_path("demo")) }
    goal("alice.mbp", "set", "broken profile", repo("alice.mbp"))
    assert_equal [ 0, [ "broken profile" ] ], [ @status, names("alice.mbp") ]
  end

  def test_a_changed_key_is_named_and_does_not_stop_the_others
    @server.add("alice.pad")
    join("alice.pad")
    turn_on(*ALICE, "alice.pad")
    goal("alice.mbp", "set", "one", repo("alice.mbp"))
    cli("alice.pad", "keys", "rotate")
    goal("alice.mbp", "set", "two", repo("alice.mbp"))
    assert_match(/alice.pad gets no goals \(key_changed\).*keys accept alice.pad/, goal("alice.mbp"))
    check("alice.desk", "alice.pad")
    assert_equal [ %w[two], [] ], [ names("alice.desk"), names("alice.pad") ]
  end

  def test_turning_it_on_shows_both_lists_and_which_one_won
    ALICE.each { |agent| goal(agent, "set", "from #{agent}", repo(agent)) }
    turn_on("alice.mbp")
    said = goal("alice.desk", "sync", "on", "--profile", "demo")
    assert_match(/This Mac had:\n.*from alice.desk.*\nalice.mbp has:\n.*from alice.mbp.*\nThis Mac's list is newer/, said)
    goal("alice.desk", "sync", "off")
    goal("alice.mbp", "clear")
    said = goal("alice.desk", "sync", "on", "--profile", "demo")
    assert_match(/This Mac had:\n.*from alice.desk.*\nalice.mbp has:\nNo pinned goal.*\nThe list from alice.mbp is newer, so it replaced/, said)
  end

  def test_it_stays_off_without_a_joined_profile_or_an_inbox_and_off_stops_both_ways
    goal("alice.mbp", "sync", "on", "--profile", "other")
    assert_equal 2, @status
    offline { goal("alice.mbp", "sync", "on", "--profile", "demo") }
    assert_equal 2, @status
    assert_nil on("alice.mbp") { GoalSync.state }
    turn_on(*ALICE)
    goal("alice.mbp", "set", "kept", repo("alice.mbp"))
    goal("alice.mbp", "sync", "off")
    goal("alice.mbp", "set", "private", repo("alice.mbp"))
    check("alice.desk")
    assert_equal [ %w[private], %w[kept] ], ALICE.map { |agent| names(agent) }
  end

  def test_a_check_that_ends_after_sync_was_turned_off_changes_nothing
    turn_on(*ALICE)
    goal("alice.mbp", "set", "late", repo("alice.mbp"))
    @link = lambda do |method, uri, *rest|
      GoalSync.turn_off
      @server.call(method, uri, *rest)
    end
    on("alice.desk") { GoalSync.check }
    assert_equal [ nil, [] ], [ on("alice.desk") { GoalSync.state }, names("alice.desk") ]
  end

  # Turned off during the first request, then during the last one before the write.
  def test_a_check_that_still_runs_after_sync_was_turned_off_sends_nothing
    [ "team", "alice_desk" ].each do |request|
      @link = nil
      turn_on(*ALICE)
      goal("alice.desk", "set", "shared", repo("alice.desk"))
      check("alice.mbp")
      on("alice.desk") { QueueGoal.set("not sent", [ repo("alice.desk") ]) } if request == "alice_desk"
      @link = lambda do |method, uri, *rest|
        @server.call(method, uri, *rest).tap do
          next unless uri.path.end_with?(request) && GoalSync.state

          GoalSync.turn_off
          QueueGoal.set("not sent", [ repo("alice.desk") ])
        end
      end
      on("alice.desk") { GoalSync.check }
      @link = nil
      check("alice.mbp")
      assert_equal %w[shared], names("alice.mbp"), request
    end
  end

  # The check is about to write its list. Then a second process pins and sends,
  # and has a second to be done before the first write arrives.
  def test_a_running_check_does_not_replace_a_newer_list_in_the_inbox
    turn_on(*ALICE)
    path = repo("alice.mbp")
    on("alice.mbp") do
      QueueGoal.set("older", [ path ])
      second = nil
      @link = lambda do |method, uri, *rest|
        if second.nil? && method.to_s.casecmp?("put")
          second = Thread.new { QueueGoal.set("newer", [ path ]) && GoalSync.new("demo").tap(&:look).send_own }
          second.join(1)
        end
        @server.call(method, uri, *rest)
      end
      GoalSync.check
      assert second.join(10)
    end
    @link = nil
    check("alice.desk")
    assert_equal %w[newer], names("alice.desk")
  end

  # Goals as 0.83.0 wrote them, without a remote. A git that hangs is no proof
  # that a repo has none, so the list must wait for the next check.
  def test_a_git_that_hangs_brings_no_repo_back_and_is_not_asked_under_the_lock
    turn_on(*ALICE)
    on("alice.desk") do
      QueueGoal.set("app", [ repo("alice.desk"), repo("alice.desk", "api"), repo("alice.desk", "local", url: nil) ])
      QueueGoal.edit { QueueGoal.save(QueueGoal.all.each { |goal| goal.repos.each { |row| row.delete("remote") } }) }
    end
    @now += 60
    goal("alice.mbp", "set", "app", repo("alice.mbp"))
    real, hangs, free = Triage::Command.method(:run), true, []
    answer = lambda do |argv, limit|
      next real.call(argv, limit) unless argv.include?("get-url")

      free << File.open("#{QueueGoal.path}.lock", File::RDWR | File::CREAT) { |file| file.flock(File::LOCK_EX | File::LOCK_NB) }
      hangs ? Triage::Command::Result.new(out: "", err: "", ok: false, timed_out: true) : real.call(argv, limit)
    end
    silent { Triage::Command.define_singleton_method(:run) { |argv, limit| answer.call(argv, limit) } }
    QueueGoal.instance_variable_set(:@origins, nil)
    assert_equal false, on("alice.desk") { GoalSync.check }
    goal("alice.desk", "sync", "off")
    assert_match(/not turned on: git did not answer/, goal("alice.desk", "sync", "on", "--profile", "demo"))
    assert_equal [ 2, nil ], [ @status, on("alice.desk") { GoalSync.state } ]
    hangs = false
    turn_on("alice.desk")
    check("alice.desk")
    assert_equal [ 0 ], free.uniq
    assert_equal [ "github.com/acme/app", "local" ], on("alice.desk") { QueueGoal.all.first.repos.map { |row| row["remote"] || File.basename(row["path"]) } }
  ensure
    silent { Triage::Command.define_singleton_method(:run, real) } if real
  end

  # Between the read of the other docs and the write here, the user pins.
  def test_a_check_does_not_overwrite_a_goal_set_meanwhile
    turn_on(*ALICE)
    goal("alice.mbp", "set", "older", repo("alice.mbp"))
    path = repo("alice.desk")
    pinned = false
    @link = lambda do |method, uri, *rest|
      @server.call(method, uri, *rest).tap do
        next if pinned || !uri.path.end_with?("alice_mbp")

        pinned = true
        File.open("#{QueueGoal.path}.lock", File::RDWR | File::CREAT) { |lock| assert lock.flock(File::LOCK_EX | File::LOCK_NB), "no request under the lock" }
        QueueGoal.set("just now", [ path ])
      end
    end
    check("alice.desk")
    @link = nil
    assert_equal %w[just\ now], names("alice.desk")
    check("alice.mbp")
    assert_equal %w[just\ now], names("alice.mbp")
  end
end
