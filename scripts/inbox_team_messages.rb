# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'shellwords'
require_relative 'inbox_remote'
require_relative 'inbox_team_keys'
require_relative 'inbox_team_projects'

module InboxTeam
  # Tags a sender types: a person (`alice`), one agent (`alice.mbp`) or
  # `everyone`.
  module Tags
    module_function

    def parse(text)
      tags = text.to_s.split(',').map { |tag| tag.strip.downcase }.reject(&:empty?).uniq
      raise Refused.new('no_tags', '--to needs names from the team, such as alice,bob.desk or everyone') if tags.empty?

      tags
    end

    def valid?(tag) = tag == 'everyone' || (Names.valid_party?(tag) && !Names.reserved?(tag))

    # Every tag is checked before anything is sent, so one typo sends nothing.
    def check!(tags, directory)
      unknown = tags.reject { |tag| valid?(tag) && directory.resolve(tag) }
      return if unknown.empty?

      raise Refused.new('unknown_name', 'nothing was sent', { 'unknown' => unknown.map { |tag| InboxRemote::Envelope.attr(tag) }, 'team' => directory.names })
    end

    # The tag for a full wire role of this project (`demo.alice` is `alice`),
    # else nil: another project's role, or a legacy one such as `demo.QA`.
    def from_wire(wire, project)
      return nil unless wire.start_with?("#{project}.")

      name = wire.delete_prefix("#{project}.")
      name == 'ALL' ? 'everyone' : (name if valid?(name) && name != 'everyone')
    end
  end

  # Seals and opens team messages. A message is one JSON object in the body
  # under a fixed subject; its subject, body, tags and project label are inside
  # a box under a fresh key, wrapped once per reader. There is no plaintext path: a mailbox
  # nobody can read is refused.
  class Messages
    SUBJECT = '[encrypted]'
    FORMAT = 1
    MESSAGE_ID = /\A\h{32}\z/

    # One mailbox's share of a send: either `body` to post, or `error`.
    Sealed = Struct.new(:tag, :mailbox, :body, :skipped, :error, :message, keyword_init: true)
    Opened = Struct.new(:subject, :body, :tagged, :file, :project, :sealed, :error, keyword_init: true)

    def initialize(keys:, project:)
      @keys, @project = keys, project
    end

    # Seals one message for each tag's mailbox. Returns [sealed list, newly
    # pinned keys]. `project` is the label the readers' folders sort by; nil
    # is for all of them.
    def seal(tags, directory, subject:, body:, file: nil, project: nil)
      Tags.check!(tags, directory)
      ready, skipped, fresh = @keys.usable(tags.flat_map { |tag| directory.resolve(tag) }.uniq, directory)
      list = tags.map do |tag|
        names = directory.resolve(tag)
        seal_one(tag, ready.slice(*names), skipped.select { |row| names.include?(row['party']) },
                 { 'subject' => utf8(subject), 'body' => utf8(body), 'tagged' => tags, 'file' => file, 'project' => project }.compact)
      end
      [ list, fresh ]
    end

    # Never raises for a bad message: the reader gets a notice and the cursor
    # moves on. `role` is the mailbox this client polled, not what the row
    # says, so a message moved between mailboxes does not open.
    def open(message, role)
      box = envelope(message)
      return Opened.new(subject: message['subject'].to_s, body: message['body'].to_s, tagged: [], sealed: false) unless box

      return failed(message, 'it uses a newer format; upgrade the toolkit') unless box['cf_sealed'] == FORMAT
      return failed(message, 'its envelope is malformed') unless box['id'].to_s.match?(MESSAGE_ID)

      open_box(message, box, role)
    end

    # This person's own agents, as Keys#usable gives them.
    def own_readers(directory) = @keys.usable(directory.agents_of(Names.person(@keys.party)), directory)

    # A doc's text that only this person's agents can read. The box is bound to
    # this agent and the doc's name, so a copy under another name does not open.
    def seal_doc(name, payload, directory) = envelop(payload, own_readers(directory).first, name)

    # [payload, wraps], or nil when it is not this agent's to read or not from
    # the agent the server says wrote it.
    def open_doc(doc)
      box = JSON.parse(doc.text)
      return unless box['cf_sealed'] == FORMAT && box['id'].to_s.match?(MESSAGE_ID)

      data = Crypto.open_message(@keys.unwrap(box['wraps'], "msg:#{box['id']}"), box['box'], id: box['id'], from: doc.updated_by.to_s, mailbox: doc.name)
      [ data, box['wraps'] ] if data.is_a?(Hash) && clean?(data)
    rescue Refused => e
      raise unless %w[no_wrap bad_wrap].include?(e.code)
    rescue StandardError
      nil
    end

    private

    def envelop(payload, readers, mailbox)
      id = SecureRandom.hex(16)
      key = Crypto.new_file_key
      wraps = readers.map { |party, raw| Crypto.wrap(key, raw, file_id: "msg:#{id}", party: party) }
      box = Crypto.seal_message(key, payload, id: id, from: @keys.party, mailbox: mailbox)
      JSON.generate('cf_sealed' => FORMAT, 'id' => id, 'wraps' => wraps, 'box' => box)
    end

    def seal_one(tag, readers, skipped, payload)
      mailbox = Names.mailboxes(@project, tag).first
      problem = unreadable(tag, readers, skipped)
      return Sealed.new(tag: tag, mailbox: mailbox, skipped: skipped, error: problem[0], message: problem[1]) if problem

      Sealed.new(tag: tag, mailbox: mailbox, skipped: skipped, body: envelop(payload, readers, mailbox))
    end

    # [code, message] when nobody but the sender could read this mailbox.
    def unreadable(tag, readers, skipped)
      return nil unless (readers.keys - [ @keys.party ]).empty?
      return nil if tag == @keys.party

      changed = skipped.select { |row| row['reason'] == 'key_changed' }.map { |row| row['party'] }
      return [ 'key_changed', "key_changed: #{changed.join(', ')} has a new key that is not accepted here" ] unless changed.empty?
      return [ 'no_other_reader', "no_other_reader: only this agent reads #{tag}" ] if skipped.empty?

      [ 'no_key', "no_key: #{skipped.map { |row| row['party'] }.join(', ')} has not published a key yet" ]
    end

    def envelope(message)
      data = JSON.parse(message['body'].to_s)
      return data if data.is_a?(Hash) && data.key?('cf_sealed')

      message['subject'] == SUBJECT ? { 'cf_sealed' => FORMAT } : nil
    rescue StandardError
      message['subject'] == SUBJECT ? { 'cf_sealed' => FORMAT } : nil
    end

    def open_box(message, box, role)
      read(message, box, @keys.unwrap(box['wraps'], "msg:#{box['id']}"), role)
    rescue Refused => e
      # Only what is wrong with this message is a notice. A problem with this
      # machine's own key stops the sync, and the message is still there after.
      raise unless %w[no_wrap bad_wrap].include?(e.code)

      failed(message, "#{e.code}: #{e.message}")
    end

    # From here on everything is the sender's: no content may raise, or one
    # message would stop this mailbox for good.
    def read(message, box, key, role)
      data = Crypto.open_message(key, box['box'], id: box['id'], from: message['from'].to_s, mailbox: role)
      return failed(message, 'its contents are malformed') unless data.is_a?(Hash) && clean?(data) && data.values_at('subject', 'body').all?(String)

      tagged = data['tagged'].is_a?(Array) ? data['tagged'].first(50).grep(String) : []
      Opened.new(subject: data['subject'], body: data['body'], sealed: true, file: file_of(data['file']),
                 project: (data['project'] if Label.valid?(data['project'])), tagged: tagged.select { |tag| Tags.valid?(tag) })
    rescue StandardError
      failed(message, 'it does not decrypt: changed on the way, or not from where it says')
    end

    # Every text in it is real UTF-8, keys included.
    def clean?(value)
      case value
      when String then value.encoding == Encoding::UTF_8 && value.valid_encoding?
      when Array then value.all? { |item| clean?(item) }
      when Hash then value.all? { |key, item| clean?(key) && clean?(item) }
      else true
      end
    end

    def file_of(value)
      return nil unless value.is_a?(Hash) && value['id'].to_s.match?(InboxRemote::Client::FILE_ID) && value['size'].is_a?(Integer)

      value.slice('id', 'size')
    end

    def failed(message, reason)
      from = InboxRemote::Envelope.attr(message['from'])
      Opened.new(subject: 'a message this agent cannot open', tagged: [], sealed: true, error: reason,
                 body: "The message from party:#{from} could not be opened: #{reason}. Ask #{from} to send it again.")
    end

    def utf8(text) = text.to_s.dup.force_encoding('UTF-8').scrub('?')
  end
end
