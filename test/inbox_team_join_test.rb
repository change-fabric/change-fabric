# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require_relative "support/team_joining"
require_relative "../scripts/inbox_remote_onboard"

# Joining, checking fingerprints both ways, rotating, and leaving.
class InboxTeamJoinTest < Minitest::Test
  include TeamHomes
  include TeamJoining

  def stored(agent) = Dir.glob(File.join(home(agent), "**", "*"), File::FNM_DOTMATCH).select { |path| File.file?(path) }

  def test_without_a_terminal_it_refuses_and_reads_nothing
    assert_equal 2, run_join("alice.mbp", @server.secrets["alice.mbp"], tty: false)
    assert_empty stored("alice.mbp")
    assert_empty @server.requests
  end

  def test_a_terminal_that_cannot_hide_input_is_refused
    plain = Object.new
    def plain.tty? = true
    err = StringIO.new
    code = InboxTeamJoin.new(stdin: plain, stdout: StringIO.new, stderr: err)
                        .run([ "--profile", "demo", "--project", "demo", "--party", "alice.mbp", "--endpoint", TeamStandIn::URL, "--trusted", "none" ])
    assert_equal 2, code
  end

  def test_the_first_agent_joins_and_can_sync
    assert_equal 0, run_join("alice.mbp", @server.secrets["alice.mbp"]), said
    fingerprint = as("alice.mbp") { box("alice.mbp").keys.fingerprint }
    assert_includes @out.string, "alice.mbp #{fingerprint}"
    assert_equal @server.keys["alice.mbp"], as("alice.mbp") { Base64.strict_encode64(box("alice.mbp").keys.public_raw) }
    assert_nil cli("alice.mbp", "sync")["error"]
    assert_equal %w[alice bob carol], InboxRoster.trusted_parties(root("alice.mbp")).sort
    secret = stored("alice.mbp").find { |path| path.end_with?(".inbox-secret-alice.mbp") }
    assert_equal "600", format("%o", File.stat(secret).mode & 0o777)
  end

  def test_the_secret_is_never_printed
    [ @server.secrets["alice.mbp"], "short-secret-value", "f" * 64 ].each do |secret|
      run_join("alice.mbp", secret)
      refute_includes said, secret
    end
  end

  def test_there_is_no_option_for_the_secret
    assert_equal 1, run_join("alice.mbp", secret: "x" * 40)
    refute_includes said, "x" * 40
  end

  def test_a_short_secret_stores_nothing
    assert_equal 3, run_join("alice.mbp", "too-short")
    assert_empty stored("alice.mbp")
  end

  def test_a_secret_the_inbox_refuses_stores_nothing
    assert_equal 3, run_join("alice.mbp", "f" * 64)
    assert_empty stored("alice.mbp")
  end

  def test_an_inbox_that_answers_as_someone_else_stores_nothing
    @server.fault("GET", %r{\A/whoami\z}, [ 200, { party: "bob.desk" } ])
    assert_equal 3, run_join("alice.mbp", @server.secrets["alice.mbp"])
    assert_includes said, "bob.desk"
    assert_empty stored("alice.mbp")
  end

  def test_the_wrong_project_or_a_server_without_team_routes_stores_nothing
    assert_equal 3, run_join("alice.mbp", @server.secrets["alice.mbp"], project: "other")
    @server.fault("GET", %r{\A/team\z}, [ 404, { error: "not_found" } ])
    assert_equal 3, run_join("alice.mbp", @server.secrets["alice.mbp"])
    assert_includes said, "needs_redeploy"
    assert_empty stored("alice.mbp")
  end

  def test_bad_names_are_refused_before_the_prompt
    [ { party: "alice" }, { party: "Alice.mbp" }, { party: "inbox-system.x" }, { party: "all.x" }, { project: "p" * 33 }, { endpoint: "http://inbox.example.test" },
      { endpoint: "https://user:pw@inbox.example.test" }, { profile: "../x" }, { trusted: "bob;rm" } ].each do |change|
      assert_equal 1, run_join("alice.mbp", @server.secrets["alice.mbp"], **change), change.inspect
    end
    assert_empty @server.requests
  end

  # Fingerprints.

  def test_matching_lines_verify_every_key_in_them
    join("bob.desk")
    assert_equal 0, run_join("alice.mbp", @server.secrets["alice.mbp"], *lines_from("bob.desk"), ""), said
    assert_equal "verified", as("alice.mbp") { box("alice.mbp").keys.pins["bob.desk"]["status"] }
  end

  def test_a_line_that_differs_stops_with_nothing_stored
    join("bob.desk")
    lines = lines_from("bob.desk")
    @server.keys["bob.desk"] = Base64.strict_encode64(InboxTeam::Crypto.public_raw(InboxTeam::Crypto.generate))
    assert_equal 3, run_join("alice.mbp", @server.secrets["alice.mbp"], *lines, "")
    assert_includes said, "fingerprint_mismatch"
    assert_empty stored("alice.mbp").reject { |path| path.end_with?(".lock") }
    assert_nil @server.keys["alice.mbp"]
  end

  def test_no_lines_while_others_have_keys_is_refused
    join("bob.desk")
    assert_equal 3, run_join("alice.mbp", @server.secrets["alice.mbp"], "")
    assert_nil @server.keys["alice.mbp"]
  end

  def test_the_owner_accepts_the_printed_line
    join("alice.mbp")
    run_join("bob.desk", @server.secrets["bob.desk"], *lines_from("alice.mbp"), "")
    party, fingerprint = @out.string[/^bob\.desk \h{4}-.*$/].split
    assert_equal "verified", cli("alice.mbp", "keys", "accept", party, fingerprint)["status"]
  end

  # Running it again.

  def test_a_second_run_keeps_the_secret_and_the_key
    run_join("alice.mbp", @server.secrets["alice.mbp"])
    key = @server.keys["alice.mbp"]
    assert_equal 0, run_join("alice.mbp", ""), said
    assert_equal key, @server.keys["alice.mbp"]
    assert_equal @server.secrets["alice.mbp"], as("alice.mbp") { InboxRemote::Config.load("demo").secret }
  end

  def test_another_agents_profile_or_root_is_never_replaced
    run_join("alice.mbp", @server.secrets["alice.mbp"])
    before = as("alice.mbp") { File.read(InboxRemote::Config.party_path("demo")) }
    options = { profile: "demo", project: "demo", party: "bob.desk", endpoint: TeamStandIn::URL, trusted: "none" }
    err = StringIO.new
    code = as("alice.mbp") do
      InboxTeamJoin.new(stdin: Terminal.new(@server.secrets["bob.desk"]), stdout: StringIO.new, stderr: err, home: home("alice.mbp"), root: root("alice.mbp"))
                   .run(options.flat_map { |name, value| [ "--#{name}", value ] })
    end
    assert_equal 3, code
    assert_equal before, as("alice.mbp") { File.read(InboxRemote::Config.party_path("demo")) }
  end

  def test_a_roster_that_belongs_to_another_project_is_left_alone
    FileUtils.mkdir_p(root("alice.mbp"))
    path = File.join(root("alice.mbp"), "roster.json")
    File.write(path, JSON.generate("roles" => %w[QA], "remote_project" => "elsewhere"))
    assert_equal 3, run_join("alice.mbp", @server.secrets["alice.mbp"])
    assert_equal({ "roles" => %w[QA], "remote_project" => "elsewhere" }, JSON.parse(File.read(path)))
  end

  # Rotation.

  def test_a_failed_publish_keeps_the_old_key_and_a_second_try_finishes
    join("alice.mbp")
    before = as("alice.mbp") { box("alice.mbp").keys.fingerprint }
    @server.fault("PUT", %r{\A/keys\z}, [ 500, { error: "internal" } ])
    assert_equal "remote_server_error", cli("alice.mbp", "keys", "rotate")["error"]
    assert_equal before, as("alice.mbp") { box("alice.mbp").keys.fingerprint }
    after = cli("alice.mbp", "keys", "rotate")["fingerprint"]
    refute_equal before, after
    assert_equal after, as("alice.mbp") { box("alice.mbp").keys.fingerprint }
  end

  # The operator's side.

  ONBOARD = { prefix: "cf-inbox", function: "cf-inbox-agent-inbox", profile: "ops", inbox_profile: "demo" }.freeze

  def onboard(party, **more)
    as("alice.mbp") { InboxRemoteOnboard.onboard(party: party, endpoint: TeamStandIn::URL, notify: "alice/demo.OPS", home: home("alice.mbp"), **ONBOARD, **more) }
  end

  def test_team_onboarding_names_the_join_command_and_never_a_secret
    result = onboard("bob.desk")
    text = result["steps"].join("\n")
    join = text[/inbox_team_join\.rb (--profile .*?) \(/, 1]
    assert_equal "--profile demo --project demo --party bob.desk --endpoint #{TeamStandIn::URL} --trusted alice", join
    assert_includes text, "keys accept bob.desk"
    assert_includes text, "Never paste the secret in chat"
    refute_match(/\h{64}/, text)
  end

  def test_onboarding_refuses_reserved_names_and_a_bare_known_person
    %w[inbox-system all everyone All.x].each { |name| assert_raises(ArgumentError, name) { onboard(name) } }
    join("alice.mbp")
    cli("alice.mbp", "keys", "show", "--team")
    join("bob.desk")
    cli("alice.mbp", "keys", "show", "--team")
    error = assert_raises(ArgumentError) { onboard("bob") }
    assert_includes error.message, "bob.desk"
  end

  def test_the_revoke_script_is_valid_and_checks_the_team
    result = as("alice.mbp") { InboxRemoteOnboard.revoke(party: "bob.desk", home: home("alice.mbp"), **ONBOARD) }
    script = File.read(result["queued_script"])
    _out, err, status = Open3.capture3("bash", "-n", result["queued_script"])
    assert status.success?, err
    assert_includes script, "put-secret-value --secret-id cf-inbox/agent-inbox/secret/bob.desk --secret-string revoked"
    assert_includes script, "remote team --absent bob.desk --profile demo"
    assert_operator "revoked".bytesize, :<, InboxRemote::MIN_SECRET_BYTES
    assert_equal "700", format("%o", File.stat(result["queued_script"]).mode & 0o777)
  end

  def test_the_revoke_script_fails_while_the_party_is_still_listed
    result = as("alice.mbp") { InboxRemoteOnboard.revoke(party: "bob.desk", home: home("alice.mbp"), **ONBOARD) }
    bin = File.join(@base, "bin")
    FileUtils.mkdir_p(bin)
    { "aws" => "exit 0", "sleep" => "exit 0", "ruby" => "exit ${FAKE_TEAM_EXIT}" }.each do |name, line|
      File.write(File.join(bin, name), "#!/bin/sh\n#{line}\n")
      File.chmod(0o755, File.join(bin, name))
    end
    run = ->(code) { Open3.capture3({ "PATH" => "#{bin}:/usr/bin:/bin", "HOME" => @base, "FAKE_TEAM_EXIT" => code }, "bash", result["queued_script"]) }
    assert run.call("0").last.success?
    _out, err, status = run.call("1")
    assert_equal 1, status.exitstatus
    assert_includes err, "NOT confirmed revoked"
  end

  def test_revoke_checks_its_inputs
    [ { party: "bob;x" }, { party: "bob.desk", function: "a b" }, { party: "bob.desk", profile: "x y" } ].each do |bad|
      assert_raises(ArgumentError) { InboxRemoteOnboard.revoke(home: @base, **ONBOARD.merge(bad)) }
    end
  end

  # Which connection is used when none is named.

  def test_join_makes_the_team_profile_the_default
    assert_equal 0, run_join("alice.mbp", @server.secrets["alice.mbp"], profile: "work"), said
    assert_equal "work", InboxRoster.remote_profile(root("alice.mbp"))
  end

  def test_join_refuses_when_another_connection_is_already_the_default
    path = File.join(root("alice.mbp"), "roster.json")
    FileUtils.mkdir_p(File.dirname(path))
    [ { "roles" => [], "remote_profile" => "other" }, { "roles" => %w[QA], "remote_project" => "demo" } ].each do |roster|
      File.write(path, JSON.generate(roster))
      assert_equal 3, run_join("alice.mbp", @server.secrets["alice.mbp"]), roster.inspect
      assert_includes said, "remote_profile"
      assert_equal roster, JSON.parse(File.read(path))
    end
    File.write(path, JSON.generate("roles" => %w[QA], "remote_project" => "demo", "remote_profile" => "demo"))
    assert_equal 0, run_join("alice.mbp", @server.secrets["alice.mbp"]), said
    assert_includes InboxRoster.roles(root("alice.mbp")), "QA"
  end

  # Another repo of the same Mac.

  def add(name, *argv, profile: "demo", agent: "alice.mbp")
    cwd = File.join(home(agent), "code", name)
    FileUtils.mkdir_p(cwd)
    before = Dir.pwd
    as(agent) do
      ENV["INBOX_ROOT"] = nil
      Dir.chdir(cwd)
      RemoteInbox::CLI.client_factory = ->(_name) { flunk("project add uses no connection") }
      out = StringIO.new
      InboxStore::CLI.run([ "remote", "project", "add", *argv, *([ "--profile", profile ] if profile) ], out: out)
      JSON.parse(out.string)
    ensure
      Dir.chdir(before)
    end
  end

  def roster_of(result) = JSON.parse(File.read(File.join(result["root"], "roster.json")))

  def test_project_add_needs_no_terminal_secret_or_network
    run_join("alice.mbp", @server.secrets["alice.mbp"])
    FileUtils.rm(stored("alice.mbp").find { |path| path.end_with?(".inbox-secret-alice.mbp") })
    count = @server.requests.size
    result = add("app", "--label", "app", "--trusted", "bob")
    assert_equal [ true, "app", %w[bob alice], "--trusted" ], result.values_at("added", "label", "trusted_parties", "trusted_from"), result.inspect
    assert_equal count, @server.requests.size
    joined = JSON.parse(File.read(File.join(root("alice.mbp"), "roster.json")))
    assert_equal joined.except("trusted_parties"), roster_of(result).except("trusted_parties", "remote_label")
    assert(%w[inbox/PERSON inbox/AGENT inbox/EVERYONE done LEDGER.md].all? { |path| File.exist?(File.join(result["root"], path)) })
  end

  def test_project_add_copies_trust_from_the_folder_that_synced_last
    run_join("alice.mbp", @server.secrets["alice.mbp"], trusted: "carol")
    none = add("early")
    assert_equal %w[alice], none["trusted_parties"]
    assert_includes none["trusted_from"], "--trusted"
    cli("alice.mbp", "sync")
    result = add("app")
    assert_equal [ %w[carol alice], root("alice.mbp") ], result.values_at("trusted_parties", "trusted_from")
  end

  def test_a_second_project_add_changes_nothing
    run_join("alice.mbp", @server.secrets["alice.mbp"])
    first = add("app", "--label", "app", "--trusted", "bob")
    cli("alice.mbp", "sync")
    before = roster_of(first)
    again = add("app")
    assert_equal [ true, "app" ], again.values_at("added", "label")
    assert_equal before, roster_of(again)
  end

  def test_project_add_refuses_what_it_must_and_writes_nothing
    assert_equal "not_a_team_profile", add("app").then { |row| assert_includes row["message"], "inbox_team_join.rb"; row["error"] }
    run_join("alice.mbp", @server.secrets["alice.mbp"])
    assert_equal "not_a_team_profile", add("app", profile: nil)["error"]
    %w[all ../x a/b].each { |label| assert_equal "bad_project", add("app", "--label", label)["error"], label }
    assert_equal "bad_party", add("app", "--trusted", "bob;rm")["error"]
    root = as("alice.mbp") { InboxPaths.default_root(File.join(home("alice.mbp"), "code", "app"), home: home("alice.mbp")) }
    refute File.exist?(root)
    FileUtils.mkdir_p(root)
    { "elsewhere" => { "roles" => %w[QA], "remote_project" => "elsewhere" }, "for something else" => { "roles" => %w[PERSON] },
      "belongs to bob.desk" => { "roles" => %w[AGENT], "wire_roles" => { "AGENT" => "bob.desk" } },
      "by default" => { "roles" => [], "remote_profile" => "other" } }.each do |why, roster|
      File.write(File.join(root, "roster.json"), JSON.generate(roster))
      result = add("app")
      assert_equal "folder_refused", result["error"], why
      assert_includes result["message"], why
      assert_equal roster, JSON.parse(File.read(File.join(root, "roster.json")))
    end
  end
end
