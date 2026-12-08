# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"
require_relative "../scripts/inbox_remote_onboard"

class InboxRemoteOnboardTest < Minitest::Test
  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
  end

  def onboard(**opts)
    InboxRemoteOnboard.onboard(party: "beta", prefix: "team", function: "team-agent-inbox", home: @home, **opts)
  end

  def run_cli(argv)
    @out = StringIO.new
    @err = StringIO.new
    InboxRemoteOnboard.run(argv, out: @out, err: @err)
  end

  def test_mints_a_secret_into_the_store_and_never_prints_it
    result = onboard
    minted = File.read(InboxRemoteOnboard.minted_path("beta"))
    assert_operator minted.bytesize, :>=, 64
    assert_equal 0o600, File.stat(InboxRemoteOnboard.minted_path("beta")).mode & 0o777
    refute_includes JSON.generate(result), minted
    assert_equal "team/agent-inbox/secret/beta", result["secret_id"]
  end

  def test_each_onboard_mints_a_new_secret
    onboard
    first = File.read(InboxRemoteOnboard.minted_path("beta"))
    onboard
    refute_equal first, File.read(InboxRemoteOnboard.minted_path("beta"))
  end

  def test_queues_a_script_that_reads_the_secret_by_file_and_never_holds_it
    result = onboard(profile: "ops")
    path = result["queued_script"]
    assert_equal File.join(@home, ".claude", "cf", "manual", "queue", "inbox-onboard-beta.sh"), path
    text = File.read(path)
    refute_includes text, File.read(InboxRemoteOnboard.minted_path("beta"))
    assert_includes text, 'put-secret-value --secret-id team/agent-inbox/secret/beta --secret-string "file://$minted"'
    assert_includes text, "update-function-configuration --function-name team-agent-inbox"
    assert_includes text, "aws --profile ops --region us-east-1"
    assert_includes text, 'rm -f "$minted"'
    assert_includes text, "set -euo pipefail"
    assert_equal 0o700, File.stat(path).mode & 0o777
  end

  def test_the_queued_script_is_valid_bash
    path = onboard["queued_script"]
    assert system("bash", "-n", path), "bash -n #{path}"
  end

  def test_the_handoff_steps_never_route_the_secret_through_chat
    steps = onboard["steps"].join("\n")
    assert_includes steps, "cf_run_approved.rb"
    assert_includes steps, "--to inbox-remote:beta"
    assert_includes steps, "remote whoami"
    assert_includes steps, "never chat"
  end

  def test_bad_options_are_refused_before_anything_is_written
    assert_raises(ArgumentError) { InboxRemoteOnboard.onboard(party: "../x", prefix: "team", function: "f", home: @home) }
    assert_raises(ArgumentError) { InboxRemoteOnboard.onboard(party: "beta", prefix: "team; rm", function: "f", home: @home) }
    assert_raises(ArgumentError) { InboxRemoteOnboard.onboard(party: "beta", prefix: "team", function: "f$(x)", home: @home) }
    assert_raises(ArgumentError) { onboard(region: "nowhere") }
    refute File.exist?(InboxRemoteOnboard.queue_dir(@home))
  end

  def test_cli_prints_json_and_needs_its_three_options
    assert_equal 0, run_cli(%w[onboard --party beta --prefix team --function team-agent-inbox])
    assert_equal "beta", JSON.parse(@out.string)["party"]
    assert_equal 1, run_cli(%w[onboard --party beta])
    assert_includes @err.string, "usage"
    assert_equal 1, run_cli(%w[onboard --party ../x --prefix team --function f])
  end
end
