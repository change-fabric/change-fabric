# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"
require_relative "../scripts/inbox_remote_onboard"

class InboxRemoteOnboardTest < Minitest::Test
  BASE = { party: "beta", prefix: "team", function: "team-agent-inbox", profile: "ops-admin",
           endpoint: "https://inbox.example.test/", notify: "alpha/proj.PLAN" }.freeze
  ARGV_OK = %w[onboard --party beta --prefix team --function team-agent-inbox --profile ops-admin
               --endpoint https://inbox.example.test/ --notify alpha/proj.PLAN].freeze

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
    InboxRemoteOnboard.onboard(**BASE, home: @home, **opts)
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
    assert_includes steps, "--to inbox-remote:beta@proj"
    assert_includes steps, "Never paste it in chat"
  end

  def test_the_party_sets_the_inbox_up_as_a_named_profile
    steps = onboard["steps"].join("\n")
    assert_includes steps, "remote init --profile proj --party beta"
    assert_equal "proj", onboard["inbox_profile"], "the profile defaults to the project in --notify"
    assert_includes onboard(inbox_profile: "other")["steps"].join("\n"), "--to inbox-remote:beta@other"
    assert_raises(ArgumentError) { onboard(inbox_profile: "../x") }
  end

  def test_every_step_is_numbered_and_each_human_moment_is_its_own_step
    steps = onboard["steps"]
    assert_equal (1..steps.size).map { |n| "#{n}. " }, steps.map { |s| s[/\A\d+\. /] }
    human = steps.grep(/\A\d+\. HUMAN/)
    assert_equal 5, human.size
    assert(human.all? { |s| s.match?(/sign in|approve|copy|paste/) }, human.join("\n"))
    assert(steps.all? { |s| s.match?(/\A\d+\. (HUMAN|AGENT|If party)/) }, "every step says who does it")
  end

  def test_every_aws_step_names_its_sso_profile
    steps = onboard(party_profile: "beta-sso")["steps"]
    aws = steps.select { |s| s.match?(/aws |AWS|secret_intake.rb intake|cf_run_approved|Secrets Manager|secret team/) }
    refute_empty aws
    aws.each { |s| assert_match(/--profile (ops-admin|beta-sso)\b|as profile ops-admin/, s) }
    assert(steps.any? { |s| s.include?("aws sso login --profile beta-sso") })
    assert_includes File.read(onboard["queued_script"]), "aws --profile ops-admin --region us-east-1"
  end

  def test_intake_defaults_to_a_4_hour_link_and_says_how_to_reissue
    intake = onboard["steps"].find { |s| s.include?("secret_intake.rb intake") }
    assert_includes intake, "--ttl 4h"
    assert_includes intake, "The link expires 4h after it is issued"
    assert_includes intake, "re-run this same command: it issues a new link and says the old one lapsed"
  end

  def test_no_step_goes_through_an_env_file
    text = onboard["steps"].join("\n") + File.read(onboard["queued_script"])
    refute_match(/\.env\b|env:/, text)
  end

  def test_a_stuck_party_is_told_how_to_post_blocked_on_human
    last = onboard["steps"].last
    assert_includes last, "inbox_store.rb remote send alpha/proj.PLAN --profile proj --subject 'blocked on human: <step number>'"
    assert_includes last, "works once the secret is stored"
  end

  def test_bad_options_are_refused_before_anything_is_written
    assert_raises(ArgumentError) { onboard(party: "../x") }
    assert_raises(ArgumentError) { onboard(prefix: "team; rm") }
    assert_raises(ArgumentError) { onboard(function: "f$(x)") }
    assert_raises(ArgumentError) { onboard(region: "nowhere") }
    assert_raises(ArgumentError) { onboard(endpoint: "http://inbox.example.test/") }
    assert_raises(ArgumentError) { onboard(notify: "alpha/PLAN") }
    assert_raises(ArgumentError) { onboard(party_profile: "bad profile") }
    refute File.exist?(InboxRemoteOnboard.queue_dir(@home))
  end

  def test_cli_prints_json_and_needs_its_three_options
    assert_equal 0, run_cli(ARGV_OK)
    first, *rest = @out.string.lines
    assert_equal "beta", JSON.parse(first)["party"]
    assert_equal JSON.parse(first)["steps"], rest.map(&:chomp), "the steps are printed again as plain numbered lines"
    assert_equal 1, run_cli(ARGV_OK.first(7))
    assert_includes @err.string, "usage"
    assert_equal 1, run_cli(ARGV_OK.map { |a| a == "beta" ? "../x" : a })
  end
end
