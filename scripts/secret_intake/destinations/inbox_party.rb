# frozen_string_literal: true

require_relative '../../inbox_remote'
require_relative 'errors'

module SecretIntake
  module Destinations
    # Saves a staged value as a remote inbox party secret in the cf secret
    # store (InboxRemote::Config), then, when this machine is set up as that
    # party, asks the inbox who it is and prints only the party name it
    # returns. The value is never printed, logged or passed on argv.
    class InboxParty
      def initialize(client_factory: -> { ::InboxRemote::Client.new })
        @client_factory = client_factory
      end

      def push(name, value, party:)
        raise Invalid, "bad party name #{party}" unless party.to_s.match?(::InboxRemote::NAME)

        begin
          ::InboxRemote::Config.write_secret(party, value)
        rescue ::InboxRemote::Invalid => e
          raise Invalid, "#{e.message}; nothing saved"
        end
        [ "saved #{name} as the remote inbox secret for party #{party}", check(party) ]
      end

      private

      def check(party)
        configured = configured_party
        unless configured == party
          return "next: inbox_store.rb remote init --party #{party} --endpoint <https url>, then inbox_store.rb remote whoami"
        end

        answer = ::InboxRemote::Envelope.attr(@client_factory.call.whoami['party'])
        raise VerifyFailed, "saved the secret for #{party}, but the inbox answered as #{answer}" unless answer == party

        "whoami: party #{answer}"
      rescue ::InboxRemote::Error => e
        raise VerifyFailed, "saved the secret for #{party}, but whoami failed (#{e.class.name.split('::').last})"
      end

      def configured_party
        ::InboxRemote::Config.load.party
      rescue ::InboxRemote::Error
        nil
      end
    end
  end
end
