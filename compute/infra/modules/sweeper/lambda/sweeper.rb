# frozen_string_literal: true

require "json"

# Tears down every compute resource tagged with the project: stops running
# CodeBuild builds, terminates instances, and sets Auto Scaling groups to zero.
# Runs daily from EventBridge Scheduler. A message from the budget stop topic
# also attaches the deny policy to the invoker role first, so nothing new can
# launch. Reports the age of the oldest resource it found before teardown.
module CfRemoteSweeper
  LIVE_INSTANCE_STATES = %w[pending running stopping stopped].freeze
  BATCH = 100

  class Sweep
    def initialize(codebuild:, ec2:, autoscaling:, cloudwatch:, iam:, env:, now: Time.now.utc)
      @codebuild = codebuild
      @ec2 = ec2
      @autoscaling = autoscaling
      @cloudwatch = cloudwatch
      @iam = iam
      @tag = env.fetch("PROJECT_TAG")
      @env = env
      @now = now
    end

    def run(event)
      killswitch = budget_stop?(event)
      engage_killswitch if killswitch
      builds = running_builds
      instances = live_instances
      age = oldest_age_hours(builds.map(&:start_time) + instances.map(&:launch_time))
      report = {
        "killswitch" => killswitch,
        "builds_stopped" => stop_builds(builds),
        "instances_terminated" => terminate(instances),
        "groups_zeroed" => zero_groups,
        "oldest_age_hours" => age
      }
      put_age(age)
      report
    end

    private

    def budget_stop?(event)
      Array(event["Records"]).any? { |record| record["EventSource"] == "aws:sns" }
    end

    def engage_killswitch
      @iam.attach_role_policy(role_name: @env.fetch("INVOKER_ROLE_NAME"), policy_arn: @env.fetch("DENY_POLICY_ARN"))
    end

    def tagged?(tags)
      Array(tags).any? { |tag| tag.key == "Project" && tag.value == @tag }
    end

    def tagged_projects
      names = []
      token = nil
      loop do
        page = @codebuild.list_projects(next_token: token)
        names.concat(page.projects)
        token = page.next_token
        break unless token
      end
      names.each_slice(BATCH).flat_map do |slice|
        @codebuild.batch_get_projects(names: slice).projects.select { |project| tagged?(project.tags) }.map(&:name)
      end
    end

    def running_builds
      tagged_projects.flat_map do |name|
        ids = @codebuild.list_builds_for_project(project_name: name, sort_order: "DESCENDING").ids
        next [] if ids.empty?

        @codebuild.batch_get_builds(ids: ids.first(BATCH)).builds.select { |build| build.build_status == "IN_PROGRESS" }
      end
    end

    def stop_builds(builds)
      builds.map do |build|
        @codebuild.stop_build(id: build.id)
        build.id
      end
    end

    def live_instances
      filters = [ { name: "tag:Project", values: [ @tag ] }, { name: "instance-state-name", values: LIVE_INSTANCE_STATES } ]
      instances = []
      token = nil
      loop do
        page = @ec2.describe_instances(filters: filters, next_token: token)
        page.reservations.each { |reservation| instances.concat(reservation.instances) }
        token = page.next_token
        break unless token
      end
      instances
    end

    def terminate(instances)
      ids = instances.map(&:instance_id)
      @ec2.terminate_instances(instance_ids: ids) unless ids.empty?
      ids
    end

    def zero_groups
      groups = @autoscaling.describe_auto_scaling_groups(filters: [ { name: "tag:Project", values: [ @tag ] } ]).auto_scaling_groups
      groups.filter_map do |group|
        next if group.desired_capacity.zero? && group.min_size.zero?

        @autoscaling.update_auto_scaling_group(auto_scaling_group_name: group.auto_scaling_group_name, min_size: 0, desired_capacity: 0)
        group.auto_scaling_group_name
      end
    end

    def oldest_age_hours(times)
      return 0.0 if times.empty?

      ((@now - times.compact.min) / 3600.0).round(2)
    end

    def put_age(age)
      @cloudwatch.put_metric_data(namespace: @env.fetch("METRIC_NAMESPACE"),
                                  metric_data: [ { metric_name: @env.fetch("AGE_METRIC_NAME"), value: age, unit: "None" } ])
    end
  end

  # Lambda entry point: sweeper.CfRemoteSweeper::Handler.process
  class Handler
    def self.process(event:, context:) # rubocop:disable Lint/UnusedMethodArgument
      require "aws-sdk-codebuild"
      require "aws-sdk-ec2"
      require "aws-sdk-autoscaling"
      require "aws-sdk-cloudwatch"
      require "aws-sdk-iam"
      report = Sweep.new(codebuild: Aws::CodeBuild::Client.new, ec2: Aws::EC2::Client.new,
                         autoscaling: Aws::AutoScaling::Client.new, cloudwatch: Aws::CloudWatch::Client.new,
                         iam: Aws::IAM::Client.new, env: ENV).run(event)
      puts JSON.generate(report)
      report
    end
  end
end
