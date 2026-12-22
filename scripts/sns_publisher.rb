# frozen_string_literal: true

require 'json'
require 'open3'
require 'tempfile'

# Publishes one message to an SNS topic with the AWS CLI. The caller injects the
# topic, region and the Keychain service that holds the access key; nothing here
# knows what the message is about. Every outcome is a Result: no method raises,
# logs, or puts a secret in argv, a reason or an ivar.
#
# The Keychain item's password is `ACCESS_KEY_ID:SECRET_ACCESS_KEY`. It reaches
# the CLI only through the child's environment.
class SnsPublisher
  # status: :sent, :unconfigured or :failed. reason: nil when sent, otherwise a
  # short code (an AWS error code, `timeout`, `no_credentials`), never CLI output.
  Result = Data.define(:status, :reason) do
    def sent? = status == :sent
    def unconfigured? = status == :unconfigured
    def failed? = status == :failed
  end

  # Raised internally and turned into a Result.
  class Unconfigured < StandardError; end
  class Failed < StandardError; end

  KEY = /\A([A-Z0-9]{16,128}):(\S+)\z/
  SUBJECT_MAX = 99
  TIMEOUT_S = 30
  NO_ITEM = 44 # errSecItemNotFound, as `security` exits
  CLI_LIMITS = %w[--cli-connect-timeout 5 --cli-read-timeout 10].freeze

  # `runner` is call(env, argv, timeout:) returning [stdout, stderr, exit
  # code], with a nil exit code on a timeout.
  def initialize(topic_arn:, region:, keychain_service:, path: ENV.fetch('PATH', ''), runner: self.class.method(:run))
    @topic_arn = topic_arn.to_s
    @region = region.to_s
    @service = keychain_service.to_s
    @path = path
    @runner = runner
  end

  # The request goes in through a private temp file: a body in argv is visible
  # in `ps`, and the CLI would read a value such as `file:///etc/x` as a file to
  # send.
  # `timeout_s` bounds the whole send, the Keychain read included.
  def publish(subject:, body:, timeout_s: 2 * TIMEOUT_S)
    @deadline = clock + timeout_s
    result do
      subject = clean_subject(subject)
      raise Failed, 'invalid_subject' if subject.empty?
      raise Failed, 'invalid_body' if body.to_s.empty?

      env = key_env
      Tempfile.create('sns') do |file|
        file.write(JSON.generate('TopicArn' => @topic_arn, 'Subject' => subject, 'Message' => body.to_s))
        file.flush
        aws([ 'sns', 'publish', '--cli-input-json', "file://#{file.path}" ], env)
      end
      Result.new(status: :sent, reason: nil)
    end
  end

  # nil when topic, region and Keychain service are all given, else a reason.
  def config_problem
    { 'missing_topic_arn' => @topic_arn, 'missing_region' => @region, 'missing_keychain_service' => @service }
      .find { |_, value| value.empty? }&.first
  end

  def cli? = @path.split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, 'aws')) }

  def credentials?
    !@service.empty? && !key_env.nil?
  rescue StandardError
    false
  end

  # 'confirmed', 'pending', 'none', or 'unknown (<reason>)'. Listing needs
  # sns:ListSubscriptionsByTopic, which a publish-only key lacks, so a person
  # can name an AWS profile to check with instead.
  def subscription_state(profile: nil)
    problem = config_problem
    return "unknown (#{problem})" if problem

    env = profile ? { 'AWS_PROFILE' => profile } : key_env
    out = aws([ 'sns', 'list-subscriptions-by-topic', '--topic-arn', @topic_arn ], env)
    arns = JSON.parse(out).fetch('Subscriptions').map { |sub| sub.fetch('SubscriptionArn') }
    return 'none' if arns.empty?

    arns.all? { |arn| arn.start_with?('arn:') } ? 'confirmed' : 'pending'
  rescue Unconfigured, Failed => e
    "unknown (#{e.message})"
  rescue StandardError => e
    "unknown (#{e.class})"
  end

  def self.run(env, argv, timeout:)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    Open3.popen3(env, *argv, pgroup: true) do |input, output, error, waiter|
      readers = [ output, error ].map { |io| Thread.new { io.read } }
      input.close
      # The readers too: a child of the command can hold the pipes open.
      unless [ waiter, *readers ].all? { |thread| thread.join([ deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0 ].max) }
        Process.kill('KILL', -waiter.pid)
        readers.each(&:kill)
        next [ '', '', nil ]
      end
      [ *readers.map(&:value), waiter.value.exitstatus ]
    end
  end

  private

  def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # What one command may take: its own limit, or what is left of the send.
  def time_left
    left = @deadline ? [ TIMEOUT_S, @deadline - clock ].min : TIMEOUT_S
    left.positive? ? left : raise(Failed, 'timeout')
  end

  def result
    problem = config_problem
    raise Unconfigured, problem if problem

    yield
  rescue Unconfigured => e
    Result.new(status: :unconfigured, reason: e.message)
  rescue Failed => e
    Result.new(status: :failed, reason: e.message)
  rescue StandardError => e
    Result.new(status: :failed, reason: e.class.name)
  end

  # SNS takes a subject of printable ASCII, under 100 characters, on one line.
  def clean_subject(text)
    text.to_s.encode('US-ASCII', invalid: :replace, undef: :replace, replace: '?')
        .gsub(/[^\x20-\x7e]+/, ' ').strip[0, SUBJECT_MAX].to_s
  end

  # The key alone decides the identity: ambient profiles and config are off.
  # A Keychain that has no such item is a missing setting; one that is locked,
  # and so refuses or waits for a password, is a failure.
  def key_env
    begin
      out, _, code = @runner.call({}, [ 'security', 'find-generic-password', '-s', @service, '-w' ], timeout: time_left)
    rescue Errno::ENOENT
      raise Unconfigured, 'no_keychain'
    end
    raise Failed, code ? "keychain_exit_#{code}" : 'keychain_timeout' unless [ 0, NO_ITEM ].include?(code)

    id, secret = out.to_s.strip.match(KEY)&.captures
    raise Unconfigured, 'no_credentials' unless id

    { 'AWS_ACCESS_KEY_ID' => id, 'AWS_SECRET_ACCESS_KEY' => secret, 'AWS_SESSION_TOKEN' => nil, 'AWS_PROFILE' => nil,
      'AWS_CONFIG_FILE' => File::NULL, 'AWS_SHARED_CREDENTIALS_FILE' => File::NULL }
  end

  def aws(args, env)
    raise Unconfigured, 'aws_cli_missing' unless cli?

    out, err, code = @runner.call(env.merge('PATH' => @path, 'AWS_PAGER' => ''),
                                  [ 'aws', *args, '--region', @region, '--output', 'json', *CLI_LIMITS ],
                                  timeout: time_left)
    raise Failed, 'timeout' if code.nil?
    return out if code.zero?

    raise Failed, err.to_s[/An error occurred \((\w+)\)/, 1] || "aws_exit_#{code}"
  end
end
