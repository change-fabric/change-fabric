# frozen_string_literal: true

require 'json'
require 'time'
require 'yaml'
require_relative 'pulse_store'
require_relative 'sns_publisher'
require_relative 'supervisor_alerts'
require_relative 'supervisor_core'

# The supervisor's email: its words, its config file and its rate limit. The
# mail names a project, a problem kind and a time, never session content.
#
# Config is ~/.claude/cf/supervisor.yml:
#   sns:
#     topic_arn: <topic ARN>
#     region: <region>
#     keychain_service: cf-supervisor-sns   # optional
class SupervisorNotify
  KEYCHAIN_SERVICE = 'cf-supervisor-sns'

  def self.config_path = File.join(Pulse.root, 'supervisor.yml')

  # A missing or broken file reads as no config; the publisher names the gap.
  def self.config
    data = YAML.safe_load_file(config_path)
    sns = data['sns'] if data.is_a?(Hash)
    sns.is_a?(Hash) ? sns : {}
  rescue StandardError
    {}
  end

  def self.publisher(**)
    sns = config
    SnsPublisher.new(topic_arn: sns['topic_arn'], region: sns['region'],
                     keychain_service: sns['keychain_service'] || KEYCHAIN_SERVICE, **)
  end

  def initialize(publisher: self.class.publisher, now: Time.now)
    @publisher = publisher
    @now = now
  end

  # Returns a string for the scan log: sent, rate_limited, unconfigured
  # (<reason>) or failed (<reason>). Only a sent mail starts the rate limit, so
  # a failed one is tried again on the next scan.
  def call(entry, timeout_s: 60)
    slot = Pulse.sha([ entry['session'], entry['kind'] ].join("\0"))
    SupervisorAlerts.with_json(sent_path) do |sent|
      sent.select! { |_, at| @now - Time.parse(at) < min_gap }
      next 'rate_limited' if sent.key?(slot)

      result = @publisher.publish(subject: "cf supervisor: #{entry['project']} #{entry['kind']}", body: body(entry), timeout_s: timeout_s)
      sent[slot] = @now.utc.iso8601 if result.sent?
      result.sent? ? 'sent' : "#{result.status} (#{result.reason})"
    end
  end

  private

  # One mail per session and problem kind in each longest backoff step (55 minutes).
  def min_gap = SupervisorCore.next_delay(99)

  def body(entry) = "Project: #{entry['project']}\nProblem: #{entry['kind']}\nTime: #{@now.utc.iso8601}\n"

  def sent_path = File.join(SupervisorAlerts.root, 'emails.json')
end
