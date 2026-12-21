# frozen_string_literal: true

require_relative "secret_intake_helpers"

class SecretIntakePushStatusTest < Minitest::Test
  include SecretIntakeHelpers

  def staged(home)
    project = File.join(home, "project").tap { |dir| FileUtils.mkdir_p(dir) }
    store = SecretIntake::StagingStore.new(project: CfProjectIdentity.for(project))
    store.put("API_TOKEN", SENTINEL, validated_by: "none")
    [ project, store ]
  end

  def test_status_shows_push_history_never_values
    with_temp_home do |home|
      staged(home)
      cli = cli_for(FakeAws.new, home: home)
      assert_equal 0, cli.run(%w[push API_TOKEN --to env:.env.local])
      assert_equal 0, cli.run(%w[status])
      assert_match(%r{API_TOKEN: staged .*pushed to env:/\S+/\.env\.local}, @out.string)
      refute_includes @out.string + @err.string, SENTINEL
    end
  end

  def test_remove_deletes_the_file_and_meta
    with_temp_home do |home|
      _project, store = staged(home)
      path = File.join(store.dir, "API_TOKEN")
      cli = cli_for(FakeAws.new, home: home)
      assert_equal 0, cli.run(%w[remove API_TOKEN])
      refute File.exist?(path)
      assert_empty store.list
      assert_equal 1, cli.run(%w[remove API_TOKEN])
      assert_includes @err.string, "nothing staged as API_TOKEN"
    end
  end

  # Answers whoami as a fixed party, or raises.
  class FakeInboxClient
    def initialize(answer) = @answer = answer

    def whoami
      raise @answer if @answer.is_a?(Exception)

      { "party" => @answer }
    end
  end

  def inbox_cli(home, answer)
    cli = cli_for(FakeAws.new, home: home)
    cli.instance_variable_set(:@inbox_client_factory, -> { FakeInboxClient.new(answer) })
    cli
  end

  def test_an_inbox_push_saves_the_party_secret_and_reports_whoami
    with_temp_home do |home|
      staged(home)
      InboxRemote::Config.write(endpoint: "https://inbox.example.test/", party: "beta")
      assert_equal 0, inbox_cli(home, "beta").run(%w[push API_TOKEN --to inbox-remote:beta])
      assert_equal SENTINEL, InboxRemote::Config.load.secret
      assert_includes @out.string, "saved API_TOKEN as the remote inbox secret for party beta"
      assert_includes @out.string, "whoami: party beta"
      refute_includes @out.string + @err.string, SENTINEL
    end
  end

  def test_an_inbox_push_to_a_profile_saves_there_and_leaves_the_legacy_secret_alone
    with_temp_home do |home|
      staged(home)
      InboxRemote::Config.write(endpoint: "https://legacy.example.test/", party: "beta")
      InboxRemote::Config.write_secret("beta", "l" * 40)
      InboxRemote::Config.write(endpoint: "https://second.example.test/", party: "beta", profile: "second")
      seen = []
      cli = cli_for(FakeAws.new, home: home)
      cli.instance_variable_set(:@inbox_client_factory, ->(profile) { seen << profile; FakeInboxClient.new("beta") })
      assert_equal 0, cli.run(%w[push API_TOKEN --to inbox-remote:beta@second])
      assert_includes @out.string, "for party beta (profile second)"
      assert_equal [ "second" ], seen
      assert_equal SENTINEL, InboxRemote::Config.load("second").secret
      assert_equal "l" * 40, InboxRemote::Config.load.secret, "the legacy secret is untouched"
      assert_equal 3, cli.run(%w[push API_TOKEN --to inbox-remote:beta@../x])
    end
  end

  def test_an_inbox_push_before_init_saves_and_names_the_next_step
    with_temp_home do |home|
      staged(home)
      assert_equal 0, inbox_cli(home, "unused").run(%w[push API_TOKEN --to inbox-remote:beta])
      assert_includes @out.string, "next: inbox_store.rb remote init --party beta"
    end
  end

  def test_an_inbox_secret_the_inbox_refuses_exits_3_and_stays_saved
    with_temp_home do |home|
      staged(home)
      InboxRemote::Config.write(endpoint: "https://inbox.example.test/", party: "beta")
      cli = inbox_cli(home, InboxRemote::Unauthorized.new("no"))
      assert_equal 3, cli.run(%w[push API_TOKEN --to inbox-remote:beta])
      assert_includes @err.string, "whoami failed (Unauthorized)"
      assert_equal SENTINEL, InboxRemote::Config.load.secret
      refute_includes @out.string + @err.string, SENTINEL
    end
  end

  def test_an_inbox_push_refuses_a_short_secret_or_bad_party
    with_temp_home do |home|
      project = File.join(home, "project").tap { |dir| FileUtils.mkdir_p(dir) }
      SecretIntake::StagingStore.new(project: CfProjectIdentity.for(project)).put("SHORT", "too-short", validated_by: "none")
      assert_equal 3, inbox_cli(home, "beta").run(%w[push SHORT --to inbox-remote:beta])
      assert_includes @err.string, "nothing saved"
      staged(home)
      assert_equal 3, inbox_cli(home, "beta").run(%w[push API_TOKEN --to inbox-remote:../x])
    end
  end

  def test_push_needs_a_staged_name_and_a_known_destination_kind
    with_temp_home do |home|
      staged(home)
      cli = cli_for(FakeAws.new, home: home)
      assert_equal 1, cli.run(%w[push MISSING --to env:.env])
      assert_equal 1, cli.run(%w[push API_TOKEN --to vault:x])
      assert_equal 1, cli.run(%w[push API_TOKEN])
      refute_includes @out.string + @err.string, SENTINEL
    end
  end
end
