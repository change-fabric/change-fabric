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

  def mail(zone: "America/Chicago", **fields)
    old = ENV.fetch("TZ", nil)
    ENV["TZ"] = zone
    SupervisorNotify.new(publisher: @publisher, now: t(0), mac: "Studio.local").call(entry.merge(fields.transform_keys(&:to_s)))
    @publisher.sent.last
  ensure
    ENV["TZ"] = old
  end

  def test_a_stall_mail_says_what_where_when_and_what_to_do
    assert_equal({ subject: "An agent may be stuck in demo",
                   body: "A background agent in demo on Studio has stopped making progress.\n\n" \
                         "Open that session to see whether it is waiting for you, and send it a message to get it going again.\n\n" \
                         "Seen at 6:00 AM CST on Sunday, November 22, 2026.\n" }, mail)
    assert_match(/\AThe main agent in demo/, mail(session: "s2", subject: "main")[:body])
  end

  def test_an_unreadable_mail_of_an_unknown_project_still_reads_as_a_sentence
    sent = mail(kind: "unreadable", project: "unknown")
    assert_equal "Cannot check an agent in an unknown project", sent[:subject]
    assert_match(/on Studio could not read an agent's activity in an unknown project, so/, sent[:body])
  end

  def test_a_project_name_is_cut_and_hidden_when_it_is_an_id_or_an_address
    assert_equal "An agent may be stuck in #{'long-name-' * 6}", mail(project: "long-name-" * 9)[:subject]
    [ "agent-a1b2c3d4", "wf_1234-5", "0a1b2c3d-0000-4000-8000-000000000001", "jo@example.com", "ghp_abcdef0123456789", "k3x9w2q7r4", "123456789012", "AKIAABCDEFGHIJKLMNOP", "ghp_abcdefghijklmnop", "sk-proj-abcdef", "10.0.0.1", "212-555-0100" ].each_with_index do |name, at|
      sent = mail(session: "p#{at}", project: name)
      assert_equal "An agent may be stuck in a project with a private name", sent[:subject]
      refute_includes sent[:body], name
    end
    [ "change-fabric", "cf-inbox-v2", "agent-portal", "wf-engine", "widget_2026" ].each_with_index { |name, at| assert_includes mail(session: "q#{at}", project: name)[:subject], name }
    assert_includes mail(session: "r", project: "caf\xFF")[:subject], "caf?"
    assert_includes mail(session: "s", project: nil)[:subject], "an unknown project"
  end

  def test_no_mail_carries_an_id_a_line_or_a_subject_sns_refuses
    [ "stall", "unreadable", "something new" ].each do |kind|
      sent = mail(kind: kind, session: "SESSIONID", project: "caf\u00e9\n#{'x' * 200}")
      assert_match(/\A[\x20-\x7E]{1,99}\z/, sent[:subject])
      [ "SESSIONID", "agent-a", "LINE", "something new" ].each { |text| refute_includes sent.values.join, text }
    end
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
