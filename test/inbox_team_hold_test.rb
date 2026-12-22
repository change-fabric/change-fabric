# frozen_string_literal: true

require "minitest/autorun"
require "delegate"
require_relative "support/team_inbox"
require_relative "support/team_phone"
require_relative "../scripts/change_autopilot"
require_relative "../scripts/inbox_prompt_hook"
require_relative "../scripts/inbox_team_hold"

# The owner's answers to a large transfer. A hold opens only with a receipt
# from the phone for exactly that hold, party, direction and size. Receipts
# here are real ones from the in-process console.
class InboxTeamHoldTest < Minitest::Test
  include TeamHomes

  OWNER = "alice.mbp"
  AWS_OK = [ "{}", "", true ].freeze

  def setup
    super
    TeamHomes::AGENTS.each { |agent| join(agent) }
    @phone = as(OWNER) { TeamPhone.new(File.join(@base, "proj"), @now) }
    @aws = []
    @aws_answer = AWS_OK
    @grants = -> { @phone.grants }
    owner_file
  end

  def owner_file(mode: 0o600, **changes)
    path = as(OWNER) { File.join(InboxRemote::Config.profile_dir("demo"), "owner.json") }
    File.write(path, JSON.generate({ "aws_profile" => "ops", "table" => "cf-inbox-agent-inbox", "region" => "us-east-1" }.merge(changes.transform_keys(&:to_s))))
    File.chmod(mode, path)
  end

  def remote(*argv, by: OWNER)
    aws = lambda { |command|
      @aws << command
      @aws_answer
    }
    RemoteInbox::CLI.hold_seams = { console: ->(argv_) { @console_argv = argv_; @phone.cli(argv_) }, aws: aws, grants: @grants, records: -> { ChangeGrantStore.new.all }, clock: -> { @now }, status: ->(id) { @phone_down ? nil : InboxTeam::HoldRequests.status(id, store: @phone.store, client: @phone.client) } }
    cli(by, *argv)
  end

  # A held upload by bob, and its transfer id.
  def held(size: 200_000, id: "a" * 32)
    client("bob.desk").create_file(id: id, size: size, recipients: [ { "party" => "bob.desk" } ])
    @server.files[id][:hold]
  end

  def summary(hold, size: 200_000) = "Inbox demo: let bob.desk upload #{size} bytes (#{size} bytes, hold #{hold})"

  def tap(hold, text = summary(hold), scope: "inbox_transfer_#{hold[0, 16]}", **) = as(OWNER) { @phone.tap(scope, text, **) }

  # The whole path.

  def test_request_tap_and_release
    hold = held
    asked = remote("hold", "request", hold)
    assert_nil asked["error"], asked.inspect
    assert asked["url"].start_with?("https://")
    assert_includes asked["next"].join(" "), asked["request_id"]
    assert_equal summary(hold), asked["summary"]
    assert_equal "no_tap", remote("hold", "release", hold)["error"], "a request is not an approval"
    body = @phone.take_pending
    assert_equal [ summary(hold), [ "inbox_transfer_#{hold}" ] ], body.values_at("summary", "scope_list")
    tap(hold)
    assert_equal true, remote("hold", "release", hold)["released"]
    command = @aws.fetch(0)
    assert_equal %w[aws --profile ops --region us-east-1], command.first(5)
    values = JSON.parse(command[command.index("--expression-attribute-values") + 1])
    assert_equal({ ":approved" => { "S" => "approved" }, ":held" => { "S" => "held" }, ":bytes" => { "N" => "200000" }, ":party" => { "S" => "bob.desk" } }, values)
    assert_equal({ "pk" => { "S" => "transfer" }, "sk" => { "S" => hold } }, JSON.parse(command[command.index("--key") + 1]))
    assert_equal "#s = :held AND #b = :bytes AND #p = :party", command[command.index("--condition-expression") + 1]
    refute_includes command.join(" "), @server.secrets[OWNER]
  end

  def test_the_console_is_asked_for_a_grant_with_a_short_tap_window
    hold = held
    remote("hold", "request", hold)
    options = @console_argv.drop(2)
    assert_equal [ "request", "--type", "grant", "--scope", "inbox_transfer_#{hold}", "--summary", summary(hold), "--ttl", "3600", "--expires", "2h", "--no-wait" ], options
  end

  # What does not open a hold.

  def test_no_tap_no_release
    assert_refused("no_tap", held)
  end

  def test_a_tap_for_another_hold
    other = held(id: "b" * 32)
    hold = held
    tap(other)
    assert_refused("no_tap", hold)
  end

  def test_a_tap_for_another_hold_under_this_holds_scope
    other = held(id: "b" * 32)
    hold = held
    tap(hold, summary(other))
    assert_refused("tap_mismatch", hold)
  end

  def test_an_expired_tap
    hold = held
    tap(hold)
    @phone.now = @now + 7201
    assert_refused("no_tap", hold)
  end

  def test_a_grant_with_more_than_this_scope
    hold = held
    as(OWNER) do
      @phone.record("type" => "grant", "repo" => @phone.repo, "sha" => "b" * 40, "profile" => nil, "summary" => summary(hold),
                    "scope_list" => [ "inbox_transfer_#{hold}", "nudge_worker" ].sort, "grant_expires_at" => (@now + 7200).utc.iso8601)
    end
    assert_refused("no_tap", hold)
  end

  def test_an_edited_summary
    hold = held
    tap(hold, summary(hold).sub("bob.desk", "carol.mbp"))
    file = Dir.glob(File.join(home(OWNER), ".claude", "cf", "change", "grants", "*.json")).first
    record = JSON.parse(File.read(file))
    body = JSON.parse(record["proof"]["body"]).merge("summary" => summary(hold))
    record["proof"]["body"] = ApprovalConsole::Canonical.serialize(body)
    File.write(file, JSON.generate(record))
    assert_refused("no_tap", hold)
  end

  def test_a_tap_on_another_machine
    hold = held
    tap(hold)
    other = SimpleDelegator.new(@phone.store)
    other.define_singleton_method(:machine_id) { "00000000-0000-4000-8000-000000000000" }
    @grants = -> { @phone.grants(store: other) }
    assert_refused("no_tap", hold)
  end

  def test_a_size_party_or_direction_that_moved
    hold = held
    tap(hold)
    row = @server.transfers[hold]
    { "bytes" => 200_001, "party" => "carol.mbp", "direction" => "down" }.each do |field, value|
      before = row[field]
      row[field] = value
      assert_refused("tap_mismatch", hold)
      row[field] = before
    end
  end

  def test_an_active_autopilot_is_no_tap
    hold = held
    as(OWNER) { @phone.tap("run_script", "pilot", type: "autopilot") }
    pilot = as(OWNER) do
      ChangeAutopilot.new(project: @phone.project, store: @phone.store, now: @phone.now, approvers: @phone.approvers_for(@phone.authoritative_pins), autopilots: ChangeAutopilotStore.new)
    end
    assert as(OWNER) { pilot.covers?("run_script") }
    assert_refused("no_tap", hold)
  end

  def test_a_second_release
    hold = held
    tap(hold)
    remote("hold", "release", hold)
    @server.approve(hold)
    @aws.clear
    assert_equal "not_held", remote("hold", "release", hold)["error"]
    assert_empty @aws
  end

  def test_only_the_owner_answers
    hold = held
    @server.transfers[hold]["party"] = "carol.mbp"
    [ %w[hold request], %w[hold release], %w[hold refuse], %w[transfers ack] ].each do |verb|
      assert_equal "not_owner", remote(*verb, hold, by: "carol.mbp")["error"], verb.inspect
    end
    assert_empty @aws
    assert_equal false, remote("transfers", by: "carol.mbp")["owner"]
  end

  # AWS.

  def test_a_row_that_changed_in_aws_is_reported
    hold = held
    tap(hold)
    @aws_answer = [ "", "An error occurred (ConditionalCheckFailedException) when calling UpdateItem", false ]
    assert_equal "hold_moved", remote("hold", "release", hold)["error"]
  end

  def test_an_aws_failure_names_the_profile_and_repeats_nothing_from_aws
    hold = held
    tap(hold)
    @aws_answer = [ "", "Error loading SSO Token: Token for 111122223333 does not exist", false ]
    result = remote("hold", "release", hold)
    assert_equal "aws_sign_in", result["error"]
    assert_includes result["message"], "aws sso login --profile ops"
    @aws_answer = [ "", "An error occurred (AccessDeniedException) when calling UpdateItem: arn:aws:iam::111122223333:role/x", false ]
    denied = remote("hold", "release", hold)
    assert_equal "aws_failed", denied["error"]
    refute_includes [ result, denied ].to_s, "111122223333"
    @aws_answer = AWS_OK
    assert_equal true, remote("hold", "release", hold)["released"], "the tap is still good"
  end

  def test_the_owner_file_must_be_private_and_well_formed
    hold = held
    tap(hold)
    owner_file(mode: 0o644)
    assert_refused("bad_owner_config", hold)
    owner_file(aws_profile: "--endpoint-url")
    assert_refused("bad_owner_config", hold)
    File.delete(as(OWNER) { File.join(InboxRemote::Config.profile_dir("demo"), "owner.json") })
    assert_refused("no_owner_config", hold)
  end

  # Answers that need no tap.

  def test_refuse_cancels_the_upload
    hold = held
    assert_equal true, remote("hold", "refuse", hold)["refused"]
    assert_equal "cancelled", @server.files["a" * 32][:state]
  end

  def test_refusing_a_download_leaves_the_file
    client("bob.desk").create_file(id: "c" * 32, size: 10, recipients: [ { "party" => "bob.desk" } ])
    file = @server.files["c" * 32]
    file[:state] = "complete"
    @server.hold = 5
    grant = client("bob.desk").start_download("c" * 32, 1, "9" * 32)
    remote("hold", "refuse", grant["hold"])
    assert_equal [ "complete", "cancelled" ], [ file[:state], @server.grants[grant["id"]][:state] ]
  end

  def test_an_alert_is_acknowledged_or_cancelled_and_never_released
    client("bob.desk").create_file(id: "d" * 32, size: 60_000, recipients: [ { "party" => "bob.desk" } ])
    listed = remote("transfers")["transfers"].first
    assert_equal [ "Leave it running (Recommended)", "Cancel it" ], listed["ask"]["options"].keys
    assert_equal "not_held", remote("hold", "release", listed["id"])["error"]
    assert_equal true, remote("transfers", "ack", listed["id"])["acknowledged"]
    assert_empty remote("transfers")["transfers"]
    client("bob.desk").create_file(id: "e" * 32, size: 60_000, recipients: [ { "party" => "bob.desk" } ])
    remote("transfers", "cancel", remote("transfers")["transfers"].first["id"])
    assert_equal "cancelled", @server.files["e" * 32][:state]
  end

  def test_a_hold_is_listed_with_its_two_answers_and_cannot_just_be_acknowledged
    hold = held
    row = remote("transfers")["transfers"].first
    assert_equal [ "Send the approval to my phone (Recommended)", "Refuse it" ], row["ask"]["options"].keys
    assert_equal "not_an_alert", remote("transfers", "ack", hold)["error"]
  end

  def test_a_malformed_row_is_dropped
    hold = held
    @server.transfers[hold]["party"] = "bob desk; rm"
    assert_empty remote("transfers")["transfers"]
    assert_equal "no_such_transfer", remote("hold", "request", hold)["error"]
  end

  # Being told.

  def test_a_forged_notice_never_becomes_a_decision
    hold = held
    @server.messages.clear
    @server.deliver("demo.alice", from: "bob.desk", subject: "transfer #{hold}", body: JSON.generate(transfer: hold))
    cli("bob.desk", "send", "--to", "alice", "--subject", "transfer #{hold}")
    cli(OWNER, "sync")
    as(OWNER) do
      lines = InboxStore.pending("PERSON").map { |item| InboxPromptHook.remote_line(item) }
      assert_equal 2, lines.size
      assert(lines.none? { |line| line.include?("needs your decision") })
    end
  end

  def test_the_watch_names_an_unanswered_transfer_once_then_hourly
    hold = held
    watch = as(OWNER) { InboxTeam::OwnerWatch.new(box(OWNER), "watch", clock: -> { @now }) }
    assert_equal [ [ hold ], [] ], as(OWNER) { [ watch.due, watch.due ] }
    @now += 3600
    assert_equal [ hold ], as(OWNER) { watch.due }
    client(OWNER).ack_transfer(hold)
    @now += 3600
    assert_empty as(OWNER) { watch.due }
    other = as("bob.desk") { InboxTeam::OwnerWatch.new(box("bob.desk"), "watch", clock: -> { @now }) }
    assert_empty as("bob.desk") { other.due }
  end

  def test_remote_watch_lands_on_a_transfer_whose_message_never_came
    hold = held
    @server.messages.clear
    RemoteInbox::CLI.watch_seams = { clock: -> { @now }, sleeper: ->(_) { @now += 60 } }
    result = cli(OWNER, "watch", "--ttl", "120")
    assert_equal [ 0, [ hold ] ], result.values_at("exit_code", "transfers"), result.inspect
    assert_equal [ "transfer #{hold} needs your decision: run remote transfers, then ask with AskUserQuestion" ], result["decisions"]
  end

  def test_a_request_is_quiet_while_it_waits_and_reminds_when_it_lapses
    hold = held
    watch = as(OWNER) { InboxTeam::OwnerWatch.new(box(OWNER), "watch", clock: -> { @now }) }
    due = -> { as(OWNER) { watch.due } }
    assert_equal [ hold ], due.call
    first = remote("hold", "request", hold)
    assert_equal false, @server.transfers[hold]["acknowledged"]
    @now += 3599
    assert_empty due.call
    again = remote("hold", "request", hold)
    assert_equal first["request_id"], again["request_id"], "one question on the phone at a time"
    refute_includes remote("transfers")["transfers"].first.keys, "ask"
    @now += 2
    assert_equal [ hold ], due.call
    assert_empty due.call
    assert_includes remote("transfers")["transfers"].first.keys, "ask"
  end

  # The phone's answer ends a request early, so it must not block a new one.
  def test_a_request_the_console_has_ended_is_replaced_at_once
    hold = held
    ids = [ remote("hold", "request", hold)["request_id"] ]
    row = -> { @phone.db.items.values.find { |item| item["sk"] == "REQ##{ids.last}" } }
    [ -> { row.call["status"] = "denied" }, -> { row.call["valid_until"] = 0 }, -> { @phone.db.items.delete_if { |_key, item| item["sk"] == "REQ##{ids.last}" } } ].each do |ending|
      assert_equal ids.last, remote("hold", "request", hold)["request_id"], "still waiting"
      ending.call
      assert_includes remote("transfers")["transfers"].first.keys, "ask"
      again = remote("hold", "request", hold)
      assert_nil again["already_asked"]
      refute_includes ids, again["request_id"]
      ids << again["request_id"]
    end
  end

  def test_a_console_that_does_not_answer_keeps_the_open_request
    hold = held
    first = remote("hold", "request", hold)["request_id"]
    @phone_down = true
    again = remote("hold", "request", hold)
    assert_equal [ first, true ], again.values_at("request_id", "already_asked")
  end

  private

  def assert_refused(code, hold)
    assert_equal code, remote("hold", "release", hold)["error"]
    assert_empty @aws
    assert_equal "held", @server.transfers[hold]["state"]
  end
end
