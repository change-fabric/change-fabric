# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"
require "securerandom"
require_relative "../scripts/inbox_store"
require_relative "../scripts/inbox_remote_sync"
require_relative "../scripts/inbox_remote/server"
require_relative "../scripts/inbox_remote/memory_dynamo"

# Two remote inboxes held in parallel on one machine, one profile each, each
# served by its own in-process handler over an in-memory store. No network;
# HOME and the inbox root are temp dirs.
class InboxRemoteProfilesTest < Minitest::Test
  # One inbox server: the real handler, the real client and signer.
  class Server
    attr_reader :secrets, :endpoint

    def initialize(name)
      @endpoint = "https://#{name}.example.test/"
      @secrets = { "alpha" => SecureRandom.hex(32), "beta" => SecureRandom.hex(32) }
      @app = InboxApp.new(store: InboxDynamoStore.new(table: name, client: InboxRemote::MemoryDynamo.new),
                          secrets: @secrets, log: ->(_line) { })
    end

    def transport
      lambda do |method, uri, headers, body|
        event = { "rawPath" => uri.path, "rawQueryString" => uri.query.to_s, "body" => body.to_s, "isBase64Encoded" => false,
                  "headers" => headers, "requestContext" => { "http" => { "method" => method } } }
        response = @app.call(event)
        [ response[:statusCode], response[:headers], response[:body] ]
      end
    end

    def client(settings) = InboxRemote::Client.new(settings, transport: transport)

    def as(party)
      client(InboxRemote::Config::Settings.new(endpoint: endpoint, party: party, secret: secrets[party]))
    end
  end

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @root = File.realpath(Dir.mktmpdir)
    @prev = { "HOME" => ENV["HOME"], "INBOX_ROOT" => ENV["INBOX_ROOT"] }
    ENV["HOME"] = @home
    ENV["INBOX_ROOT"] = @root
    InboxStore::CLI.run(%w[init --roles PLAN,QA], out: StringIO.new)
    roster("remote_project" => "proj")
    @servers = { "one" => Server.new("one"), "two" => Server.new("two"), nil => Server.new("legacy") }
    # The real config load per profile, routed to that profile's server.
    RemoteInbox::CLI.client_factory = lambda do |profile|
      settings = InboxRemote::Config.load(profile)
      server = @servers.values.find { |s| s.endpoint == settings.endpoint }
      server.client(settings)
    end
  end

  def teardown
    @prev.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    RemoteInbox::CLI.client_factory = nil
    FileUtils.remove_entry(@home)
    FileUtils.remove_entry(@root)
  end

  def roster(extra)
    path = File.join(@root, "roster.json")
    File.write(path, JSON.pretty_generate(JSON.parse(File.read(path)).merge(extra)))
  end

  def cli(*argv)
    out = StringIO.new
    InboxStore::CLI.run(argv, out: out)
    JSON.parse(out.string.lines.last)
  end

  def connect(profile, party: "beta")
    server = @servers[profile]
    flag = profile ? [ "--profile", profile ] : []
    result = cli("remote", "init", *flag, "--party", party, "--endpoint", server.endpoint, "--trusted", "none")
    InboxRemote::Config.write_secret(party, server.secrets[party], profile: profile)
    result
  end

  def items(role) = Dir.glob(File.join(@root, "inbox", role, "*.md")).map { |p| File.read(p) }

  def test_a_second_profile_sits_beside_the_first_instead_of_replacing_it
    connect("one")
    connect("two", party: "alpha")
    assert_equal "beta", cli("remote", "whoami", "--profile", "one")["party"]
    assert_equal "alpha", cli("remote", "whoami", "--profile", "two")["party"]
    listed = cli("remote", "profiles")["profiles"]
    assert_equal [ [ "one", "beta", @servers["one"].endpoint ], [ "two", "alpha", @servers["two"].endpoint ] ],
                 listed.map { |p| p.values_at("profile", "party", "endpoint") }
    refute_includes JSON.generate(listed), @servers["one"].secrets["beta"], "profiles never prints a secret"
  end

  def test_each_profile_syncs_its_own_server_and_never_moves_the_others_cursor
    connect("one")
    connect("two")
    @servers["one"].as("alpha").post_message("proj.QA", subject: "from one")
    @servers["two"].as("alpha").post_message("proj.QA", subject: "from two")

    first = cli("remote", "sync", "QA", "--profile", "one")
    assert_equal "one", first["profile"]
    assert_equal 1, first["roles"][0]["written"].size
    assert_equal [ "from one" ], items("QA").map { |t| t[/^subject: (.*)$/, 1] }
    assert_includes items("QA").first, "remote_profile: one"

    two_box = RemoteInbox.new(root: @root, client: @servers["two"].as("beta"), cwd: Dir.pwd, home: @home, profile: "two")
    assert_nil two_box.cursor("QA"), "a sync through one profile leaves the other's cursor unset"

    second = cli("remote", "sync", "QA", "--profile", "two")
    assert_equal 1, second["roles"][0]["written"].size, "two's item is not taken as already seen"
    assert_equal [ "from one", "from two" ].sort, items("QA").map { |t| t[/^subject: (.*)$/, 1] }.sort
    assert_equal 0, cli("remote", "sync", "QA", "--profile", "one")["roles"][0]["written"].size
  end

  def test_send_goes_through_the_chosen_profile_only
    connect("one")
    connect("two")
    cli("remote", "send", "PLAN", "--profile", "two", "--subject", "hello", "--no-body")
    assert_empty @servers["one"].as("alpha").poll("proj.PLAN")["messages"]
    assert_equal [ "hello" ], @servers["two"].as("alpha").poll("proj.PLAN")["messages"].map { |m| m["subject"] }
  end

  def test_the_default_profile_comes_from_the_roster_then_the_project_name
    connect("one")
    connect("two", party: "alpha")
    roster("remote_profile" => "two")
    assert_equal "alpha", cli("remote", "whoami")["party"]
    roster("remote_profile" => "")
    assert_match(/no inbox endpoint or party/, cli("remote", "whoami")["message"].to_s, "no proj profile and no legacy")
    InboxRemote::Config.write(endpoint: @servers["one"].endpoint, party: "beta", profile: "proj")
    InboxRemote::Config.write_secret("beta", @servers["one"].secrets["beta"], profile: "proj")
    assert_equal "proj", cli("remote", "whoami")["profile"], "a profile named after the remote project is the default"
  end

  def test_the_legacy_connection_keeps_working_untouched
    connect(nil)
    legacy_files = Dir.children(InboxRemote::Config.dir).sort
    connect("one", party: "alpha")
    assert_equal legacy_files, (Dir.children(InboxRemote::Config.dir) - [ "profiles" ]).sort, "a profile never rewrites the legacy files"

    who = cli("remote", "whoami")
    assert_equal [ "beta", "legacy" ], who.values_at("party", "profile")
    @servers[nil].as("alpha").post_message("proj.QA", subject: "legacy item")
    assert_equal 1, cli("remote", "sync", "QA")["roles"][0]["written"].size
    refute_includes items("QA").first, "remote_profile:"
    legacy_cursor = File.join(@home, ".claude", "cf", "state", "inbox-remote", InboxPaths.dashed(Dir.pwd), "QA.cursor")
    assert File.file?(legacy_cursor), "the legacy cursor path is unchanged"
  end

  def test_a_bad_profile_name_is_refused
    assert_equal "remote_invalid", cli("remote", "whoami", "--profile", "../x")["error"]
  end
end
