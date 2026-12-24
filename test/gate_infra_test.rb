# frozen_string_literal: true

require "minitest/autorun"

# Static checks on the gate/infra root and the compute modules it uses: the
# cap, the kill switch, the daily sweep, tagging, the backend and the profile.
class GateInfraTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  GATE = File.join(ROOT, "gate/infra")
  MODULES = File.join(ROOT, "compute/infra/modules")

  def read(dir, name)
    File.read(File.join(dir, name))
  end

  def all_tf
    Dir[File.join(GATE, "*.tf")] + Dir[File.join(MODULES, "**/*.tf")]
  end

  def variable_default(name)
    block = read(GATE, "variables.tf")[/variable "#{name}" \{.*?\n\}\n/m]
    refute_nil block, "variable #{name} missing"
    block
  end

  def test_planned_limits_are_100_for_december_then_30
    limits = variable_default("planned_limits_usd").scan(/"(\d{4}-\d{2}-01)" = (\d+)/).to_h
    assert_equal "100", limits.delete("2026-12-01")
    assert_equal 11, limits.size
    assert(limits.values.all?("30"), "every month after December is capped at 30: #{limits}")
    assert_equal "2027-01-01", limits.keys.min
  end

  def test_cap_budget_uses_planned_limits_and_the_project_tag
    main = read(File.join(MODULES, "budget_killswitch"), "main.tf")
    cap = main[/resource "aws_budgets_budget" "cap" \{.*?\n\}\n/m]
    assert_match(/dynamic "planned_limit"/, cap)
    refute_match(/limit_amount/, cap)
    assert_includes cap, "user:Project$${var.project_tag}"
    assert_match(/budget_killswitch"\n\n?\s*name_prefix\s*= "cf-remote"\n\s*project_tag\s*= "changefabric-compute"/, read(GATE, "budget.tf"))
  end

  def test_target_and_operating_stop
    assert_match(/default\s*= 10\b/, variable_default("target_usd"))
    assert_match(/default\s*= 10\b/, variable_default("operating_daily_usd"))
    assert_match(/default\s*= 50\b/, variable_default("operating_monthly_usd"))
    main = read(File.join(MODULES, "budget_killswitch"), "main.tf")
    assert_match(/time_unit\s*= "DAILY"/, main[/resource "aws_budgets_budget" "operating_daily" \{.*?\n\}\n/m])
    %w[operating_daily operating_monthly].each do |name|
      block = main[/resource "aws_budgets_budget" "#{name}" \{.*?\n\}\n/m]
      assert_includes block, "aws_sns_topic.stop.arn", "#{name} must alert the stop topic"
    end
  end

  def test_deny_policy_covers_every_launch_action
    main = read(File.join(MODULES, "budget_killswitch"), "main.tf")
    actions = main[/launch_actions\s*= \[(.*?)\]/, 1]
    %w[codebuild:StartBuild autoscaling:SetDesiredCapacity ecs:RunTask].each do |action|
      assert_includes actions, %("#{action}")
    end
    deny = main[/data "aws_iam_policy_document" "deny" \{.*?\n\}\n/m]
    assert_match(/effect\s*= "Deny"/, deny)
    assert_match(/actions\s*= local.launch_actions/, deny)
  end

  def test_budget_action_attaches_the_deny_policy_automatically_at_100_percent
    action = read(File.join(MODULES, "budget_killswitch"), "main.tf")[/resource "aws_budgets_budget_action" "cap" \{.*?\n\}\n/m]
    assert_match(/action_type\s*= "APPLY_IAM_POLICY"/, action)
    assert_match(/approval_model\s*= "AUTOMATIC"/, action)
    assert_match(/action_threshold_value = 100/, action)
    assert_match(/policy_arn = aws_iam_policy.deny.arn/, action)
  end

  def test_daily_sweep_runs_at_three_chicago_time
    schedule = read(GATE, "schedule.tf")
    assert_match(/schedule_expression\s*= "cron\(0 3 \* \* \? \*\)"/, schedule)
    assert_match(/schedule_timezone\s*= "America\/Chicago"/, schedule)
    assert_match(/channels\s*= \["deferred", "urgent", "gate"\]/, schedule)
    sweeper = read(File.join(MODULES, "sweeper"), "main.tf")
    assert_match(/schedule_expression_timezone = var.schedule_timezone/, sweeper)
    assert_match(/protocol\s*= "lambda"/, sweeper)
  end

  def test_alarms_cover_resource_age_and_sweeper_errors
    alarm = read(GATE, "alarm.tf")
    assert_match(/threshold\s*= 24\n/, alarm)
    assert_match(/metric_name\s*= "Errors"/, alarm)
  end

  def test_every_resource_is_tagged_through_default_tags
    providers = read(GATE, "providers.tf")
    { "Project" => "changefabric-compute", "Channel" => "gate", "Root" => "gate/infra", "ManagedBy" => "terraform" }.each do |key, value|
      assert_match(/#{key}\s*= "#{Regexp.escape(value)}"/, providers)
    end
    providers_elsewhere = all_tf.reject { |f| f.end_with?("gate/infra/providers.tf") }.select { |f| File.read(f).match?(/^provider "/) }
    assert_empty providers_elsewhere, "a second provider block would skip default_tags"
    explicit_off = all_tf.select { |f| File.read(f).match?(/tags\s*=\s*\{\s*\}/) }
    assert_empty explicit_off
  end

  def test_profile_account_and_backend_are_pinned
    providers = read(GATE, "providers.tf")
    assert_match(/profile\s*= "change-fabric"/, providers)
    assert_match(/allowed_account_ids = \[var.account_id\]/, providers)
    assert_match(/default\s*= "554340864373"/, variable_default("account_id"))
    backend = read(GATE, "backend.tf")
    assert_match(/bucket\s*= "changefabric-tfstate-554340864373"/, backend)
    assert_match(%r{key\s*= "gate/terraform.tfstate"}, backend)
    assert_match(/profile\s*= "change-fabric"/, backend)
    all_tf.each { |f| refute_match(/prod/i, File.read(f)[/profile\s*=.*$/].to_s, f) }
  end

  def test_no_ingress_and_no_compute_runners_yet
    text = all_tf.map { |f| File.read(f) }.join
    refute_match(/ingress/, text)
    refute_match(/aws_security_group|aws_instance|aws_autoscaling_group|aws_codebuild_project|aws_launch_template/, text)
  end

  def test_bucket_is_private_and_expires_reports
    s3 = read(File.join(MODULES, "lease_ledger"), "main.tf")
    %w[block_public_acls block_public_policy ignore_public_acls restrict_public_buckets].each do |flag|
      assert_match(/#{flag}\s*= true/, s3)
    end
    assert_match(/prefix = "reports\/"/, s3)
    assert_match(/report_expiry_days = 30/, read(GATE, "s3.tf"))
    assert_includes read(GATE, "s3.tf"), "changefabric-gate-${data.aws_caller_identity.current.account_id}"
  end

  def test_sweeper_may_only_touch_tagged_resources
    sweeper = read(File.join(MODULES, "sweeper"), "main.tf")
    %w[StopBuilds TerminateTagged ZeroTaggedGroups].each do |sid|
      block = sweeper[/sid\s*= "#{sid}".*?\n  \}\n/m]
      assert_match(/ResourceTag\/Project/, block, sid)
    end
    kill = sweeper[/sid\s*= "KillSwitch".*?\n  \}\n/m]
    assert_match(/iam:PolicyARN/, kill)
  end

  def test_account_budget_includes_the_compute_tag
    assert_includes File.read(File.join(ROOT, "account/infra/main.tf")), %("changefabric-compute")
  end
end
