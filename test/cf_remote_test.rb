# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "tmpdir"
require_relative "../scripts/cf_remote"

# The remote gate harness with every cloud boundary faked: the executor
# answers canned JSON and records argv, and the bucket is a MemoryStore.
class CfRemoteTest < Minitest::Test
  SHA = "a" * 40
  ACCOUNT = CfRemote::ACCOUNT_ID

  # Records argv; answers by the aws subcommand.
  class FakeExec
    attr_reader :calls
    attr_accessor :account, :responses

    def initialize
      @calls = []
      @account = ACCOUNT
      @responses = {}
    end

    def call(*argv)
      @calls << argv
      return [ "#{SHA}\n", "", true ] if argv.first == "gh"

      key = argv[1, 2].join(" ")
      return [ JSON.generate("Account" => @account), "", true ] if key == "sts get-caller-identity"

      body = @responses.fetch(key, {})
      body = body.shift if body.is_a?(Array)
      [ JSON.generate(body), "", true ]
    end

    def aws_calls = @calls.select { |a| a.first == "aws" }
    def subcommands = aws_calls.map { |a| a[1, 2].join(" ") }
  end

  def setup
    @exec = FakeExec.new
    @store = CfRemote::MemoryStore.new
    @now = Time.utc(2026, 12, 10, 12)
    @out = StringIO.new
    @config = CfRemote.load_config
  end

  def harness(**opts)
    CfRemote::Harness.new(config: @config, executor: @exec, store: @store, now: -> { @now },
                          sleeper: ->(_) { @now += 30 }, out: @out, **opts)
  end

  def run_cli(*argv, **opts)
    err = StringIO.new
    code = CfRemote.run(argv, out: @out, err: err, executor: @exec, store: @store, now: -> { @now }, **opts)
    [ code, err.string ]
  end

  # The account the change-fabric AWS profile resolves to. gate/infra's
  # account_id default names the same account; when that root is in the tree
  # it is checked too.
  CHANGE_FABRIC_ACCOUNT = "554340864373"

  def test_config_targets_the_change_fabric_account
    assert_equal CHANGE_FABRIC_ACCOUNT, @config["account_id"]
    assert_equal CHANGE_FABRIC_ACCOUNT, CfRemote::ACCOUNT_ID
    variables = File.expand_path("../gate/infra/variables.tf", __dir__)
    if File.file?(variables)
      default = File.read(variables)[/variable "account_id" \{.*?default\s*=\s*"(\d{12})"/m, 1]
      assert_equal default, @config["account_id"]
    end
  end

  def test_names_match_the_gate_infra_root
    assert_equal "changefabric-gate-#{CHANGE_FABRIC_ACCOUNT}", @config["bucket"]
    assert_equal "cf-remote-invoker", @config["invoker_role"]
    assert_equal "cf-remote-deny", @config["deny_policy"]
  end

  def test_start_build_golden_argv
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "cf-gate-full-suite:b1" } }
    assert_equal [ "codebuild:cf-gate-full-suite:b1" ], harness.request(SHA, runners: [ "codebuild" ])
    assert_includes @exec.aws_calls,
                    %W[aws codebuild start-build --project-name cf-gate-full-suite --source-version #{SHA}
                       --profile change-fabric --region us-east-1]
  end

  def test_set_desired_capacity_golden_argv_and_request_file
    harness.request(SHA, runners: [ "ec2" ])
    assert_includes @exec.aws_calls,
                    %w[aws autoscaling set-desired-capacity --auto-scaling-group-name cf-gate-ec2
                       --desired-capacity 1 --profile change-fabric --region us-east-1]
    request = @store.keys("reports/").first
    assert_equal SHA, @store.get(request).first["sha"]
  end

  def test_every_aws_call_pins_profile_and_region
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "p:b1" } }
    harness.request(SHA, runners: %w[codebuild ec2])
    harness.teardown
    @exec.aws_calls.each { |argv| assert_equal %w[--profile change-fabric --region us-east-1], argv.last(4) }
  end

  def test_account_guard_runs_first
    harness.status
    assert_equal "sts get-caller-identity", @exec.subcommands.first
  end

  def test_refuses_over_cap_before_any_write
    @store.put("ledger/2026-12.json", { "gate" => { "usd" => 99.5, "attempts" => [] } })
    before = @store.objects.keys
    code, err = run_cli("request", SHA, "--runner", "codebuild")
    assert_equal CfRemote::EXIT_OVER_CAP, code
    assert_match(/exceeds cap 100/, err)
    assert_equal before, @store.objects.keys
    refute_includes @exec.subcommands, "codebuild start-build"
  end

  def test_cap_counts_every_channel
    @store.put("ledger/2026-12.json", { "deferred" => { "usd" => 60.0 }, "urgent" => { "usd" => 39.8 } })
    code, = run_cli("request", SHA, "--runner", "codebuild")
    assert_equal CfRemote::EXIT_OVER_CAP, code
  end

  def test_december_cap_is_100_and_january_is_30
    assert_in_delta 100.0, CfRemote.cap_for(@config, "2026-12")
    assert_in_delta 30.0, CfRemote.cap_for(@config, "2027-01")
    @now = Time.utc(2027, 1, 5)
    @store.put("ledger/2027-01.json", { "gate" => { "usd" => 29.8 } })
    code, err = run_cli("request", SHA, "--runner", "codebuild")
    assert_equal CfRemote::EXIT_OVER_CAP, code
    assert_match(/cap 30\.00/, err)
  end

  def test_refuses_another_profile_flag
    code, err = run_cli("status", "--profile", "prod")
    assert_equal CfRemote::EXIT_REFUSED, code
    assert_match(/profile prod refused/, err)
    assert_empty @exec.calls
  end

  def test_refuses_config_with_another_profile_or_account
    Dir.mktmpdir do |dir|
      %w[profile account_id].each do |field|
        path = File.join(dir, "#{field}.yml")
        File.write(path, YAML.dump(@config.merge(field => "other")))
        code, = run_cli("status", "--config", path)
        assert_equal CfRemote::EXIT_REFUSED, code, field
      end
    end
    assert_empty @exec.calls
  end

  def test_refuses_another_account
    @exec.account = "111111111111"
    code, err = run_cli("request", SHA, "--runner", "codebuild")
    assert_equal CfRemote::EXIT_REFUSED, code
    assert_match(/111111111111/, err)
    assert_equal [ "sts get-caller-identity" ], @exec.subcommands
  end

  def test_lease_contention_one_winner
    lease = CfRemote::Lease.new(@store, now: -> { @now })
    lease.acquire("gate-codebuild", run_ref: "codebuild:x", ttl_s: 600)
    assert_raises(CfRemote::LeaseHeld) { lease.acquire("gate-codebuild", run_ref: "codebuild:y", ttl_s: 600) }
    lease.acquire("gate-ec2", run_ref: "ec2:z", ttl_s: 600)
  end

  def test_second_request_refused_while_lease_held
    harness.request(SHA, runners: [ "ec2" ])
    code, = run_cli("request", SHA, "--runner", "ec2")
    assert_equal CfRemote::EXIT_LEASE, code
    assert_equal 1, @exec.subcommands.count("autoscaling set-desired-capacity")
  end

  def test_expired_lease_is_taken_over
    lease = CfRemote::Lease.new(@store, now: -> { @now })
    lease.acquire("gate-ec2", run_ref: "ec2:old", ttl_s: 60)
    @now += 61
    assert_equal "ec2:new", lease.acquire("gate-ec2", run_ref: "ec2:new", ttl_s: 60)["run_ref"]
  end

  def test_failed_launch_frees_the_lease
    exec = @exec
    def exec.call(*argv)
      return [ "", "boom", false ] if argv[1, 2] == %w[codebuild start-build]

      super
    end
    code, = run_cli("request", SHA, "--runner", "codebuild")
    assert_equal CfRemote::EXIT_AWS, code
    assert_nil @store.get("lease/gate-codebuild.json")
  end

  def test_wait_charges_ledger_and_frees_lease
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "p:b1" } }
    ref = harness.request(SHA, runners: [ "codebuild" ]).first
    @exec.responses["codebuild batch-get-builds"] = [
      { "builds" => [ { "buildStatus" => "IN_PROGRESS" } ] },
      { "builds" => [ { "buildStatus" => "SUCCEEDED", "startTime" => "2026-12-10T12:00:00Z",
                        "endTime" => "2026-12-10T12:10:00Z" } ] }
    ]
    assert harness.wait(ref)
    row = CfRemote::Ledger.new(@store).read("2026-12")["gate"]
    assert_in_delta 0.2, row["usd"]
    assert_equal 600, row["attempts"].first["seconds"]
    assert_nil @store.get("lease/gate-codebuild.json")
  end

  def test_wait_reports_a_failed_build
    @exec.responses["codebuild batch-get-builds"] = { "builds" => [ {
      "buildStatus" => "FAILED", "startTime" => "2026-12-10T12:00:00Z", "endTime" => "2026-12-10T12:01:00Z"
    } ] }
    refute harness.wait("codebuild:p:b1")
  end

  def test_verdict_calls_the_receipt_verifier
    @store.put("verdicts/#{SHA}/r1.json", { "sha" => SHA })
    seen = []
    verifier = lambda do |receipt, **kw|
      seen << [ receipt, kw ]
      []
    end
    assert harness(verifier: verifier).verdict(SHA, policy_digest: "sha256:x")
    receipt, kw = seen.first
    assert_equal({ "sha" => SHA }, receipt)
    assert_equal SHA, kw[:sha]
    assert_equal "sha256:x", kw[:policy_digest]
    assert_equal TestManifest.load.size, kw[:file_count]
    assert_equal [], kw[:pins]
  end

  def test_verdict_fails_on_problems_or_no_receipt
    refute harness(verifier: ->(*, **) { flunk "no receipt to verify" }).verdict(SHA, policy_digest: "d")
    @store.put("verdicts/#{SHA}/r1.json", {})
    refute harness(verifier: ->(*, **) { [ "signature does not verify" ] }).verdict(SHA, policy_digest: "d")
    assert_match(/signature does not verify/, @out.string)
  end

  def test_verdict_needs_policy_digest
    code, = run_cli("verdict", SHA)
    assert_equal CfRemote::EXIT_USAGE, code
  end

  def test_teardown_stops_running_builds_and_zeroes_asg
    @exec.responses["codebuild list-builds-for-project"] = { "ids" => %w[b1 b2] }
    @exec.responses["codebuild batch-get-builds"] = { "builds" => [
      { "id" => "b1", "buildStatus" => "IN_PROGRESS" }, { "id" => "b2", "buildStatus" => "SUCCEEDED" }
    ] }
    harness.teardown
    stops = @exec.aws_calls.select { |a| a[1, 2] == %w[codebuild stop-build] }
    assert_equal [ "b1" ], stops.map { |a| a[4] }
    assert_includes @exec.aws_calls.map { |a| a[1..6] },
                    %w[autoscaling set-desired-capacity --auto-scaling-group-name cf-gate-ec2 --desired-capacity 0]
  end

  def test_killswitch_attaches_and_detaches_deny_policy
    arn = "arn:aws:iam::#{ACCOUNT}:policy/cf-remote-deny"
    harness.killswitch("on")
    harness.killswitch("off")
    iam = @exec.aws_calls.select { |a| a[1] == "iam" }.map { |a| a[1..6] }
    assert_equal [ %W[iam attach-role-policy --role-name cf-remote-invoker --policy-arn #{arn}],
                   %W[iam detach-role-policy --role-name cf-remote-invoker --policy-arn #{arn}] ], iam
  end

  def test_status_prints_spend_target_cap_and_live_runs
    @store.put("ledger/2026-12.json", { "gate" => { "usd" => 1.5 } })
    harness.request(SHA, runners: [ "ec2" ])
    harness.status
    assert_match(/spent 1\.50 USD, target 10\.00, cap 100\.00/, @out.string)
    assert_match(/gate-ec2: ec2:ec2-aaaaaaaaaaaa/, @out.string)
  end

  def test_sha_resolved_with_gh
    harness.request("main", runners: [ "ec2" ])
    assert_equal [ "gh", "api", "repos/#{CfRemote::REPO}/commits/main", "--jq", ".sha" ], @exec.calls.first
  end

  def test_adapter_registry
    assert_equal "codebuild", CfRemote.adapter("gate-run-codebuild")[:runner]
    assert_equal "ec2", CfRemote.adapter("gate-run-ec2")[:runner]
    Dir.mktmpdir do |dir|
      assert_raises(CfRemote::Usage) { CfRemote.adapter("walkthrough-render", scripts_dir: dir) }
      File.write(File.join(dir, "compute_box.rb"), "")
      assert_equal File.join(dir, "compute_box.rb"), CfRemote.adapter("qa-run", scripts_dir: dir)[:path]
    end
    assert_raises(CfRemote::Usage) { CfRemote.adapter("nope") }
  end

  def test_s3_store_conditional_put_argv_and_conflict
    calls = []
    aws = lambda do |*argv|
      calls << argv
      [ "", "An error occurred (PreconditionFailed) when calling the PutObject operation", false ]
    end
    store = CfRemote::S3Store.new(bucket: "b", aws: aws)
    assert_raises(CfRemote::Conflict) { store.put("lease/gate-ec2.json", {}, if_none_match: true) }
    argv = calls.first
    assert_equal %w[s3api put-object --bucket b --key lease/gate-ec2.json --body], argv.first(7)
    assert_equal %w[--if-none-match *], argv.last(2)
  end

  def test_ledger_append_retries_on_conflict
    ledger = CfRemote::Ledger.new(@store)
    store = @store
    raced = false
    store.define_singleton_method(:put) do |key, hash, **kw|
      unless raced
        raced = true
        super(key, { "urgent" => { "usd" => 1.0, "attempts" => [] } }, if_none_match: true)
      end
      super(key, hash, **kw)
    end
    ledger.append(month: "2026-12", channel: "gate", entry: { "usd" => 0.5 })
    data = ledger.read("2026-12")
    assert_in_delta 1.5, ledger.spent("2026-12")
    assert_equal %w[gate urgent], data.keys.sort
  end
end
