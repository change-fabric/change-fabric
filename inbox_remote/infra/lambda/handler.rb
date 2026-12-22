# frozen_string_literal: true

require 'json'
# build.sh copies what this needs of scripts/inbox_remote into shared/;
# in a checkout they are read in place.
if File.exist?(File.join(__dir__, 'shared', 'server.rb'))
  require_relative 'shared/server'
  require_relative 'shared/file_store'
else
  require_relative '../../../scripts/inbox_remote/server'
  require_relative '../../../scripts/inbox_remote/file_store'
end

# Lambda entry for the function URL. Reads one signing secret per party from
# Secrets Manager at cold start.
#
#   INBOX_TABLE          DynamoDB table name
#   INBOX_TOKEN_SECRETS  comma list of party=secret-id
#   INBOX_POLICY         JSON allow-list ({"read":{},"doc_write":{}}); empty is open
#   INBOX_PROJECT        the project the team mailboxes are named after
#   INBOX_OWNER          the person who owns the inbox
#   INBOX_SCOPED_READS   true: a party polls only its own mailboxes; needs a project
#   INBOX_FILES          true: file routes are on; needs a bucket, a project and an owner
#   INBOX_BUCKET         the file bucket
#   INBOX_TOPIC_ARN      SNS topic for the owner's email; empty sends none
#   INBOX_ALERT_BYTES, INBOX_HOLD_BYTES  the 24 hour thresholds
#
# A setting that is wrong stops the function from starting: it never falls
# back to a more open inbox.
#
# A party whose secret has no value yet simply cannot sign in. Rotating a
# secret needs a cold start: the onboarding script touches the function
# configuration for that.

# A poll skips messages younger than this; see InboxDynamoStore#initialize.
POLL_SETTLE_SECONDS = 2

def handler(event:, context:)
  inbox_app.call(event)
end

def inbox_app = $inbox_app ||= build_inbox_app(ENV)

def build_inbox_app(env, secrets: nil)
  project, owner, bucket, topic = env.values_at('INBOX_PROJECT', 'INBOX_OWNER', 'INBOX_BUCKET', 'INBOX_TOPIC_ARN').map { |v| v.to_s.strip }
  policy = InboxApp::Policy.new(env.fetch('INBOX_POLICY', ''), project: project, scoped: inbox_flag(env, 'INBOX_SCOPED_READS'))
  files = inbox_flag(env, 'INBOX_FILES')
  raise ArgumentError, 'INBOX_FILES needs INBOX_BUCKET, INBOX_PROJECT and INBOX_OWNER' if files && [ bucket, project, owner ].any?(&:empty?)

  InboxApp.new(store: InboxDynamoStore.new(table: env.fetch('INBOX_TABLE'), settle: POLL_SETTLE_SECONDS),
               secrets: secrets || load_party_secrets(env.fetch('INBOX_TOKEN_SECRETS', '')), policy: policy, owner: owner, limits: inbox_limits(env),
               bucket: (InboxFileStore.new(bucket: bucket) if files), mailer: (InboxOwnerNotice::Mailer.new unless topic.empty?), topic: topic)
end

def inbox_flag(env, name)
  case env[name].to_s.strip
  when 'true' then true
  when '', 'false' then false
  else raise ArgumentError, "#{name} must be true or false"
  end
end

def inbox_limits(env)
  standard = InboxFiles::Limits.new
  alert, hold = { 'INBOX_ALERT_BYTES' => standard.alert_bytes, 'INBOX_HOLD_BYTES' => standard.hold_bytes }.map do |name, default|
    text = env[name].to_s.strip
    text.empty? ? default : Integer(text, 10)
  end
  raise ArgumentError, 'INBOX_HOLD_BYTES must be at least INBOX_ALERT_BYTES, and both above 0' unless alert.positive? && hold >= alert

  InboxFiles::Limits.new(alert, hold)
end

def parse_secret_ids(text)
  text.split(',').map(&:strip).reject(&:empty?).to_h do |pair|
    party, id = pair.split('=', 2)
    raise ArgumentError, "INBOX_TOKEN_SECRETS: bad entry #{pair.inspect}" if party.to_s.empty? || id.to_s.empty?

    [ party, id ]
  end
end

def load_party_secrets(text, client: nil)
  # The server signs its own messages with this name, so nobody else may.
  ids = parse_secret_ids(text).reject { |party, _id| InboxRemote::Team.person(party) == InboxOwnerNotice::SENDER }
  client ||= begin
    require 'aws-sdk-secretsmanager'
    Aws::SecretsManager::Client.new
  end
  ids.each_with_object({}) do |(party, id), out|
    out[party] = client.get_secret_value(secret_id: id).secret_string.to_s.strip
  rescue StandardError => e
    # Only a secret with no value yet is skipped. Anything else (throttling,
    # a network error) raises, so the app is not memoized without that party
    # and the next invocation loads again.
    raise unless e.class.name.to_s.end_with?('ResourceNotFoundException')

    puts JSON.generate(msg: 'token secret unavailable', party: party)
  end
end
