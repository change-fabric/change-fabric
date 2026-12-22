# frozen_string_literal: true

require 'json'
require 'socket'
require 'time'
require 'yaml'
require_relative 'pulse_store'
require_relative 'sns_publisher'
require_relative 'supervisor_alerts'
require_relative 'supervisor_core'

# The supervisor's email: its words, its config file and its rate limit. The
# mail names a project, this Mac, a problem and a time, never session content.
#
# Config is ~/.claude/cf/supervisor.yml:
#   sns:
#     topic_arn: <topic ARN>
#     region: <region>
#     keychain_service: cf-supervisor-sns   # optional
class SupervisorNotify
  KEYCHAIN_SERVICE = 'cf-supervisor-sns'
  SUBJECT_MAX = 99
  PROJECT_MAX = 60
  # A folder name that is an id, an address or a key, or that a host gave an
  # agent's worktree.
  UNFIT = /@|\h{8}-\h{4}-|\A(?:agent|wf)[-_](?=[\w-]*\d)|\A(?:gh[a-z]_|github_pat_|sk-|xox|hf_|A[KS]IA)|\d+(?:\.\d+){3}|\d{3}-\d{3}-\d{4}|(?<![A-Za-z0-9])(?=[A-Za-z]*\d)(?=\d*[A-Za-z])[A-Za-z0-9]{10,}|\d{6,}|[A-Za-z0-9]{24,}/i
  # [subject, what happened, what to do] for each problem.
  WORDS = {
    'stall' => [ 'An agent may be stuck in %<project>s',
                 '%<who>s in %<project>s on %<mac>s has stopped making progress.',
                 'Open that session to see whether it is waiting for you, and send it a message to get it going again.' ],
    'unreadable' => [ 'Cannot check an agent in %<project>s',
                      "The supervisor on %<mac>s could not read an agent's activity in %<project>s, so it cannot tell whether that agent is working or stuck.",
                      'Open the session on that Mac to check. If it is working, you can ignore this email.' ]
  }.freeze
  OTHER = [ 'A problem in %<project>s',
            'The supervisor on %<mac>s found a problem in %<project>s.',
            'Open the sessions of that project on that Mac to check them.' ].freeze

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

  def initialize(publisher: self.class.publisher, now: Time.now, mac: Socket.gethostname)
    @publisher = publisher
    @mac = plain(mac.sub(/\.local\z/, ''), 'this Mac')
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

      result = @publisher.publish(**words(entry), timeout_s: timeout_s)
      sent[slot] = @now.utc.iso8601 if result.sent?
      result.sent? ? 'sent' : "#{result.status} (#{result.reason})"
    end
  end

  private

  # One mail per session and problem kind in each longest backoff step (55 minutes).
  def min_gap = SupervisorCore.next_delay(99)

  def words(entry)
    facts = { project: project(entry['project']), mac: @mac, who: entry['subject'] == 'main' ? 'The main agent' : 'A background agent' }
    subject, happened, action = WORDS.fetch(entry['kind'], OTHER).map { |text| format(text, facts) }
    { subject: subject[0, SUBJECT_MAX], body: "#{happened}\n\n#{action}\n\nSeen at #{local_time}.\n" }
  end

  def project(name)
    clean = plain(name, 'unknown')
    return 'an unknown project' if clean == 'unknown'

    clean.match?(UNFIT) ? 'a project with a private name' : clean[0, PROJECT_MAX]
  end

  # SNS takes a subject of printable ASCII on one line.
  def plain(text, missing)
    clean = text.to_s.dup.force_encoding('UTF-8').scrub('?').gsub(/[^\x20-\x7E]/, '?').strip
    clean.empty? ? missing : clean
  end

  def local_time
    at = @now.getlocal
    at.strftime("%-I:%M %p #{at.zone || at.strftime('%:z')} on %A, %B %-d, %Y")
  end

  def sent_path = File.join(SupervisorAlerts.root, 'emails.json')
end
