# frozen_string_literal: true

module InboxRemote
  # Pure helpers shared by the inbox server and client: names, mailboxes and
  # the part layout of an encrypted file. All lengths are stored lengths, that
  # is plaintext plus the 28 bytes of nonce and tag that FileCrypto adds.
  module Team
    PERSON = /\A[a-z][a-z0-9-]{0,11}\z/
    AGENT = /\A[a-z][a-z0-9-]{0,15}\z/
    RESERVED = %w[all everyone inbox-system].freeze
    OVERHEAD = 28
    MIB = 1024 * 1024
    MIN_PART = 16 * MIB
    MAX_PART = 512 * MIB
    MAX_PARTS = 9000
    LARGE = 10 * 1000**3
    TooBig = Class.new(StandardError)

    module_function

    # The person half of `person.agent`; a legacy party with no dot is a person.
    def person(party) = party.to_s.split('.', 2).first.to_s

    def agent(party) = party.to_s.split('.', 2)[1]

    def valid_party?(party)
      person_part, agent_part, extra = party.to_s.split('.', 3)
      return false if extra || !PERSON.match?(person_part.to_s)

      agent_part.nil? || AGENT.match?(agent_part)
    end

    def reserved?(party) = RESERVED.include?(person(party))

    # Wire roles a message to one tag lands in: the person mailbox, or one
    # agent's. `party` is a person (`alice`) or an agent (`alice.mbp`).
    def mailboxes(project, party)
      return [ "#{project}.ALL" ] if party.to_s == 'everyone'

      [ "#{project}.#{party}" ]
    end

    # Strict base64, or nil.
    def decode64(text)
      text.unpack1('m0')
    rescue ArgumentError
      nil
    end

    def layout(size)
      raise ArgumentError, 'size must be 0 or more' unless size.is_a?(Integer) && size >= 0

      part = [ MIN_PART, ((size + MAX_PARTS - 1) / MAX_PARTS + MIB - 1) / MIB * MIB ].max
      raise TooBig, 'file is over the size limit' if part > MAX_PART

      parts = [ (size + part - 1) / part, 1 ].max
      { size: size, part_bytes: part, parts: parts, object_bytes: size + OVERHEAD * parts,
        prefix: size >= LARGE ? 'l' : 's' }
    end

    def part_length(layout, number)
      raise ArgumentError, 'no such part' unless number.is_a?(Integer) && number.between?(1, layout[:parts])

      plain = number < layout[:parts] ? layout[:part_bytes] : layout[:size] - (layout[:parts] - 1) * layout[:part_bytes]
      plain + OVERHEAD
    end

    # Inclusive byte range of part `number` inside the stored object.
    def part_range(layout, number)
      first = (number - 1) * (layout[:part_bytes] + OVERHEAD)
      first..(first + part_length(layout, number) - 1)
    end
  end
end
