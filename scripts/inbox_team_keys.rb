# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'openssl'
require 'time'
require_relative 'cf_secret_store'
require_relative 'inbox_remote'
require_relative 'inbox_remote/file_crypto'
require_relative 'inbox_remote/team'

# The client half of the team inbox: who is in it, whose key is whose, and the
# commands over both. See "Team inbox" in skills/inbox/SKILL.md.
module InboxTeam
  Crypto = InboxRemote::FileCrypto
  Names = InboxRemote::Team
  Refused = InboxRemote::Refused

  # The answer to GET /team, reduced to what this client accepts: a party with
  # a malformed name is dropped, and the person is read from the name, never
  # from the row.
  class Directory
    attr_reader :project, :owner, :parties

    def initialize(data)
      @project = data['project'].to_s
      @owner = data['owner'].to_s
      @files = data['files'] == true
      @scoped = data['scoped'] == true
      rows = Array(data['parties']).grep(Hash).select { |row| Names.valid_party?(row['party']) && !Names.reserved?(row['party']) }
      @keys = rows.to_h { |row| [ row['party'], row['public_key'].to_s ] }
      @parties = @keys.keys.sort
    end

    def files? = @files

    def scoped? = @scoped

    def agents_of(person) = parties.select { |party| Names.person(party) == person }

    # The parties a tag names, or nil when it names nobody here.
    def resolve(tag)
      return parties if tag == 'everyone'

      found = tag.include?('.') ? parties & [ tag ] : agents_of(tag)
      found.empty? ? nil : found
    end

    # The served public key: nil when none is published, :bad when it is not
    # a key anything could be encrypted to.
    def public_raw(party)
      text = @keys[party].to_s
      return nil if text.empty?

      raw = Crypto.unb64(text)
      Crypto.generate.derive(Crypto.public_from(raw))
      raw
    rescue Crypto::Invalid, OpenSSL::PKey::PKeyError
      :bad
    end

    def names = (parties.map { |party| Names.person(party) }.uniq + parties.select { |party| party.include?('.') } + [ 'everyone' ]).sort
  end

  # This agent's key pair and what it knows of everyone else's keys.
  #
  # The private key is `.inbox-key-<party>` beside the party secret, 0600, and
  # never leaves the machine. The first public key seen for a party is pinned
  # in known-keys.json; a different one later is never used until `accept`,
  # because the keys come from the same server the encryption guards against.
  class Keys
    # How long a key can still be needed after it was replaced. A file is
    # wrapped when it is first offered. It may then wait up to 7 days for the
    # owner, upload for up to 7, and be readable for 7 more. One day of slack.
    OLD_KEEP = (7 + 7 + 7 + 1) * 86_400
    FINGERPRINT = /\A\h{4}(-\h{4}){7}\z/
    LINE = /\A(\S+)\s+(\h{4}(?:-\h{4}){7})\z/

    attr_reader :profile

    def initialize(client:, profile:, home: Dir.home, now: -> { Time.now.utc })
      @client, @profile, @home, @now = client, profile, home, now
    end

    def party = @client.config.party

    def directory = Directory.new(@client.team)

    def key_path = InboxRemote::Config.key_path(party, profile)

    def next_path = "#{key_path}.next"

    def private_key = @private_key ||= read_key(key_path) || raise(Refused.new('no_private_key', 'this agent has no encryption key here; run: inbox_store.rb remote keys rotate'))

    def key? = File.file?(key_path)

    def public_raw = Crypto.public_raw(private_key)

    def fingerprint = Crypto.fingerprint(public_raw)

    # Makes the key when there is none, and publishes it unless the inbox
    # already serves it. Safe to run again.
    def ensure_published(directory)
      write_key(key_path, Crypto.generate) unless key?
      publish(public_raw) unless directory.public_raw(party) == public_raw
      fingerprint
    end

    # A new key pair. It is saved before it is published and swapped in only
    # after, so a failure at any step loses neither key. The old one stays 8
    # days to open what is already on its way.
    def rotate
      write_key(next_path, Crypto.generate) unless File.file?(next_path)
      publish(Crypto.public_raw(read_key(next_path)))
      File.rename(key_path, "#{key_path}.old-#{@now.call.to_i}") if key?
      File.rename(next_path, key_path)
      @private_key = nil
      prune_old
      fingerprint
    end

    # The private key a wrap was made for, or nil. The candidates are the
    # current key, a rotation in progress, and old ones still kept.
    def private_for(wanted)
      [ key_path, next_path, *old_paths ].each do |path|
        key = read_key(path) or next
        return key if Crypto.fingerprint(Crypto.public_raw(key)) == wanted
      end
      nil
    end

    # Opens this agent's wrap from a list, or raises no_wrap or bad_wrap.
    # Trouble with the key files of this machine raises its own error.
    def unwrap(wraps, file_id)
      private_key unless File.file?(next_path) || !old_paths.empty?
      mine = Array(wraps).grep(Hash).find { |wrap| wrap['party'] == party }
      key = mine && private_for(mine['key'].to_s)
      raise Refused.new('no_wrap', 'not encrypted for this agent\'s key') unless key

      open_wrap(mine, key, file_id)
    end

    # Everything in a wrap comes from someone else, so whatever is wrong with
    # it is one refusal.
    def open_wrap(wrap, key, file_id)
      Crypto.unwrap(wrap, key, file_id: file_id, party: party).tap { |file_key| raise Crypto::Invalid if file_key.bytesize != 32 }
    rescue StandardError
      raise Refused.new('bad_wrap', 'the key sent to this agent does not open: it was changed or damaged. Ask the sender to send it again')
    end

    # Which of `names` can be encrypted to. Returns [{party => raw key},
    # skipped, new]: skipped rows say why (no_key, bad_key, key_changed), new
    # rows are the keys pinned just now. This agent's own key is always the
    # local one, whatever the server lists.
    def usable(names, directory)
      ready = {}
      skipped = []
      fresh = []
      names.each do |name|
        next ready[name] = public_raw if name == party

        raw = directory.public_raw(name)
        next skipped << { 'party' => name, 'reason' => raw ? 'bad_key' : 'no_key' } unless raw.is_a?(String)

        status, pinned = check(name, raw)
        if status == :changed
          skipped << { 'party' => name, 'reason' => 'key_changed', 'pinned' => pinned, 'served' => Crypto.fingerprint(raw),
                       'accept' => "after comparing outside the inbox: inbox_store.rb remote keys accept #{name} <fingerprint>" }
        else
          ready[name] = raw
          fresh << { 'party' => name, 'fingerprint' => Crypto.fingerprint(raw) } if status == :new
        end
      end
      [ ready, skipped, fresh ]
    end

    # :new (and pinned now as first use), :known, or :changed with the pinned
    # fingerprint. The whole key is compared, not its fingerprint.
    def check(name, raw)
      with_pins do |pins|
        pin = pins[name]
        if pin.nil?
          pins[name] = pin_for(raw, 'first use')
          next [ :new, nil ]
        end
        pin['public_key'] == Crypto.b64(raw) ? [ :known, nil ] : [ :changed, pin['fingerprint'] ]
      end
    end

    # Pins the served key as verified, only when it has the fingerprint the
    # person compared outside the inbox.
    def accept(name, typed, directory)
      raw = directory.public_raw(name)
      raise Refused.new('no_key', "#{name} has not published a key yet") if raw.nil?

      served = raw == :bad ? nil : Crypto.fingerprint(raw)
      unless served && typed.to_s.strip.downcase == served
        raise Refused.new('fingerprint_mismatch', "the inbox serves a different key for #{name}; compare again by call, and do not send to it until this is settled",
                          { 'party' => name, 'served' => served })
      end
      with_pins { |pins| pins[name] = pin_for(raw, 'verified') }
      served
    end

    # Compares the lines another agent printed with `keys show --team`. Every
    # line must match what the inbox serves; nothing is pinned otherwise.
    # `own` is skipped: the owner's list may already carry this agent.
    def verify_lines(lines, directory)
      wanted = lines.map(&:strip).reject(&:empty?).map do |line|
        match = LINE.match(line) or raise Refused.new('bad_fingerprint_line', 'each line is a party and its fingerprint, as `remote keys show --team` prints it')
        [ match[1], match[2].downcase ]
      end
      wrong = wanted.reject do |name, typed|
        raw = name == party && key? ? public_raw : directory.public_raw(name)
        raw.is_a?(String) && Crypto.fingerprint(raw) == typed
      end
      unless wrong.empty?
        raise Refused.new('fingerprint_mismatch', 'the inbox serves different keys than the ones you were sent. Stop, and compare again by call.',
                          { 'parties' => wrong.map { |name, _| InboxRemote::Envelope.attr(name) } })
      end
      others = wanted.map(&:first) - [ party ]
      with_pins { |pins| others.each { |name| pins[name] = pin_for(directory.public_raw(name), 'verified') } }
      others
    end

    # A damaged pin file raises: reading it as empty would accept any key as
    # a first use.
    def pins
      return {} unless File.exist?(pins_path)

      data = JSON.parse(File.read(pins_path))
      raise JSON::ParserError unless data.is_a?(Hash) && data.values.all?(Hash)

      data
    rescue JSON::ParserError
      raise Refused.new('bad_pins', "#{pins_path} is damaged; restore it, or remove it and compare every fingerprint again")
    end

    def pins_path = File.join(InboxRemote.state_dir(@home, profile), 'known-keys.json')

    def status_of(name, raw)
      return 'no key' if raw.nil?
      return 'bad key' if raw == :bad

      pin = pins[name]
      return 'not seen yet' unless pin

      pin['public_key'] == Crypto.b64(raw) ? pin['status'] : 'changed'
    end

    private

    def publish(raw) = @client.put_key(Crypto.b64(raw))

    def pin_for(raw, status)
      { 'fingerprint' => Crypto.fingerprint(raw), 'public_key' => Crypto.b64(raw), 'status' => status, 'at' => @now.call.iso8601 }
    end

    # Read, change and write under one lock, so a watcher and a send in two
    # processes cannot drop each other's pins.
    def with_pins
      FileUtils.mkdir_p(File.dirname(pins_path))
      File.open("#{pins_path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        data = pins
        before = JSON.generate(data)
        result = yield(data)
        CfSecretStore.atomic_write(pins_path, JSON.pretty_generate(data)) unless JSON.generate(data) == before
        result
      end
    end

    def read_key(path)
      return nil unless File.file?(path)

      key = OpenSSL::PKey.read(File.read(path))
      raise OpenSSL::PKey::PKeyError unless key.oid == 'X25519'

      key
    rescue OpenSSL::PKey::PKeyError
      raise Refused.new('bad_private_key', "#{path} is not a readable X25519 key; run: inbox_store.rb remote keys rotate")
    end

    def write_key(path, key)
      InboxRemote::Config.ensure_profile_dir(profile)
      CfSecretStore.atomic_write(path, key.private_to_pem)
    end

    def old_paths = Dir.glob("#{key_path}.old-*").select { |path| old_at(path) > @now.call.to_i - OLD_KEEP }

    def old_at(path) = path[/\.old-(\d+)\z/, 1].to_i

    def prune_old = (Dir.glob("#{key_path}.old-*") - old_paths).each { |path| FileUtils.rm_f(path) }
  end

  # `remote team` and `remote keys show|rotate|accept`.
  module KeysCLI
    USAGE = 'remote keys show [--team] | remote keys rotate | remote keys accept PARTY FINGERPRINT | remote team [--absent PARTY]'

    COMPARE = 'nobody has compared these yet, so they are not in the lines above. Compare each by text or call, then run remote keys accept'

    module_function

    def run(positional, opts, keys)
      case positional.first
      when 'show' then opts['team'] ? show_team(keys) : show(keys)
      when 'rotate' then rotate(keys)
      when 'accept' then accept(keys, positional[1].to_s, positional[2].to_s)
      else raise Refused.new('usage', USAGE)
      end
    end

    def show(keys)
      { 'party' => keys.party, 'fingerprint' => keys.fingerprint,
        'known' => keys.pins.sort.map { |name, pin| { 'party' => name, 'fingerprint' => pin['fingerprint'], 'status' => pin['status'] } } }
    end

    # `lines` are what the owner pastes into a joiner's password manager
    # share. A joiner takes them as compared by a person, so only this agent's
    # own key and verified ones are there; the rest are in `compare`.
    def show_team(keys)
      directory = keys.directory
      _ready, skipped, = keys.usable(directory.parties, directory)
      rows = directory.parties.map do |name|
        served = directory.public_raw(name)
        own = name == keys.party
        status = own ? own_status(keys, served) : keys.status_of(name, served)
        { 'party' => name, 'fingerprint' => served.is_a?(String) ? Crypto.fingerprint(served) : nil, 'status' => status }
      end
      good = rows.select { |row| [ 'this agent', 'verified' ].include?(row['status']) }
      compare = rows.select { |row| row['status'] == 'first use' }
      result = { 'project' => InboxRemote::Envelope.attr(directory.project), 'agents' => rows,
                 'lines' => good.map { |row| "#{row['party']} #{row['fingerprint']}" } }
      result.merge!('compare' => compare, 'compare_note' => COMPARE) unless compare.empty?
      changed = skipped.select { |row| row['reason'] == 'key_changed' }
      changed.empty? ? result : result.merge('changed' => changed)
    end

    def own_status(keys, served)
      return 'no key' if served.nil?

      served == keys.public_raw ? 'this agent' : 'the inbox serves another key for this agent; run remote keys rotate'
    end

    def rotate(keys)
      { 'rotated' => true, 'party' => keys.party, 'fingerprint' => keys.rotate,
        'next' => 'send this fingerprint to each teammate by call or text, not through the inbox; each runs: ' \
                  "inbox_store.rb remote keys accept #{keys.party} <fingerprint>" }
    end

    def accept(keys, name, typed)
      raise Refused.new('usage', USAGE) unless Names.valid_party?(name) && typed.strip.match?(Keys::FINGERPRINT)

      { 'accepted' => true, 'party' => name, 'fingerprint' => keys.accept(name, typed, keys.directory), 'status' => 'verified' }
    end

    # --absent is what the revoke script checks: an error while the party is
    # still listed.
    def team(opts, keys)
      directory = keys.directory
      gone = opts['absent']
      raise Refused.new('usage', USAGE) if gone == true || (opts.key?('absent') && !Names.valid_party?(gone))
      raise Refused.new('still_listed', "#{gone} is still in the team") if gone && directory.parties.include?(gone)

      { 'project' => InboxRemote::Envelope.attr(directory.project), 'owner' => InboxRemote::Envelope.attr(directory.owner),
        'files' => directory.files?, 'scoped' => directory.scoped?, 'parties' => directory.parties }
    end
  end
end
