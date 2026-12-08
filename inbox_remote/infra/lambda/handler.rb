# frozen_string_literal: true

require 'json'
# build.sh copies the signer into shared/; in a checkout it is read in place.
if File.exist?(File.join(__dir__, 'shared', 'signer.rb'))
  require_relative 'shared/signer'
else
  require_relative '../../../scripts/inbox_remote/signer'
end
require_relative 'store'
require_relative 'inbox'

# Lambda entry for the function URL. Reads one signing secret per party from
# Secrets Manager at cold start.
#
#   INBOX_TABLE          DynamoDB table name
#   INBOX_TOKEN_SECRETS  comma list of party=secret-id
#   INBOX_POLICY         JSON allow-list ({"read":{},"doc_write":{}}); empty is open
#
# A party whose secret has no value yet simply cannot sign in. Rotating a
# secret needs a cold start: the onboarding script touches the function
# configuration for that.
def handler(event:, context:)
  inbox_app.call(event)
end

def inbox_app
  $inbox_app ||= InboxApp.new(store: DynamoStore.new(table: ENV.fetch('INBOX_TABLE')),
                              secrets: load_party_secrets(ENV.fetch('INBOX_TOKEN_SECRETS', '')),
                              policy: InboxApp::Policy.new(ENV.fetch('INBOX_POLICY', '')))
end

def parse_secret_ids(text)
  text.split(',').map(&:strip).reject(&:empty?).to_h do |pair|
    party, id = pair.split('=', 2)
    raise ArgumentError, "INBOX_TOKEN_SECRETS: bad entry #{pair.inspect}" if party.to_s.empty? || id.to_s.empty?

    [ party, id ]
  end
end

def load_party_secrets(text, client: nil)
  ids = parse_secret_ids(text)
  client ||= begin
    require 'aws-sdk-secretsmanager'
    Aws::SecretsManager::Client.new
  end
  ids.each_with_object({}) do |(party, id), out|
    out[party] = client.get_secret_value(secret_id: id).secret_string.to_s.strip
  rescue StandardError
    puts JSON.generate(msg: 'token secret unavailable', party: party)
  end
end
