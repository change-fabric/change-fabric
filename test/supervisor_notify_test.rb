# frozen_string_literal: true

require_relative "pulse_helper"
require_relative "../scripts/supervisor_notify"

class SupervisorNotifyTest < Minitest::Test
  include PulseHome

  # Records each publish and answers with `status`.
  class FakePublisher
    attr_reader :sent
    attr_accessor :status

    def initialize
      @sent = []
      @status = :sent
    end

    def publish(timeout_s:, **message)
      raise "no time limit" unless timeout_s.positive?

      @sent << message
      SnsPublisher::Result.new(status: status, reason: status == :sent ? nil : "why")
    end
  end

  def setup
    super
    @publisher = FakePublisher.new
  end

  def entry(session: "s1", kind: "stall", subject: "agent-a")
    { "session" => session, "kind" => kind, "subject" => subject, "project" => "demo", "line" => "LINE" }
  end

  def notify(minutes, **) = SupervisorNotify.new(publisher: @publisher, now: t(minutes)).call(entry(**))

  def test_the_mail_names_only_project_kind_and_time
    assert_equal "sent", notify(0)
    assert_equal [ { subject: "cf supervisor: demo stall", body: "Project: demo\nProblem: stall\nTime: 2026-11-22T12:00:00Z\n" } ], @publisher.sent
  end

  def test_one_mail_per_session_and_kind_each_55_minutes
    assert_equal %w[sent rate_limited rate_limited sent], [ 0, 5, 54, 55 ].map { |minute| notify(minute) }
    assert_equal "rate_limited", notify(56, subject: "agent-b")
    assert_equal "sent", notify(56, kind: "unreadable")
    assert_equal "sent", notify(56, session: "s2")
  end

  def test_a_mail_that_was_not_sent_is_tried_again
    @publisher.status = :unconfigured
    assert_equal "unconfigured (why)", notify(0)
    @publisher.status = :failed
    assert_equal "failed (why)", notify(5)
    @publisher.status = :sent
    assert_equal "sent", notify(10)
  end

  def test_config_is_read_from_the_user_file_and_a_bad_one_is_unconfigured
    [ nil, "- a\n", "sns: text\n", "a: [\n" ].each do |text|
      File.write(SupervisorNotify.config_path, text) if text
      assert_equal "missing_topic_arn", SupervisorNotify.publisher.config_problem
    end
    File.write(SupervisorNotify.config_path, "sns:\n  topic_arn: arn:x\n  region: us-east-1\n")
    assert_nil SupervisorNotify.publisher.config_problem
  end
end
