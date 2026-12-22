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
    @other = as(OWNER) { SecondPhone.new(@phone) }
    @aws = []
    @aws_answer = AWS_OK
    @grants = ->(approvers) { @phone.grants(approvers) }
    @approvers = -> { @phone.policy.policy.approvers }
    owner_file
  end

  def owner_file(mode: 0o600, **changes)
    path = as(OWNER) { File.join(InboxRemote::Config.profile_dir("demo"), "owner.json") }
    File.write(path, JSON.generate({ "aws_profile" => "ops", "table" => "cf-inbox-agent-inbox", "region" => "us-east-1", "console" => PhoneConsole::HOST }.merge(changes.transform_keys(&:to_s)).compact))
    File.chmod(mode, path)
  end

  def remote(*argv, by: OWNER)
    aws = lambda { |command|
      @aws << command
      @aws_answer
    }
    RemoteInbox::CLI.hold_seams = { console: ->(argv_) { @console_argv = argv_; @phone.cli(argv_) }, aws: aws, grants: @grants, approvers: @approvers, records: -> { ChangeGrantStore.new.all }, clock: -> { @now }, status: ->(id) { @phone_down ? nil : InboxTeam::HoldRequests.status(id, store: @phone.store, client: @phone.client) } }
    cli(by, *argv)
  end

  # A held upload by bob, and its transfer id.
  def held(size: 200_000, id: "a" * 32)
    client("bob.desk").create_file(id: id, size: size, recipients: [ { "party" => "bob.desk" } ])
    @server.files[id][:hold]
  end

  def summary(hold, size: 200_000) = "Inbox demo: let bob.desk upload #{size} bytes (#{size} bytes, hold #{hold})"

  # A real tap, on the owner's phone unless `on` names the other one.
  def tap(hold, text = summary(hold), scope: "inbox_transfer_#{hold[0, 16]}", on: @phone, **)
    on.now = [ @phone.now, @other.now ].max
    as(OWNER) { on.tap(scope, text, **) }
  end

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
    assert_equal [ "request", "--type", "grant", "--scope", "inbox_transfer_#{hold}", "--summary", summary(hold), "--ttl", "3600", "--expires", "2h", "--approver", "default", "--no-wait" ], options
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
    @grants = ->(approvers) { @phone.grants(approvers, store: other) }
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

  # Who may tap. The owner pays, so only a tap on the owner's own console opens
  # a hold. Approver ids are unique within one repo only, and the command runs
  # in whatever repo the owner's session is in, so ids decide nothing.

  def entry(id, phone) = phone.authoritative_pins.merge("id" => id)

  def assert_not_asked(code, hold)
    @console_argv = nil
    result = remote("hold", "request", hold)
    assert_equal code, result["error"], result.inspect
    assert_nil @console_argv, "refused before the owner spends a tap"
    result
  end

  # What the repo at hand lists => [ the owner's tap, another person's tap ].
  def repos
    own, other = @phone, @other
    { "both" => [ -> { own.list(entry("alice", own), entry("bob", other)) }, "released", "wrong_approver" ],
      "both, ids swapped" => [ -> { own.list(entry("bob", own), entry("alice", other)) }, "released", "wrong_approver" ],
      "only the owner" => [ -> { own.list(entry("alice", own)) }, "released", "no_tap" ],
      "only the owner, under another id" => [ -> { own.list(entry("zed", own)) }, "released", "no_tap" ],
      "only another" => [ -> { own.list(entry("bob", other)) }, "console_not_listed", "console_not_listed" ],
      "another under the owner's id" => [ -> { own.list(entry("alice", other)) }, "console_not_listed", "console_not_listed" ],
      "legacy pins for the owner" => [ -> { own.list }, "released", "no_tap" ],
      "legacy pins for another" => [ -> { own.list(pins: other.authoritative_pins) }, "console_not_listed", "console_not_listed" ],
      "the owner's host with another key" => [ -> { own.list(entry("alice", own).merge("receipt_key_fingerprint" => entry("bob", other)["receipt_key_fingerprint"])) }, "no_tap", "no_tap" ] }
  end

  def test_only_the_owners_console_opens_a_hold_whatever_the_repo_lists
    repos.each_with_index do |(name, (list, own, other)), index|
      { @phone => own, @other => other }.each_with_index do |(phone, want), turn|
        hold = held(id: format("%032x", (index * 2) + turn + 1))
        @phone.list(entry("alice", @phone), entry("bob", @other))
        tap(hold, on: phone)
        list.call
        @aws.clear
        result = remote("hold", "release", hold)
        assert_equal want, result["error"] || (result["released"] && "released"), "#{name}, tap on #{phone.host}"
        assert_equal want == "released" ? 1 : 0, @aws.size, name
      end
    end
  end

  # The sidecar beside a request says which console it went to. It only picks a
  # pin; the signature decides.
  def test_an_edited_sidecar_does_not_turn_anothers_tap_into_the_owners
    hold = held
    @phone.list(entry("alice", @phone), entry("bob", @other))
    tap(hold, on: @other)
    sidecars = Dir.glob(File.join(home(OWNER), "**", "*"), File::FNM_DOTMATCH).select { |path| File.file?(path) && File.binread(path).strip == @other.host.b }
    refute_empty sidecars
    sidecars.each { |path| File.write(path, @phone.host) }
    assert_refused("no_tap", hold)
    sidecars.each { |path| File.delete(path) }
    assert_refused("wrong_approver", hold)
  end

  def test_the_request_goes_to_the_owners_console_whatever_the_repo_lists
    repos.each_with_index do |(name, (list, own, _other)), index|
      hold = held(id: format("%032x", index + 1))
      list.call
      next assert_not_asked("console_not_listed", hold) if own == "console_not_listed"

      asked = remote("hold", "request", hold)
      assert_equal @phone.host, URI(asked["url"].to_s).host, "#{name}: #{asked}"
      @phone.take_pending
      assert_empty @other.db.items.values.select { |item| item["sk"].to_s.start_with?("REQ#") }, name
    end
  end

  # The console command reads the policy again, so its answer is checked too.
  def test_a_request_that_went_to_another_console_is_refused
    hold = held
    phone = @phone
    @phone.define_singleton_method(:cli) { |argv|
      phone.list(entry_for_race)
      super(argv)
    }
    @phone.define_singleton_method(:entry_for_race) { peer.authoritative_pins.merge("id" => "alice") }
    @phone.list(entry("alice", @phone))
    result = remote("hold", "request", hold)
    assert_equal "wrong_console", result["error"], result.inspect
    assert_empty as(OWNER) { InboxTeam::HoldRequests.new(box(OWNER), clock: -> { @now }).open(hold).to_a }
  end

  def test_the_refusals_say_what_to_do
    hold = held
    @phone.list(entry("alice", @phone), entry("bob", @other))
    tap(hold, on: @other)
    assert_match(/approved by bob \(#{Regexp.escape(@other.host)}\).*#{Regexp.escape(@phone.host)}/, remote("hold", "release", hold)["message"])
    @phone.list(entry("bob", @other))
    assert_includes assert_not_asked("console_not_listed", hold)["message"], "this repo does not list the owner's console; run it from one that does"
  end

  def test_the_owner_file_must_name_a_console
    hold = held
    tap(hold)
    [ nil, "", "alice", "https://#{@phone.host}/", @phone.host.upcase, "#{@phone.host}\n", "#{@phone.host} ", 7, [ @phone.host ], { "a" => @phone.host } ].each do |value|
      owner_file(console: value)
      result = assert_not_asked("bad_owner_config", hold)
      assert_match(/`console`.*approval_console\.rb status/, result["message"])
      assert_equal 1, result["message"].lines.size
      assert_refused("bad_owner_config", hold)
    end
    owner_file(console: nil, approver: "alice")
    assert_refused("bad_owner_config", hold)
  end

  def test_a_policy_that_cannot_be_read
    hold = held
    tap(hold)
    @approvers = -> { [] }
    assert_not_asked("no_approvers", hold)
    assert_refused("no_approvers", hold)
    assert_equal [], InboxTeam::Holds.listed_approvers(@phone.project), "no origin to read a policy from"
  end

  def test_a_request_needs_a_usable_owner_file
    hold = held
    owner_file(mode: 0o644)
    assert_not_asked("bad_owner_config", hold)
  end

  def test_release_uses_the_policy_of_that_moment
    hold = held
    @phone.list(entry("alice", @phone))
    remote("hold", "request", hold)
    @phone.take_pending
    tap(hold)
    @phone.list(entry("alice", @other))
    assert_refused("console_not_listed", hold)
    @phone.list(entry("bob", @other), entry("zed", @phone))
    assert_equal true, remote("hold", "release", hold)["released"]
  end

  def test_the_policy_is_read_once_per_release
    hold = held
    tap(hold)
    reads = 0
    listed = @approvers
    @approvers = -> { reads += 1; listed.call }
    assert_equal true, remote("hold", "release", hold)["released"]
    assert_equal 1, reads
  end

  # An open request went to another console, so it is not reused.
  def test_a_changed_console_gets_a_new_request
    hold = held
    @phone.list(entry("alice", @phone), entry("bob", @other))
    first = remote("hold", "request", hold)["request_id"]
    assert_equal first, remote("hold", "request", hold)["request_id"]
    owner_file(console: @other.host)
    second = remote("hold", "request", hold)
    assert_nil second["already_asked"]
    assert_equal @other.host, URI(second["url"]).host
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
    cli("bob.desk", "send", "--to", "alice", "--subject", "transfer #{hold}", "--no-body")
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

  # Only a 404 means the console no longer knows the request.
  def test_only_a_missing_request_is_gone
    status = lambda do |answer|
      transport = ->(*) { answer.is_a?(Integer) ? [ answer, "{}" ] : raise(answer) }
      as(OWNER) { InboxTeam::HoldRequests.status("r" * 36, store: @phone.store, client: ApprovalConsole::Client.for(@phone.store, transport: transport)) }
    end
    assert_equal "gone", status.call(404)
    [ 400, 401, 403, 409, 410, 429, 500, 503, Net::HTTPBadResponse, Net::ProtocolError, Timeout::Error ].each { |answer| assert_nil status.call(answer), answer.to_s }
  end

  def owner_watch(checks, answers)
    status = lambda { |id|
      checks << id
      answers[id]
    }
    as(OWNER) { InboxTeam::OwnerWatch.new(box(OWNER), "watch", clock: -> { @now }, status: status) }
  end

  def test_the_watch_reminds_soon_after_a_denial
    hold = held
    checks, answers = [], Hash.new("pending")
    watch = owner_watch(checks, answers)
    assert_equal [ hold ], as(OWNER) { watch.due }
    id = remote("hold", "request", hold)["request_id"]
    assert_empty as(OWNER) { watch.due }
    assert_empty checks, "just asked"
    @now += 300
    assert_empty as(OWNER) { watch.due }
    answers[id] = "denied"
    @now += 299
    assert_empty as(OWNER) { watch.due }
    assert_equal [ id ], checks
    @now += 1
    assert_equal [ [ hold ], [] ], as(OWNER) { [ watch.due, watch.due ] }
    assert_equal [ id, id ], checks
  end

  def test_a_silent_console_costs_the_watch_one_check_in_five_minutes
    holds = %w[a b].map { |letter| held(id: letter * 32) }
    ids = holds.map { |hold| remote("hold", "request", hold)["request_id"].tap { @phone.take_pending } }
    checks = []
    @now += 300
    30.times do
      assert_empty as(OWNER) { owner_watch(checks, {}).due }, "unknown is not an answer"
      @now += 60
    end
    assert_equal 6, checks.size, "also across restarts of the watch"
    assert_equal ids.sort, checks.uniq.sort, "and each request gets its turn"
  end

  def test_the_list_stops_asking_a_console_that_does_not_answer
    3.times { |n| remote("hold", "request", held(id: n.to_s * 32)) && @phone.take_pending }
    checks = 0
    RemoteInbox::CLI.hold_seams = { clock: -> { @now }, status: ->(_) { checks += 1; nil } }
    rows = cli(OWNER, "transfers")["transfers"]
    assert_equal [ 3, 1 ], [ rows.count { |row| row.key?("approval_requested") }, checks ]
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
