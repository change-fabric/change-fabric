# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "tmpdir"
require "fileutils"
require_relative "../scripts/sns_publisher"

class SnsPublisherTest < Minitest::Test
  ID = "AKIAEXAMPLEEXAMPLE00"
  SECRET = "fake/secret+value"
  TOPIC = "arn:aws:sns:us-east-1:000000000000:example"

  def setup
    @bin = Dir.mktmpdir
    FileUtils.touch(File.join(@bin, "aws"))
    FileUtils.chmod(0o755, File.join(@bin, "aws"))
    @calls = []
    @keychain = [ "#{ID}:#{SECRET}\n", "", 0 ]
    @aws = [ '{"MessageId":"m"}', "", 0 ]
  end

  def teardown = FileUtils.remove_entry(@bin)

  def publisher(**overrides)
    runner = lambda do |env, argv, timeout:|
      raise "no timeout" unless timeout.positive?
      next @keychain if argv.first == "security"

      request = argv.find { |arg| arg.start_with?("file://") }&.delete_prefix("file://")
      @calls << { env: env, argv: argv, request: request && JSON.parse(File.read(request)), path: request,
                  mode: request && File.stat(request).mode & 0o777 }
      @aws
    end
    SnsPublisher.new(topic_arn: TOPIC, region: "us-east-1", keychain_service: "svc", path: @bin, runner: runner, **overrides)
  end

  def publish(subject: "Hello", body: "text", **) = publisher(**).publish(subject: subject, body: body)

  def test_sent_request_carries_the_message_and_the_key_only_in_the_environment
    result = publish(body: "file:///etc/hosts")
    assert_predicate result, :sent?
    assert_nil result.reason
    call = @calls.fetch(0)
    assert_equal %w[aws sns publish], call[:argv].first(3)
    assert_equal({ "TopicArn" => TOPIC, "Subject" => "Hello", "Message" => "file:///etc/hosts" }, call[:request])
    assert_equal 0o600, call[:mode]
    refute File.exist?(call[:path])
    assert_equal [ ID, SECRET ], call[:env].values_at("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY")
    assert_nil call[:env].fetch("AWS_PROFILE")
    refute_match(/#{Regexp.escape(SECRET)}|#{ID}|etc.hosts/, call[:argv].join(" "))
  end

  def test_each_missing_setting_is_unconfigured_and_calls_nothing
    { topic_arn: "missing_topic_arn", region: "missing_region", keychain_service: "missing_keychain_service" }.each do |key, reason|
      assert_equal [ :unconfigured, reason ], publish(key => nil).to_h.values
    end
    assert_equal [ :unconfigured, "aws_cli_missing" ], publish(path: "/nonexistent").to_h.values
    [ [ "", "not found", 44 ], [ "just-a-secret", "", 0 ] ].each do |keychain|
      @keychain = keychain
      assert_equal [ :unconfigured, "no_credentials" ], publish.to_h.values
    end
    assert_empty @calls
  end

  def test_failures_return_a_code_and_never_cli_output
    { [ "", "\nAn error occurred (AuthorizationError) when calling Publish: #{SECRET}", 254 ] => "AuthorizationError",
      [ "", "boom #{SECRET}", 255 ] => "aws_exit_255", [ "", "", nil ] => "timeout" }.each do |response, reason|
      @aws = response
      result = publish
      assert_equal [ :failed, reason ], result.to_h.values
      refute_includes result.inspect, SECRET
    end
  end

  def test_a_raising_runner_becomes_a_failed_result
    runner = ->(*, **) { raise Errno::EIO, SECRET }
    assert_equal [ :failed, "Errno::EIO" ], publish(runner: runner).to_h.values
  end

  def test_the_subject_is_made_valid_for_sns
    publish(subject: "caf\u00e9\nBcc: x#{'y' * 200}")
    subject = @calls.last[:request]["Subject"]
    assert_match(/\Acaf\? Bcc: xy+\z/, subject)
    assert_equal 99, subject.size
    assert_equal [ :failed, "invalid_subject" ], publish(subject: "\n").to_h.values
    assert_equal [ :failed, "invalid_body" ], publish(body: nil).to_h.values
  end

  def test_the_object_never_holds_the_key
    subject = publisher
    subject.publish(subject: "a", body: "b")
    refute_includes subject.inspect, SECRET
  end

  def test_subscription_states
    { %w[arn:aws:sns:x] => "confirmed", %w[arn:aws:sns:x PendingConfirmation] => "pending", [] => "none" }.each do |arns, state|
      @aws = [ JSON.generate("Subscriptions" => arns.map { |arn| { "SubscriptionArn" => arn } }), "", 0 ]
      assert_equal state, publisher.subscription_state
    end
    @aws = [ "", "An error occurred (AuthorizationError) when", 254 ]
    assert_equal "unknown (AuthorizationError)", publisher.subscription_state
    publisher.subscription_state(profile: "admin")
    assert_equal [ "admin", false ], [ @calls.last[:env]["AWS_PROFILE"], @calls.last[:env].key?("AWS_ACCESS_KEY_ID") ]
  end

  def test_the_real_runner_reports_output_exit_and_timeout
    assert_equal [ "hi", "", 3 ], SnsPublisher.run({ "X" => "hi" }, [ "/bin/sh", "-c", 'printf %s "$X"; exit 3' ], timeout: 10)
    assert_nil SnsPublisher.run({}, [ "/bin/sh", "-c", "sleep 30" ], timeout: 0.1).last
  end

  # A locked Keychain asks for a password nobody types, or refuses.
  def test_a_keychain_that_does_not_answer_is_a_failure_not_a_missing_key
    { [ "", "", nil ] => "keychain_timeout", [ "", "", 36 ] => "keychain_exit_36" }.each do |response, reason|
      @keychain = response
      assert_equal [ :failed, reason ], publish.to_h.values
    end
    refute_predicate publisher, :credentials?
  end

  def test_a_host_without_a_keychain_is_unconfigured
    assert_equal [ :unconfigured, "no_keychain" ], publish(runner: ->(*, **) { raise Errno::ENOENT }).to_h.values
  end

  def test_one_send_stays_within_the_time_it_is_given
    given = []
    runner = lambda do |_env, argv, timeout:|
      given << timeout
      argv.first == "security" ? @keychain : @aws
    end
    publisher(runner: runner).publish(subject: "s", body: "b", timeout_s: 7)
    assert given.all? { |timeout| timeout <= 7 }, given.inspect
    assert_equal [ :failed, "timeout" ], publisher.publish(subject: "s", body: "b", timeout_s: 0).to_h.values
  end

  def test_a_grandchild_that_keeps_the_pipe_open_does_not_outlast_the_timeout
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_equal [ "", "", nil ], SnsPublisher.run({}, [ "sh", "-c", "sleep 30 & exit 0" ], timeout: 1)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    assert_equal [ "hi\n", "", 0 ], SnsPublisher.run({}, %w[echo hi], timeout: 10)
  end
end
