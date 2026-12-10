# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "tmpdir"
require_relative "../scripts/cf_remote"
require_relative "support/cf_remote_memory_store"

# The remote gate harness with every cloud boundary faked: the executor
# answers canned JSON and records argv, and the bucket is a MemoryStore.
class CfRemoteTest < Minitest::Test
  SHA = "a" * 40
  ACCOUNT = CfRemote::ACCOUNT_ID

  # Records argv; answers by the aws subcommand.
  class FakeExec
    attr_reader :calls
    attr_accessor :account, :responses, :gh_ok

    def initialize
      @calls = []
      @account = ACCOUNT
      @responses = {}
      @gh_ok = true
    end

    def call(*argv)
      @calls << argv
      return @gh_ok ? [ "#{SHA}\n", "", true ] : [ "", "Not Found", false ] if argv.first == "gh"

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

  def test_account_is_the_one_the_change_fabric_profile_resolves_to
    assert_equal "554340864373", @config["account_id"]
  end

  # Phase 9's gate/infra root creates the bucket, role and policy. Until that
  # root is in the tree, the names are pinned to what it was written to
  # create; once it is, they are read from its Terraform instead.
  GATE_INFRA = File.expand_path("../gate/infra", __dir__)

  def test_names_match_gate_infra_or_its_pinned_names_when_absent
    unless File.directory?(GATE_INFRA)
      assert_equal %w[changefabric-gate-554340864373 cf-remote-invoker cf-remote-deny],
                   @config.values_at("bucket", "invoker_role", "deny_policy")
      return
    end
    account = File.read(File.join(GATE_INFRA, "variables.tf"))[/variable "account_id" \{.*?default\s*=\s*"(\d{12})"/m, 1]
    bucket = File.read(File.join(GATE_INFRA, "s3.tf"))[/bucket_name\s*=\s*"([^"$]+)\$\{/, 1]
    prefix = File.read(File.join(GATE_INFRA, "budget.tf"))[/name_prefix\s*=\s*"([^"]+)"/, 1]
    module_tf = File.read(File.expand_path("../compute/infra/modules/budget_killswitch/main.tf", __dir__))
    assert_match(/"invoker"\s*\{\s*name\s*=\s*"\$\{var\.name_prefix\}-invoker"/, module_tf)
    assert_match(/"deny"\s*\{\s*name\s*=\s*"\$\{var\.name_prefix\}-deny"/, module_tf)
    assert_equal [ account, "#{bucket}#{account}", "#{prefix}-invoker", "#{prefix}-deny" ],
                 @config.values_at("account_id", "bucket", "invoker_role", "deny_policy")
  end

  # Worked by hand from config/remote.yml: 0.020 USD/min * 30 min, and
  # 0.1785 USD/h * 45/60 h.
  def test_estimate_per_runner
    assert_in_delta 0.60, CfRemote.estimate_usd(@config, "codebuild"), 1e-9
    assert_in_delta 0.133875, CfRemote.estimate_usd(@config, "ec2"), 1e-9
  end

  def test_spend_plus_estimate_equal_to_cap_passes
    @store.put("ledger/2026-12.json", { "gate" => { "usd" => 99.40 } })
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "p:b1" } }
    code, = run_cli("request", SHA, "--runner", "codebuild")
    assert_equal CfRemote::EXIT_OK, code
  end

  def test_one_cent_over_cap_fails
    @store.put("ledger/2026-12.json", { "gate" => { "usd" => 99.41 } })
    code, = run_cli("request", SHA, "--runner", "codebuild")
    assert_equal CfRemote::EXIT_OVER_CAP, code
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
    assert_equal "ec2:z", lease.acquire("gate-ec2", run_ref: "ec2:z", ttl_s: 600)["run_ref"]
  end

  def test_live_lease_is_not_taken_over
    lease = CfRemote::Lease.new(@store, now: -> { @now })
    lease.acquire("gate-ec2", run_ref: "ec2:old", ttl_s: 60)
    @now += 59
    assert_raises(CfRemote::LeaseHeld) { lease.acquire("gate-ec2", run_ref: "ec2:new", ttl_s: 60) }
    assert_equal "ec2:old", lease.held("gate-ec2")["run_ref"]
  end

  def test_lease_freed_between_conflict_and_read_is_refused
    store = @store
    def store.put(*, if_none_match: false, **)
      raise CfRemote::Conflict, "exists" if if_none_match

      super
    end
    lease = CfRemote::Lease.new(store, now: -> { @now })
    error = assert_raises(CfRemote::LeaseHeld) { lease.acquire("gate-ec2", run_ref: "ec2:x", ttl_s: 60) }
    assert_match(/free but changed/, error.message)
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

  def test_failed_build_is_charged_and_frees_its_lease
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "p:b1" } }
    ref = harness.request(SHA, runners: [ "codebuild" ]).first
    @exec.responses["codebuild batch-get-builds"] = { "builds" => [ {
      "buildStatus" => "FAILED", "startTime" => "2026-12-10T12:00:00Z", "endTime" => "2026-12-10T12:01:00Z"
    } ] }
    refute harness.wait(ref)
    row = CfRemote::Ledger.new(@store).read("2026-12")["gate"]
    assert_in_delta 0.02, row["usd"]
    assert_equal 60, row["attempts"].first["seconds"]
    assert_nil @store.get("lease/gate-codebuild.json")
  end

  # 0.1785 USD/h for 1230 s (1200 s before the first poll, one 30 s sleep).
  def test_ec2_wait_charges_from_lease_acquired_at
    ref = harness.request(SHA, runners: [ "ec2" ]).first
    @now += 1200
    @exec.responses["autoscaling describe-auto-scaling-groups"] = [
      { "AutoScalingGroups" => [ { "DesiredCapacity" => 1, "Instances" => [ { "InstanceId" => "i-1" } ] } ] },
      { "AutoScalingGroups" => [ { "DesiredCapacity" => 0, "Instances" => [] } ] }
    ]
    assert harness.wait(ref)
    row = CfRemote::Ledger.new(@store).read("2026-12")["gate"]
    assert_equal 1230, row["attempts"].first["seconds"]
    assert_in_delta 0.061, row["usd"]
    assert_nil @store.get("lease/gate-ec2.json")
  end

  # No group and no lease: the run is over, charged at the full 45 min.
  def test_ec2_wait_with_group_gone_charges_the_timeout
    @exec.responses["autoscaling describe-auto-scaling-groups"] = { "AutoScalingGroups" => [] }
    assert harness.wait("ec2:ec2-x")
    row = CfRemote::Ledger.new(@store).read("2026-12")["gate"]
    assert_equal 2700, row["attempts"].first["seconds"]
    assert_in_delta 0.1339, row["usd"]
  end

  def test_wait_past_timeout_raises_usage
    @exec.responses["codebuild batch-get-builds"] = { "builds" => [ { "buildStatus" => "IN_PROGRESS" } ] }
    assert_raises(CfRemote::Usage) { harness.wait("codebuild:p:b1") }
    assert_operator @now, :>, Time.utc(2026, 12, 10, 12) + 1800 + 900
    assert_empty CfRemote::Ledger.new(@store).read("2026-12")
  end

  def test_bad_inputs_exit_usage_before_any_aws_call
    [ %w[killswitch maybe], %W[request #{SHA} --runner spot], %w[frob], [] ].each do |argv|
      @exec.calls.clear
      code, = run_cli(*argv)
      assert_equal CfRemote::EXIT_USAGE, code, argv.inspect
      assert_empty @exec.aws_calls, argv.inspect
    end
  end

  def test_unresolvable_sha_exits_usage
    @exec.gh_ok = false
    code, err = run_cli("request", "nope", "--runner", "ec2")
    assert_equal CfRemote::EXIT_USAGE, code
    assert_match(/cannot resolve nope/, err)
    assert_empty @exec.aws_calls
  end

  def test_runner_both_starts_codebuild_and_ec2
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "p:b1" } }
    code, = run_cli("request", SHA, "--runner", "both")
    assert_equal CfRemote::EXIT_OK, code
    assert_equal 1, @exec.subcommands.count("codebuild start-build")
    assert_equal 1, @exec.subcommands.count("autoscaling set-desired-capacity")
  end

  def test_teardown_with_no_builds_only_zeroes_asg
    @exec.responses["codebuild list-builds-for-project"] = { "ids" => [] }
    harness.teardown
    assert_equal [ "sts get-caller-identity", "codebuild list-builds-for-project", "autoscaling set-desired-capacity" ],
                 @exec.subcommands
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
    assert_match(/spent 1\.50 USD, reserved 0\.13, target 10\.00, cap 100\.00/, @out.string)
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

  # Codebuild reserves 0.60 at 99.40 spent, reaching the 100 cap exactly; the
  # ec2 request after it (0.133875) is then over.
  def test_reservation_counts_against_the_next_request
    @store.put("ledger/2026-12.json", { "gate" => { "usd" => 99.40 } })
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "p:b1" } }
    assert_equal CfRemote::EXIT_OK, run_cli("request", SHA, "--runner", "codebuild").first
    open = CfRemote::Ledger.new(@store).read("2026-12")["gate"]["open"]
    assert_equal({ "codebuild:p:b1" => { "runner" => "codebuild", "estimate_usd" => 0.6, "expires_at" => "2026-12-10T12:45:00Z",
                                       "month" => "2026-12" } }, open)
    code, err = run_cli("request", SHA, "--runner", "ec2")
    assert_equal CfRemote::EXIT_OVER_CAP, code
    assert_match(/spent 100\.00 \+ estimate 0\.13/, err)
    refute_includes @exec.subcommands, "autoscaling set-desired-capacity"
  end

  def open_reservations(month = "2026-12") = CfRemote::Ledger.new(@store).read(month).dig("gate", "open").to_h

  def test_request_over_the_cap_reserves_nothing
    @store.put("ledger/2026-12.json", { "gate" => { "usd" => 99.40 } })
    assert_equal CfRemote::EXIT_OVER_CAP, run_cli("request", SHA, "--runner", "both").first
    assert_empty open_reservations
    assert_empty @exec.subcommands - [ "sts get-caller-identity" ]
  end

  # Both runners are reserved in one write, so a write that cannot land
  # leaves no reservation behind.
  def test_conflict_reserving_the_second_runner_leaves_none_open
    store = @store
    def store.put(key, hash, **kw)
      if key.start_with?("ledger/") && hash.dig("gate", "open").to_h.keys.any? { |k| k.start_with?("ec2:") }
        raise CfRemote::Conflict, "changed"
      end

      super
    end
    assert_equal CfRemote::EXIT_AWS, run_cli("request", SHA, "--runner", "both").first
    assert_empty open_reservations
    assert_empty @exec.subcommands - [ "sts get-caller-identity" ]
  end

  # The build started, then writing the run_ref into the lease failed: the
  # compute is running, so its reservation must stay.
  def test_failure_after_launch_keeps_the_reservation
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "p:b1" } }
    store = @store
    def store.put(key, hash, if_match: nil, **kw)
      raise CfRemote::AwsError, "aws s3api put-object failed: InternalError" if key.start_with?("lease/") && if_match

      super
    end
    assert_equal CfRemote::EXIT_AWS, run_cli("request", SHA, "--runner", "codebuild").first
    assert_includes @exec.subcommands, "codebuild start-build"
    assert_equal [ "codebuild" ], open_reservations.values.map { |o| o["runner"] }
  end

  def test_refused_start_call_cancels_the_reservation
    exec = @exec
    def exec.call(*argv)
      return [ "", "AccessDeniedException", false ] if argv[1, 2] == %w[codebuild start-build]

      super
    end
    assert_equal CfRemote::EXIT_AWS, run_cli("request", SHA, "--runner", "codebuild").first
    assert_empty open_reservations
  end

  # 99.40 spent plus a 0.60 reservation that expired at 12:00 leaves room for
  # a 0.60 codebuild run at 12:01; status names the expired reservation and
  # teardown closes it.
  def test_expired_reservation_stops_counting_and_is_reported_and_closed
    @store.put("ledger/2026-12.json", { "gate" => { "usd" => 99.40, "open" => {
      "codebuild:p:old" => { "runner" => "codebuild", "estimate_usd" => 0.60, "expires_at" => "2026-12-10T12:00:00Z" }
    } } })
    @now = Time.utc(2026, 12, 10, 12, 1)
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "p:b1" } }
    assert_equal CfRemote::EXIT_OK, run_cli("request", SHA, "--runner", "codebuild").first
    harness.status
    assert_match(/expired reservation gate codebuild:p:old/, @out.string)
    harness.teardown
    assert_equal [ "codebuild:p:b1" ], open_reservations.keys
  end

  # A second request for the same sha and runner arrives in the same second,
  # while the first is launching; it is refused by the lease and cancels its
  # own reservation, which must not be the first's.
  def test_interleaved_same_second_request_leaves_the_first_reservation
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "p:b1" } }
    test = self
    exec = @exec
    exec.define_singleton_method(:call) do |*argv|
      if argv[1, 2] == %w[codebuild start-build] && !@interleaved
        @interleaved = true
        test.assert_equal CfRemote::EXIT_LEASE, test.run_cli("request", SHA, "--runner", "codebuild").first
      end
      super(*argv)
    end
    assert_equal [ "codebuild:p:b1" ], harness.request(SHA, runners: [ "codebuild" ])
    open = CfRemote::Ledger.new(@store).read("2026-12")["gate"]["open"]
    assert_equal [ "codebuild:p:b1" ], open.keys
  end

  def test_refused_lease_cancels_every_unstarted_reservation
    CfRemote::Lease.new(@store, now: -> { @now }).acquire("gate-codebuild", run_ref: "codebuild:other", ttl_s: 600)
    code, = run_cli("request", SHA, "--runner", "both")
    assert_equal CfRemote::EXIT_LEASE, code
    assert_empty CfRemote::Ledger.new(@store).read("2026-12")["gate"]["open"]
    refute_includes @exec.subcommands, "autoscaling set-desired-capacity"
  end

  def test_run_crossing_month_end_is_charged_where_it_was_reserved
    @now = Time.utc(2026, 12, 31, 23, 59)
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "p:b1" } }
    ref = harness.request(SHA, runners: [ "codebuild" ]).first
    @now = Time.utc(2027, 1, 1, 0, 5)
    @exec.responses["codebuild batch-get-builds"] = { "builds" => [ {
      "buildStatus" => "SUCCEEDED", "startTime" => "2026-12-31T23:59:00Z", "endTime" => "2027-01-01T00:05:00Z"
    } ] }
    harness.wait(ref)
    december = CfRemote::Ledger.new(@store).read("2026-12")["gate"]
    assert_empty december["open"]
    assert_equal [ 360 ], december["attempts"].map { |a| a["seconds"] }
    assert_in_delta 0.12, december["usd"]
    assert_nil @store.get("ledger/2027-01.json")
  end

  def test_wait_replaces_the_reservation_with_the_actual_cost
    @exec.responses["codebuild start-build"] = { "build" => { "id" => "p:b1" } }
    ref = harness.request(SHA, runners: [ "codebuild" ]).first
    @exec.responses["codebuild batch-get-builds"] = { "builds" => [ build("SUCCEEDED", 600) ] }
    harness.wait(ref)
    row = CfRemote::Ledger.new(@store).read("2026-12")["gate"]
    assert_empty row["open"]
    assert_in_delta 0.2, CfRemote::Ledger.new(@store).spent("2026-12", now: @now)
  end

  def build(status, seconds)
    { "buildStatus" => status, "startTime" => "2026-12-10T12:00:00Z",
      "endTime" => (Time.utc(2026, 12, 10, 12) + seconds).iso8601 }
  end

  def test_late_wait_leaves_the_next_runs_lease
    @exec.responses["codebuild start-build"] = [ { "build" => { "id" => "p:b1" } }, { "build" => { "id" => "p:b2" } } ]
    @exec.responses["codebuild batch-get-builds"] = { "builds" => [ build("SUCCEEDED", 60) ] }
    first = harness.request(SHA, runners: [ "codebuild" ]).first
    harness.wait(first)
    assert_equal [ "codebuild:p:b2" ], harness.request(SHA, runners: [ "codebuild" ])
    harness.wait(first)
    assert_equal "codebuild:p:b2", CfRemote::Lease.new(@store, now: -> { @now }).held("gate-codebuild")["run_ref"]
    assert_match(/not held by codebuild:p:b1; left in place/, @out.string)
  end

  def test_wait_twice_charges_once
    @exec.responses["codebuild batch-get-builds"] = { "builds" => [ build("SUCCEEDED", 600) ] }
    harness.wait("codebuild:p:b1")
    harness.wait("codebuild:p:b1")
    row = CfRemote::Ledger.new(@store).read("2026-12")["gate"]
    assert_equal 1, row["attempts"].size
    assert_in_delta 0.2, row["usd"]
    assert_match(/already charged/, @out.string)
  end

  # A second waiter commits the same run between this waiter's read and its
  # conditional write; the retry sees the run recorded and adds nothing.
  def test_concurrent_waiters_charge_once
    ledger = CfRemote::Ledger.new(@store)
    entry = { "run_ref" => "codebuild:p:b1", "runner" => "codebuild", "seconds" => 600, "usd" => 0.2 }
    store = @store
    raced = false
    store.define_singleton_method(:put) do |key, hash, **kw|
      unless raced
        raced = true
        CfRemote::Ledger.new(self).complete(month: "2026-12", channel: "gate", entry: entry)
      end
      super(key, hash, **kw)
    end
    refute ledger.complete(month: "2026-12", channel: "gate", entry: entry)
    row = ledger.read("2026-12")["gate"]
    assert_equal 1, row["attempts"].size
    assert_in_delta 0.2, row["usd"]
  end

  def test_ledger_update_retries_on_conflict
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
    ledger.complete(month: "2026-12", channel: "gate", entry: { "run_ref" => "x", "usd" => 0.5 })
    assert_in_delta 1.5, ledger.spent("2026-12", now: @now)
    assert_equal %w[gate urgent], ledger.read("2026-12").keys.sort
  end
end
