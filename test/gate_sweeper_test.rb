# frozen_string_literal: true

require "minitest/autorun"
require_relative "../compute/infra/modules/sweeper/lambda/sweeper"

# The sweeper handler against fake AWS clients.
class GateSweeperTest < Minitest::Test
  Tag = Struct.new(:key, :value)
  Page = Struct.new(:projects, :next_token, keyword_init: true)
  Projects = Struct.new(:projects)
  Project = Struct.new(:name, :tags)
  Ids = Struct.new(:ids)
  Builds = Struct.new(:builds)
  Build = Struct.new(:id, :build_status, :start_time)
  Reservations = Struct.new(:reservations, :next_token)
  Reservation = Struct.new(:instances)
  Instance = Struct.new(:instance_id, :launch_time)
  Groups = Struct.new(:auto_scaling_groups)
  Group = Struct.new(:auto_scaling_group_name, :desired_capacity, :min_size)

  NOW = Time.utc(2026, 12, 10, 9, 0, 0)
  ENV_VARS = { "PROJECT_TAG" => "changefabric-compute", "INVOKER_ROLE_NAME" => "cf-remote-invoker",
               "DENY_POLICY_ARN" => "arn:aws:iam::1:policy/cf-remote-deny", "METRIC_NAMESPACE" => "ChangeFabric/Compute",
               "AGE_METRIC_NAME" => "OldestResourceAgeHours" }.freeze

  class Recorder
    attr_reader :calls

    def initialize(responses = {})
      @responses = responses
      @calls = []
    end

    def method_missing(name, **args)
      @calls << [ name, args ]
      response = @responses[name]
      response.respond_to?(:call) ? response.call(args) : response
    end

    def respond_to_missing?(*) = true
  end

  def tagged = [ Tag.new("Project", "changefabric-compute") ]

  def clients(projects: [], builds: [], instances: [], groups: [])
    codebuild = Recorder.new(
      list_projects: Page.new(projects: projects.map(&:name), next_token: nil),
      batch_get_projects: ->(args) { Projects.new(projects.select { |p| args[:names].include?(p.name) }) },
      list_builds_for_project: Ids.new(builds.map(&:id)),
      batch_get_builds: Builds.new(builds)
    )
    { codebuild: codebuild,
      ec2: Recorder.new(describe_instances: Reservations.new([ Reservation.new(instances) ], nil)),
      autoscaling: Recorder.new(describe_auto_scaling_groups: Groups.new(groups)),
      cloudwatch: Recorder.new, iam: Recorder.new }
  end

  def sweep(fakes, event = { "source" => "schedule" })
    CfRemoteSweeper::Sweep.new(**fakes, env: ENV_VARS, now: NOW).run(event)
  end

  def test_tears_down_tagged_builds_instances_and_groups
    fakes = clients(
      projects: [ Project.new("cf-gate-full-suite", tagged), Project.new("other", [ Tag.new("Project", "else") ]) ],
      builds: [ Build.new("b1", "IN_PROGRESS", NOW - 1800), Build.new("b0", "SUCCEEDED", NOW - 90_000) ],
      instances: [ Instance.new("i-1", NOW - 7200) ],
      groups: [ Group.new("cf-gate-ec2", 1, 0), Group.new("idle", 0, 0) ]
    )
    report = sweep(fakes)

    assert_equal [ "b1" ], report["builds_stopped"]
    assert_equal [ "i-1" ], report["instances_terminated"]
    assert_equal [ "cf-gate-ec2" ], report["groups_zeroed"]
    assert_equal 2.0, report["oldest_age_hours"]
    refute report["killswitch"]
    assert_includes fakes[:codebuild].calls, [ :stop_build, { id: "b1" } ]
    assert_equal [ [ :batch_get_projects, { names: %w[cf-gate-full-suite other] } ] ], fakes[:codebuild].calls.select { |c| c[0] == :batch_get_projects }
    assert_equal [ :list_builds_for_project, { project_name: "cf-gate-full-suite", sort_order: "DESCENDING" } ], fakes[:codebuild].calls.find { |c| c[0] == :list_builds_for_project }
    assert_includes fakes[:ec2].calls, [ :terminate_instances, { instance_ids: [ "i-1" ] } ]
    assert_includes fakes[:autoscaling].calls, [ :update_auto_scaling_group, { auto_scaling_group_name: "cf-gate-ec2", min_size: 0, desired_capacity: 0 } ]
    assert_empty fakes[:iam].calls
  end

  def test_filters_instances_by_project_tag_and_live_state
    fakes = clients
    sweep(fakes)
    filters = fakes[:ec2].calls.first[1][:filters]
    assert_includes filters, { name: "tag:Project", values: [ "changefabric-compute" ] }
    assert_includes filters, { name: "instance-state-name", values: %w[pending running stopping stopped] }
    assert_equal [ { name: "tag:Project", values: [ "changefabric-compute" ] } ], fakes[:autoscaling].calls.first[1][:filters]
  end

  def test_nothing_running_terminates_nothing_and_reports_zero_age
    fakes = clients
    report = sweep(fakes)
    assert_empty report["instances_terminated"]
    refute(fakes[:ec2].calls.any? { |c| c[0] == :terminate_instances })
    metric = fakes[:cloudwatch].calls.first
    assert_equal :put_metric_data, metric[0]
    assert_equal "ChangeFabric/Compute", metric[1][:namespace]
    assert_equal [ { metric_name: "OldestResourceAgeHours", value: 0.0, unit: "None" } ], metric[1][:metric_data]
  end

  def test_age_reports_a_resource_older_than_a_day
    report = sweep(clients(instances: [ Instance.new("i-old", NOW - (26 * 3600)) ]))
    assert_equal 26.0, report["oldest_age_hours"]
  end

  def test_budget_message_engages_the_kill_switch_before_teardown
    fakes = clients(instances: [ Instance.new("i-1", NOW - 60) ])
    report = sweep(fakes, { "Records" => [ { "EventSource" => "aws:sns", "Sns" => { "Message" => "budget" } } ] })
    assert report["killswitch"]
    assert_equal [ [ :attach_role_policy, { role_name: "cf-remote-invoker", policy_arn: "arn:aws:iam::1:policy/cf-remote-deny" } ] ], fakes[:iam].calls
    assert_equal [ "i-1" ], report["instances_terminated"]
  end

  def test_scheduled_run_never_touches_iam
    fakes = clients
    sweep(fakes, { "source" => "schedule" })
    assert_empty fakes[:iam].calls
  end
end
