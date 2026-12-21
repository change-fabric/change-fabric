# frozen_string_literal: true

require_relative '../../inbox_remote'
require_relative 'errors'

module SecretIntake
  module Destinations
    # Saves a staged value as a remote inbox party secret in the cf secret
    # store (InboxRemote::Config), then, when this machine is set up as that
    # party, asks the inbox who it is and prints only the party name it
    # returns. The value is never printed, logged or passed on argv.
    #
    # The target is `<party>` for the legacy single connection or
    # `<party>@<profile>` for a named profile.
    class InboxParty
      def initialize(client_factory: ->(profile) { ::InboxRemote::Client.new(::InboxRemote::Config.load(profile)) })
        @client_factory = client_factory
      end

      def push(name, value, party:)
        party, profile = party.to_s.split('@', 2)
        raise Invalid, "bad party name #{party}" unless party.to_s.match?(::InboxRemote::NAME)
        raise Invalid, "bad profile name #{profile}" unless profile.nil? || profile.match?(::InboxRemote::NAME)

        begin
          ::InboxRemote::Config.write_secret(party, value, profile: profile)
        rescue ::InboxRemote::Invalid => e
          raise Invalid, "#{e.message}; nothing saved"
        end
        where = profile ? " (profile #{profile})" : ''
        [ "saved #{name} as the remote inbox secret for party #{party}#{where}", check(party, profile) ]
      end

      private

      def check(party, profile)
        unless configured_party(profile) == party
          flag = profile ? " --profile #{profile}" : ''
          return "next: inbox_store.rb remote init#{flag} --party #{party} --endpoint <https url>, then inbox_store.rb remote whoami#{flag}"
        end

        answer = ::InboxRemote::Envelope.attr(client(profile).whoami['party'])
        raise VerifyFailed, "saved the secret for #{party}, but the inbox answered as #{answer}" unless answer == party

        "whoami: party #{answer}"
      rescue ::InboxRemote::Error => e
        raise VerifyFailed, "saved the secret for #{party}, but whoami failed (#{e.class.name.split('::').last})"
      end

      def client(profile) = @client_factory.arity.zero? ? @client_factory.call : @client_factory.call(profile)

      def configured_party(profile)
        ::InboxRemote::Config.load(profile).party
      rescue ::InboxRemote::Error
        nil
      end
    end
  end
end
