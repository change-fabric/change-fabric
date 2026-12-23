# frozen_string_literal: true

require 'English'
require 'json'
require 'socket'
require 'securerandom'
require 'shellwords'
require 'fileutils'
require 'time'
require_relative 'inbox_remote'
require_relative 'inbox_remote/peer'
require_relative 'inbox_roster'
require_relative 'inbox_paths'
require_relative 'inbox_team_messages'

# Pulls remote messages into the local inbox as ordinary items, and maps a
# local role to its wire role `<project>.<ROLE>`.
#
# Pick and done state stay local exactly as cf:inbox works today. A role is
# bound to one machine by convention, recorded in the remote doc
# `<project>.<ROLE>.binding`: the first machine to sync a role with no
# binding takes it, and on any other machine that role's items arrive with
# `status: readonly`, which `pick` refuses. `bind --take` moves a role.
#
# Every remote item is untrusted data, whoever sent it: its subject and body
# are written inside an InboxRemote::Envelope naming the party, with control
# and ANSI characters stripped. Nothing here runs text from a message, and
# no remote item is ever picked automatically. A party listed in roster.json
# `trusted_parties` gets `trust: teammate`; every other party `trust: data`.
class RemoteInbox
  PAGE = InboxRemote::MAX_POLL

  attr_reader :root, :project, :profile, :client, :home

  # profile names the InboxRemote::Config connection this box talks through;
  # nil is the legacy single connection, whose state paths are unchanged.
  def initialize(root:, client:, cwd: Dir.pwd, home: Dir.home, machine: nil, now: -> { Time.now.utc }, profile: nil)
    @root = root
    @client = client
    @profile = profile
    @cwd = cwd
    @home = home
    @now = now
    # Set only for a profile inbox_team_join.rb set up. It decides that every
    # message is encrypted, whatever the roster here says.
    @team = profile && InboxRemote::Config.team(profile)
    @project = @team ? @team['project'] : RemoteInbox.project_name(root, cwd)
    @machine = machine || RemoteInbox.machine_id(home)
  end

  # roster.json `remote_project` when set, else the repository's name: its
  # origin remote's repo name, else its toplevel directory's name. Never a
  # path, so two checkouts of one repo at different paths share a project.
  # Sanitized to the wire name rule with room left for `.<ROLE>.binding`.
  def self.project_name(root, cwd)
    raw = InboxRoster.remote_project(root) || repo_name(cwd) || 'inbox'
    name = raw.to_s.gsub(/[^A-Za-z0-9._-]/, '-').sub(/\A[^A-Za-z0-9]+/, '')[0, 32]
    name.empty? ? 'inbox' : name
  end

  def self.repo_name(cwd)
    url = git(cwd, 'remote', 'get-url', 'origin')
    name = url && File.basename(url.sub(%r{/+\z}, '').split(%r{[/:]}).last.to_s, '.git')
    return name unless name.to_s.empty?

    top = git(cwd, 'rev-parse', '--show-toplevel')
    top && File.basename(top)
  end

  def self.git(cwd, *args)
    out = IO.popen([ 'git', '-C', cwd.to_s, *args ], err: File::NULL, &:read).to_s.strip
    $CHILD_STATUS&.success? && !out.empty? ? out : nil
  rescue SystemCallError
    nil
  end

  # This machine: its hostname plus a random id kept once under the cf
  # state directory, so two machines with the same hostname stay distinct.
  def self.machine_id(home = Dir.home)
    path = File.join(home, '.claude', 'cf', 'state', 'inbox-remote', 'machine-id')
    unless File.file?(path) && !File.read(path).strip.empty?
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, SecureRandom.hex(4))
    end
    host = Socket.gethostname.to_s.split('.').first.to_s.gsub(/[^A-Za-z0-9-]/, '-')
    "#{host.empty? ? 'host' : host}-#{File.read(path).strip}"
  end

  # Every surfaced remote text goes through here: an untrusted-inbox-data
  # envelope naming the party, the peer rules stated inside it, and any
  # cross-session-message tag in the text escaped.
  # The address, when given, is a line inside the envelope (an attribute
  # would lose its slash).
  def self.surface(kind, party, text, trusted:, address: nil, **meta)
    trust = InboxRoster.covers?(trusted, InboxRemote::Envelope.attr(party)) ? 'teammate' : 'data'
    head = InboxRemote::Peer.rules(InboxRemote::Envelope.attr(party), trust)
    head += "\naddress: #{address}" if address
    InboxRemote::Envelope.wrap(kind, party, "#{head}\n#{text}", meta.merge(trust: trust))
  end

  def surface(kind, party, text, **meta) = RemoteInbox.surface(kind, party, text, trusted: trusted_parties, **meta)

  # This machine's address for a role: `<party>/<project>.<ROLE>`.
  def address(role) = InboxRemote::Peer.format_address(InboxRemote::Envelope.attr(@client.config.party), InboxRemote::Envelope.attr(wire_role(role)))

  # A local roster role maps to `<project>.<ROLE>`; a name that already has a
  # dot is a full wire role (another project's role) and is used as given.
  # roster.json `wire_roles` renames one first (a team role such as PERSON).
  def wire_role(role) = role.to_s.include?('.') ? role.to_s : "#{project}.#{InboxRoster.wire_roles(root)[role.to_s] || role}"

  # Whether this connection is a team inbox. Its messages are always sealed.
  def team? = !@team.nil?

  # The local roles this connection polls: the three team roles on a team
  # profile, every other role on any other connection, so a two-party inbox
  # keeps working beside a team one in the same roster.
  def roles
    mapped = InboxRoster.wire_roles(root).keys
    team? ? InboxRoster.roles(root) & mapped : InboxRoster.roles(root) - mapped
  end

  def keys = @keys ||= InboxTeam::Keys.new(client: @client, profile: profile, home: @home, now: @now)

  def binding_doc(role) = "#{wire_role(role)}.binding"

  def trusted_parties = InboxRoster.trusted_parties(root)

  # Cursors are per reader. The default reader is this machine (the
  # original `<ROLE>.cursor` file); `--reader NAME` keeps its own
  # `<ROLE>@NAME.cursor`, so a background watcher and a manual poll never
  # advance each other's cursor.
  def cursor_path(role, reader = nil)
    raise InboxRemote::Invalid, "bad reader name: #{reader.inspect}" unless reader.nil? || reader.to_s.match?(InboxRemote::NAME)

    name = reader ? "#{role}@#{reader}.cursor" : "#{role}.cursor"
    File.join(state_dir, InboxPaths.dashed(@cwd), name)
  end

  # Where this connection keeps its cursors, sent list, pinned versions and
  # watch heartbeat. A named profile gets its own subtree, so a sync or watch
  # through one profile never reads or moves another's state; the legacy
  # connection keeps the original paths.
  def state_dir = InboxRemote.state_dir(@home, profile)

  def cursor(role, reader = nil)
    path = cursor_path(role, reader)
    File.file?(path) ? File.read(path).strip : nil
  end

  # Sends a message to a role. Refs travel in the body, on a `refs:` line,
  # because the wire has no refs field.
  # This is the plaintext path: it refuses on a team profile, and for a team
  # mailbox from any other profile.
  def send_message(role, subject:, body: '', refs: nil)
    if team? || InboxRoster.wire_roles(root).key?(role.to_s) || !RemoteInbox.team_profiles(wire_role(role)).empty?
      raise InboxRemote::Refused.new('team_mailbox', 'team mailboxes take encrypted messages only; use remote send --to on the team profile')
    end

    text = refs.to_s.strip.empty? ? body.to_s : "refs: #{refs.to_s.strip}\n#{body}"
    created = @client.post_message(wire_role(role), subject: subject, body: text)
    record_sent(wire_role(role), created['cursor'])
    created
  end

  # This folder's project label, or nil: then every message is shown here.
  # Read each time, so a watcher follows a change of the roster.
  def label = team? ? InboxTeam::Label.of(root, @cwd) : nil

  def projects = @projects ||= InboxTeam::Projects.new(state_dir)

  # The label a send carries: the one named, else this folder's own, else
  # `all`. A folder that never joined sends for all, since no reader can be
  # expected to have a folder for it.
  def outgoing_label(named = nil)
    return InboxTeam::Label.parse(named) if named

    (label unless roles.empty?) || InboxTeam::Label::ALL
  end

  # A named label that no folder here has may be a typo. It is sent anyway.
  def project_note(named)
    return {} if named.nil? || [ InboxTeam::Label::ALL, label, *projects.labels ].include?(named)

    { 'note' => "no folder on this Mac is set up for the project #{named}; it was sent for that project anyway, so check the spelling" }
  end

  # The local team profiles whose project has this wire role as a mailbox.
  # Whatever connection a send uses, such a role takes sealed messages only.
  def self.team_profiles(wire)
    InboxRemote::Config.teams.select do |_profile, project|
      name = wire.to_s.delete_prefix("#{project}.")
      name != wire.to_s && (name == 'ALL' || InboxTeam::Names.valid_party?(name))
    end.keys
  end

  # One encrypted message per tag's mailbox. Every name is checked, and every
  # request measured, before the first goes out; each is then posted once and
  # never retried. A lost answer is reported as unknown, since the message may
  # have landed. `project` is a label or `all`; nil is this folder's own.
  def send_team(tags, subject:, body: '', refs: nil, file: nil, directory: nil, project: nil)
    raise InboxRemote::Refused.new('not_a_team_profile', 'this profile was not set up with inbox_team_join.rb') unless team?
    raise InboxRemote::Invalid, 'a subject is required' if subject.to_s.strip.empty?

    directory ||= keys.directory
    text = refs.to_s.strip.empty? ? body.to_s : "refs: #{refs.to_s.strip}\n#{body}"
    sealed, fresh = sealer.seal(tags, directory, subject: subject, body: text, file: file, project: sealed_label(project))
    check_size!(sealed)
    { 'results' => sealed.map { |item| post_sealed(item) }, 'new_keys' => fresh }
  end

  # Raises too_large when this could not be sent, with room for a few readers
  # who join before it goes out. Nothing is posted.
  def check_fits!(tags, directory, subject:, body:, file:, project: nil)
    sealed, = sealer.seal(tags, directory, subject: subject, body: body, file: file, project: sealed_label(project))
    check_size!(sealed, spare: SPARE)
  end

  SPARE = 2048

  def sealer = @sealer ||= InboxTeam::Messages.new(keys: keys, project: project)

  # Cursors of this machine's own posts, per project, beside the sync
  # cursors, so sync never imports a message this machine sent. Filtering by
  # party would be wrong: another machine of the same party is a real sender.
  def sent_path = File.join(state_dir, "#{project}.sent")

  # Rows of [wire role, cursor], and on a team profile the folder it was sent
  # from: another folder of this Mac is a reader like any other. Entries whose
  # cursor time is older than SENT_KEEP, well past any message's life on the
  # server, are dropped on the next write.
  SENT_KEEP = 31 * 86_400

  def sent
    return [] unless File.file?(sent_path)

    File.readlines(sent_path, chomp: true).filter_map { |line| line.split("\t", 3) if line.include?("\t") }
  end

  private

  # What goes into the box: `all` is no label, as from an older client.
  def sealed_label(named) = outgoing_label(named).then { |value| value unless value == InboxTeam::Label::ALL }

  def folder_key = InboxPaths.dashed(@cwd)

  def check_size!(sealed, spare: 0)
    limit = InboxRemote::MAX_BODY_BYTES - spare
    big = sealed.select { |item| item.body && JSON.generate('subject' => InboxTeam::Messages::SUBJECT, 'body' => item.body).bytesize > limit }
    return if big.empty?

    raise InboxRemote::Refused.new('too_large', 'nothing was sent: the encrypted message is over 64 KB. Send it as a file: inbox_store.rb remote file send PATH --to NAMES',
                                   { 'to' => big.map(&:tag) })
  end

  def post_sealed(item)
    row = { 'to' => item.tag, 'wire_role' => item.mailbox }
    row['skipped'] = item.skipped unless item.skipped.empty?
    return row.merge('sent' => false, 'error' => item.error, 'message' => item.message) if item.error

    created = @client.post_message(item.mailbox, subject: InboxTeam::Messages::SUBJECT, body: item.body)
    record_sent(item.mailbox, created['cursor'])
    row.merge('sent' => true, 'cursor' => InboxRemote::Envelope.attr(created['cursor']))
  rescue InboxRemote::ConnectionFailed
    row.merge('sent' => 'unknown', 'error' => 'connection_failed', 'message' => 'no answer, so it may have arrived')
  rescue InboxRemote::Error => e
    row.merge('sent' => false, 'error' => e.is_a?(InboxRemote::Refused) ? e.code : e.class.name.split('::').last)
  end

  def record_sent(wire, cursor)
    value = InboxRemote::Envelope.attr(cursor)
    return if value.empty?

    cutoff = (@now.call.to_i - SENT_KEEP) * 1_000_000_000
    FileUtils.mkdir_p(state_dir)
    # Several folders of one team profile may send at the same moment.
    File.open("#{sent_path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      kept = sent.select { |_w, c| c[/\A\d{20}/].to_i >= cutoff }
      kept << [ wire, value, (folder_key if team?) ].compact
      InboxPaths.write_atomically(sent_path, "#{kept.map { |row| row.join("\t") }.join("\n")}\n")
    end
  end

  public

  # Returns { bound: true/false, machine:, party: }; writes a binding when
  # there is none (auto-bind on first sync). A binding doc it cannot read is
  # taken as held elsewhere, so a damaged doc never lets two machines pick.
  # A binding counts only when this party or a roster trusted party wrote
  # it. The inbox is open by default, so any party can write the doc; one
  # written by anyone else is ignored and never overwritten: for this sync
  # the role reads as held elsewhere (items arrive readonly), with one
  # warning per role naming the writer.
  #
  # On a team profile only PERSON is bound, and to one agent on one machine,
  # so two of a person's agents never pick the same item. AGENT has one reader
  # and EVERYONE is read only.
  def binding(role)
    return { bound: true, machine: @machine, party: @client.config.party } if team? && role.to_s != 'PERSON'

    doc = @client.get_doc(binding_doc(role))
    writer = InboxRemote::Envelope.attr(doc.updated_by)
    return untrusted_binding(role, writer) unless binding_writer?(writer)

    data = JSON.parse(doc.text)
    machine = data.is_a?(Hash) ? data['machine'].to_s : ''
    party = data.is_a?(Hash) ? data['party'].to_s : ''
    bound = machine == @machine && (!team? || party == @client.config.party)
    machine = 'unknown' if machine.empty?
    { bound: bound, machine: team? ? "#{party}:#{machine}" : machine, party: party }
  rescue InboxRemote::NotFound
    team? ? claim(role) : take(role)
  rescue JSON::ParserError
    { bound: false, machine: 'unreadable binding', party: '' }
  end

  # Docs have no conditional write, so two agents of one person that both find
  # no binding could both take it. Each therefore writes its own claim first
  # and then looks for the others'. Of two that overlap, at least one sees the
  # other. An agent that sees no other claim takes the role; one that does
  # waits. If all waited, the first by name takes it once its claim has stood
  # long enough for any agent that saw nobody to have written the binding.
  CLAIM_SETTLE = 120

  def claim(role)
    since = write_claim(role)
    rivals = keys.directory.agents_of(InboxTeam::Names.person(keys.party)).reject { |party| party == keys.party }.select { |party| claimed_by?(role, party) }
    first = rivals.all? { |party| keys.party < party }
    return take(role) if rivals.empty? || (first && since <= @now.call.to_i - CLAIM_SETTLE)

    { bound: false, machine: "being claimed by #{rivals.join(', ')}; or run remote bind #{role} --take", party: '' }
  end

  # At most 64 characters for the longest names a team may have.
  def claim_doc(role, party) = "#{wire_role(role)}.b.#{InboxTeam::Names.agent(party)}"

  # When this agent first claimed the role, writing the claim if it is new.
  def write_claim(role)
    doc = @client.get_doc(claim_doc(role, keys.party))
    Integer(doc.text, exception: false) || @now.call.to_i
  rescue InboxRemote::NotFound
    @client.put_doc(claim_doc(role, keys.party), @now.call.to_i.to_s)
    @now.call.to_i
  end

  def claimed_by?(role, party)
    InboxRemote::Envelope.attr(@client.get_doc(claim_doc(role, party)).updated_by) == party
  rescue InboxRemote::NotFound
    false
  end

  def binding_writer?(writer)
    own = @client.config.party
    writer == own || InboxRoster.covers?(trusted_parties, writer) || (team? && InboxTeam::Names.person(writer) == InboxTeam::Names.person(own))
  end

  def warnings = (@warnings ||= {}).values

  def untrusted_binding(role, writer)
    (@warnings ||= {})[role] ||= "ignored the #{binding_doc(role)} binding written by untrusted party:#{writer}"
    { bound: false, machine: "untrusted binding by party:#{writer}", party: writer }
  end

  def take(role)
    @client.put_doc(binding_doc(role), JSON.generate('machine' => @machine, 'party' => @client.config.party,
                                                    'bound' => @now.call.iso8601))
    { bound: true, machine: @machine, party: @client.config.party, promoted: promote_readonly(role) }
  end

  # Items synced while another machine held the role arrived readonly; once
  # this machine holds it they are pickable here.
  def promote_readonly(role)
    Dir.glob(File.join(inbox_dir(role), '*.md')).count do |path|
      next false unless InboxStore.frontmatter(File.read(path))['status'] == 'readonly'

      InboxPaths.write_atomically(path, File.read(path).sub(/^status: readonly$/, 'status: pending').sub(/^bound_machine:.*\n/, ''))
      true
    end
  end

  # Pulls every message after the stored cursor, page by page, writing each
  # as a pending (or readonly) item. The cursor is saved after each page, and
  # an item already written for a cursor is skipped, so a rerun is harmless.
  # A role is claimed only once a read of it went through: a claim on one this
  # party may not read would lock out the machine it belongs to.
  #
  # On a team profile a message labelled for another project is parked for
  # that folder instead of stored, and what other folders parked for this one
  # comes first. The cursor moves only once the page is stored and parked.
  def sync(role, reader: nil)
    own = label
    projects.record(@cwd, root: root, label: own, synced: @now.call.to_i) if team?
    written, bind = take_parked(role, own)
    seen = seen_cursors(role)
    elsewhere = Hash.new(0)
    skipped = 0
    since = cursor(role, reader)
    failed = nil
    loop do
      # A later page that fails must not hide the pages already written and
      # moved past: the result carries them, with the failure named.
      page = begin
        @client.poll(wire_role(role), since: since, limit: PAGE)
      rescue InboxRemote::Error => e
        raise if written.empty?

        failed = e.class.name.split('::').last
        break
      end
      bind ||= readable_binding(role)
      messages = Array(page['messages']).grep(Hash)
      messages.each do |message|
        key = InboxRemote::Envelope.attr(message['cursor'])
        next skipped += 1 if seen.include?(key)

        opened = open_row(role, message)
        if elsewhere?(opened, own, key) && projects.park(opened.project, role, message)
          elsewhere[opened.project] += 1
        else
          written << store_item(role, message, bind, opened)
        end
        seen << key
      end
      next_cursor = page['cursor'].to_s
      save_cursor(role, next_cursor, reader) unless next_cursor.empty?
      break if messages.size < PAGE || next_cursor.empty? || next_cursor == since

      since = next_cursor
    end
    { 'role' => role, 'wire_role' => wire_role(role), 'written' => written, 'skipped' => skipped,
      'bound' => bind[:bound], 'bound_machine' => bind[:machine], 'cursor' => cursor(role, reader) }
      .tap { |r| r['warning'] = (@warnings || {})[role] if (@warnings || {})[role] }
      .tap { |r| r['failed_error'] = failed if failed }
      .tap { |r| r['elsewhere'] = elsewhere unless elsewhere.empty? }
  end

  # Stores what other folders parked for this one. A row this folder already
  # has, or sent itself, is only deleted. `seen` is read after the claim, so a
  # row stored by a process that then died is not stored again.
  # Returns [paths, bind].
  def take_parked(role, own)
    return [ [], nil ] if own.nil? || projects.waiting(own, role).empty?

    bind = readable_binding(role)
    rows = projects.claim(own, role)
    seen = seen_cursors(role)
    written = rows.filter_map do |file, row|
      row ||= { 'from' => 'unknown' }.merge(unstorable('a message kept for this project is damaged'))
      key = InboxRemote::Envelope.attr(row['cursor'])
      item = store_item(role, row, bind, open_row(role, row), arrived: @now.call.to_i) if key.empty? || !seen.include?(key)
      FileUtils.rm_f(file)
      item
    end
    [ written, bind ]
  end

  # Whether a message belongs to another project's folder. Whatever leaves
  # doubt stays here: no label, one that is not valid, a box that does not
  # open, a folder without a label, or a row without a cursor to name it by.
  def elsewhere?(opened, own, key) = !!(opened&.project && own && opened.project != own && !key.empty?)

  # A 403 here is about the claim, not about reading the role.
  def readable_binding(role)
    binding(role)
  rescue InboxRemote::Forbidden
    raise InboxRemote::Refused.new('claim_refused', "the inbox does not let this party write the #{binding_doc(role)} doc, so the role cannot be claimed")
  end

  # What sync would write, without writing it: no item, no cursor move and
  # no binding write. Subjects are listed only inside an envelope each.
  def peek(role, reader: nil)
    own = label
    seen = seen_cursors(role)
    since = cursor(role, reader)
    waiting = []
    elsewhere = Hash.new(0)
    show = lambda do |m, opened|
      seen << InboxRemote::Envelope.attr(m['cursor'])
      waiting << surface('subject', m['from'], one_line(opened ? opened.subject : m['subject']), cursor: m['cursor'], address: address(role))
    end
    parked = own ? projects.waiting(own, role).compact : []
    parked.each { |m| show.call(m, open_row(role, m)) unless seen.include?(InboxRemote::Envelope.attr(m['cursor'])) }
    loop do
      page = @client.poll(wire_role(role), since: since, limit: PAGE)
      messages = Array(page['messages']).grep(Hash)
      messages.each do |m|
        key = InboxRemote::Envelope.attr(m['cursor'])
        next if seen.include?(key)

        opened = open_row(role, m)
        next elsewhere[opened.project] += 1 if elsewhere?(opened, own, key)

        show.call(m, opened)
      end
      next_cursor = page['cursor'].to_s
      break if messages.size < PAGE || next_cursor.empty? || next_cursor == since

      since = next_cursor
    end
    { 'role' => role, 'wire_role' => wire_role(role), 'peek' => true, 'waiting' => waiting.size, 'items' => waiting,
      'cursor' => cursor(role, reader) }.tap { |r| r['elsewhere'] = elsewhere unless elsewhere.empty? }
  end

  # roster.json `remote_pinned_doc`: one doc a collaboration watches. Each
  # sync reads its version and, when it moved since the last sync, returns
  # an enveloped notice naming the versions and the writer. The doc text is
  # never printed here. peek reports without recording the version.
  def pinned(record: true)
    name = InboxRoster.load(root)['remote_pinned_doc'].to_s
    return if name.empty?
    return { 'doc' => name, 'error' => 'bad_name' } unless name.match?(InboxRemote::NAME)

    doc = @client.get_doc(name)
    version = InboxRemote::Envelope.attr(doc.version)
    by = InboxRemote::Envelope.attr(doc.updated_by)
    before = File.file?(pinned_path(name)) ? File.read(pinned_path(name)).strip : nil
    InboxPaths.write_atomically(pinned_path(name), version) if record && before != version
    result = { 'doc' => name, 'version' => version, 'updated_by' => by, 'changed' => !before.nil? && before != version }
    return result unless result['changed']

    result.merge('notice' => surface('notice', by, "doc changed (#{before} to #{version}, by #{by})", name: name))
  rescue InboxRemote::NotFound
    { 'doc' => name, 'missing' => true }
  end

  # remote watch's own heartbeat; never the Pulse watcher's watcher.json.
  def watch_health_path(reader) = File.join(state_dir, "#{project}.#{reader}.watch.json")

  # On a team profile each folder has its own, so each gets the notice.
  def pinned_path(name) = File.join(*[ state_dir, (folder_key if team?) ].compact, "#{project}.#{name}.pinned")

  def inbox_dir(role) = File.join(root, 'inbox', role)

  private

  # Remote items already on disk, and this machine's own posts: on a team
  # profile only this folder's, and those of an older toolkit, which names no
  # folder.
  def seen_cursors(role)
    own = sent.select { |wire, _cursor, folder| wire == wire_role(role) && (folder.nil? || folder == folder_key) }
    written_cursors(role) + own.map { |row| row[1] }
  end

  def save_cursor(role, value, reader = nil)
    path = cursor_path(role, reader)
    FileUtils.mkdir_p(File.dirname(path))
    InboxPaths.write_atomically(path, value)
  end

  # Cursors of remote items already on disk, in the inbox or done/, that
  # came through this box's profile. An item with no remote_profile line came
  # through the legacy connection.
  def written_cursors(role)
    paths = Dir.glob(File.join(inbox_dir(role), '*.md')) + Dir.glob(File.join(root, 'done', '*.md'))
    paths.each_with_object([]) do |path, memo|
      head = File.foreach(path).first(20)
      value = head.find { |line| line.start_with?('remote_cursor:') }
      from = head.find { |line| line.start_with?('remote_profile:') }&.split(':', 2)&.last&.strip
      memo << value.split(':', 2).last.strip if value && from == profile
    end
  rescue StandardError
    []
  end

  def one_line(text) = InboxRemote::Envelope.clean(text).gsub(/\s+/, ' ').strip[0, 200]

  # An item that cannot be written because of what is in the message becomes
  # a notice, so the cursor moves past it. A full disk or a problem with this
  # machine's key is not the message's doing and still stops the sync.
  # `opened` is the message's open box on a team profile; `arrived` is set for
  # one that was parked, which may be older than its mailbox keeps anything.
  def store_item(role, message, bind, opened = nil, arrived: nil)
    write_item(role, message, bind, opened, arrived)
  rescue InboxRemote::Error, SystemCallError, IOError
    raise
  rescue StandardError => e
    text = unstorable(e.class)
    write_item(role, message.slice('from', 'cursor', 'created').merge(text), bind, team? ? plain(text) : nil, arrived)
  end

  # Opens a team message, once, with the same rule for what stops a sync.
  def open_row(role, message)
    sealer.open(message, wire_role(role)) if team?
  rescue InboxRemote::Error, SystemCallError, IOError
    raise
  rescue StandardError => e
    plain(unstorable(e.class))
  end

  def unstorable(why)
    { 'subject' => 'a message this client cannot store', 'body' => "Its contents could not be written here (#{why}). Ask the sender to send it again." }
  end

  def plain(text) = InboxTeam::Messages::Opened.new(subject: text['subject'], body: text['body'], tagged: [], sealed: false)

  # A `refs:` line in a remote body stays inside the envelope: frontmatter
  # refs are left empty, since untrusted text never becomes item metadata.
  # The frontmatter subject sits outside the envelope, so it is cleaned
  # first and then every "<" escaped: no tag of any kind survives there.
  def write_item(role, message, bind, opened, arrived)
    party = InboxRemote::Envelope.attr(message['from'])
    message = message.merge('subject' => opened.subject, 'body' => opened.body) if opened
    subject = one_line(message['subject']).gsub('<', '&lt;')
    body = message['body'].to_s
    status = bind[:bound] ? 'pending' : 'readonly'
    status = 'fyi' if team? && role.to_s == 'EVERYONE'
    trust = InboxRoster.covers?(trusted_parties, party) ? 'teammate' : 'data'
    # The path is printed outside the envelope, so on a team inbox, where a
    # subject is sealed text, none of it goes into the name.
    subject_slug = opened ? (opened.file ? 'file' : 'message') : subject
    slug = subject_slug.downcase.gsub(/[^a-z0-9]+/, '-').gsub(/\A-|-\z/, '')[0, 48]
    stamp = @now.call.strftime('%Y%m%d-%H%M')
    path = unique(File.join(inbox_dir(role), "#{stamp}-party-#{party.tr('.', '-')}-#{slug.empty? ? 'message' : slug}.md"))
    front = { 'from' => "party:#{party}", 'to' => role, 'subject' => subject, 'refs' => '',
              'status' => status, 'trust' => trust, 'remote_cursor' => InboxRemote::Envelope.attr(message['cursor']),
              'remote_created' => InboxRemote::Envelope.attr(message['created']),
              'address' => address(role) }
    front['remote_arrived'] = arrived if arrived
    front['remote_profile'] = profile if profile
    front.merge!(team_front(party, opened)) if opened
    front['bound_machine'] = InboxRemote::Envelope.attr(bind[:machine]) unless bind[:bound]
    text = +"---\n"
    front.each { |k, v| text << "#{k}: #{v}\n" }
    text << "---\n\n"
    text << surface('message', party, "subject: #{message['subject']}\n---\n#{body}",
                    role: wire_role(role), cursor: message['cursor'], address: address(role), **(opened ? { sealed: opened.sealed } : {}))
    InboxPaths.write_atomically(path, text)
    path
  end

  # The server's own notices are plain and come from this party name, which no
  # signer can hold.
  SYSTEM_PARTY = 'inbox-system'

  # The frontmatter a team message adds. Tags and the file id were held to
  # their name rules when the box was opened. `transfer` is only a hint for
  # which row to look at: what it says is always read back from the server.
  def team_front(party, opened)
    front = { 'sealed' => opened.sealed }
    front['unreadable'] = true if opened.error
    front['tagged'] = opened.tagged.join(', ') unless opened.tagged.empty?
    front.merge!('file' => opened.file['id'], 'file_size' => opened.file['size']) if opened.file
    if party == SYSTEM_PARTY && !opened.sealed
      id = "#{opened.subject}\n#{opened.body}"[/(?<!\h)\h{16,64}(?!\h)/]
      front['transfer'] = id if id
    end
    front
  end

  def unique(path)
    return path unless File.exist?(path)

    ext = File.extname(path)
    stem = path.delete_suffix(ext)
    n = 2
    n += 1 while File.exist?("#{stem}-#{n}#{ext}")
    "#{stem}-#{n}#{ext}"
  end
end

# `inbox_store.rb remote <verb>`: the remote verbs. Every verb prints one JSON
# line, like the rest of the inbox CLI, and any line with "error" exits 1.
# Remote text is only ever printed inside an envelope.
class RemoteInbox
  module CLI
    UPGRADE_BREW = 'brew update && brew upgrade change-fabric && change-fabric-install'
    UPGRADE_CHECKOUT = 'git pull --ff-only && ruby install.rb (in your change-fabric checkout)'
    USAGE = 'remote init --party P --endpoint URL --trusted A,B|none | remote whoami | remote profiles | remote selftest | ' \
            'remote send <ROLE>|<party>/<project>.<ROLE> --subject S --body-file F|-|--no-body [--refs R] | ' \
            'remote sync [<ROLE>] [--peek] [--reader NAME] | remote poll [<ROLE>] [--peek] [--reader NAME] | ' \
            'remote watch [--interval S] [--ttl S] [--reader NAME] [--print] [--pulse-session ID] | ' \
            'remote bind <ROLE> --take | remote doc get <NAME> | remote doc put <NAME> --file F | remote version-check | ' \
            'team profiles only: remote send --to alice,bob.desk,everyone [--project P|all] --subject S --body-file F|-|--no-body [--refs R] | ' \
            'remote project add [--trusted A,B|none] [--label NAME] | remote project list | remote team | remote keys show [--team] | remote keys rotate | remote keys accept PARTY FINGERPRINT | ' \
            'remote file send PATH --to NAMES [--project P|all] [--subject S] [--body-file F|-] [--no-wait] | remote file resume|get|cancel ID | ' \
            'remote file list | remote file share ID --to NAMES | remote transfers | remote transfers ack|cancel ID | ' \
            'remote hold request|release|refuse ID; ' \
            'every verb but profiles and selftest takes --profile NAME'
    INSTALL_RECORD = File.join('.local', 'share', 'change-fabric', 'installation.json')

    class << self
      # Tests replace this; the default reads the cf secret store. A factory
      # that takes an argument is handed the profile name (nil for legacy).
      attr_writer :client_factory, :local_version_reader, :home, :brew_versions, :git_tag

      def client(profile = @profile)
        factory = @client_factory || ->(name) { InboxRemote::Config.load(name).then { |settings| InboxRemote::Client.new(settings, stamps: InboxRemote::StampFile.for(settings)) } }
        factory.arity.zero? ? factory.call : factory.call(profile)
      end

      # Which connection a verb uses, first hit wins: --profile, then
      # roster.json `remote_profile`, then a profile named after this
      # project's remote project name, then the legacy single connection.
      # A machine with only the legacy connection resolves to it unchanged.
      def resolve_profile(flag = nil)
        # `legacy` is how `remote profiles` lists the unnamed connection.
        return nil if flag == 'legacy' && !InboxRemote::Config.profile?('legacy')
        return InboxRemote::Config.check_profile!(flag) if flag.is_a?(String)
        raise InboxRemote::Invalid, '--profile needs a name' unless flag.nil?

        root = InboxStore.root
        from_roster = InboxRoster.remote_profile(root)
        return InboxRemote::Config.check_profile!(from_roster) if from_roster

        project = RemoteInbox.project_name(root, Dir.pwd)
        InboxRemote::Config.profile?(project) ? project : nil
      rescue InboxPaths::NotAProject
        nil
      end

      # A send that names a team mailbox and no profile goes through that team's
      # own connection, so a reply to a received address is always sealed.
      def reply_profile(positional, opts)
        return if opts.key?('profile') || opts.key?('to')

        target = positional[0].to_s
        found = RemoteInbox.team_profiles(InboxRemote::Peer.address(target)&.last || target)
        return found.first if found.size < 2

        raise InboxRemote::Refused.new('ambiguous_profile', 'more than one team connection here has that mailbox; name one with --profile', { 'profiles' => found })
      end

      def local_version = (@local_version_reader || method(:installed_version)).call

      def run(argv, out:)
        verb, *rest = argv
        positional, opts = InboxStore::CLI.parse(rest)
        @profile = nil
        @profile = (verb == 'send' && reply_profile(positional, opts)) || resolve_profile(opts['profile']) unless %w[profiles selftest].include?(verb)
        case verb
        when 'init' then init(opts, out)
        when 'whoami' then whoami(out)
        when 'profiles' then emit(out, 'profiles' => InboxRemote::Config.profiles)
        when 'send' then send_verb(positional, opts, out)
        when 'sync', 'poll' then sync(positional, opts, out)
        when 'selftest' then selftest(out)
        when 'watch' then watch(opts, out)
        when 'bind' then bind(positional, opts, out)
        when 'doc' then doc(positional, opts, out)
        when 'version-check' then version_check(out)
        when 'team' then emit(out, InboxTeam::KeysCLI.team(opts, team_inbox.keys))
        when 'keys' then keys_verb(positional, opts, out)
        when 'project' then emit(out, InboxTeam::ProjectsCLI.run(positional, opts, profile: @profile))
        when 'file' then file_verb(positional, opts, out)
        when 'transfers', 'hold' then hold_verb(verb, positional, out)
        else fail(out, 'usage', 'usage' => USAGE)
        end
      rescue InboxRemote::Refused => e
        fail(out, e.code, { 'message' => e.message }.merge(e.extra))
      rescue InboxTeam::Crypto::Invalid
        fail(out, 'does_not_open', 'message' => 'something the inbox served does not decrypt: it was changed or damaged')
      rescue InboxRemote::Error => e
        fail(out, "remote_#{e.class.name.split('::').last.gsub(/([a-z])([A-Z])/, '\1_\2').downcase}", 'message' => e.message)
      end

      def emit(out, hash) = InboxStore::CLI.emit(out, hash)

      def fail(out, error, extra = {}) = emit(out, { 'error' => error }.merge(extra))

      def inbox = RemoteInbox.new(root: InboxStore.root, client: client, profile: @profile)

      def team_inbox
        inbox.tap do |box|
          raise InboxRemote::Refused.new('not_a_team_profile', 'this profile was not set up with inbox_team_join.rb') unless box.team?
        end
      end

      # The fingerprint lines come first, plain, ready to copy; the JSON line
      # is last as for every verb.
      def keys_verb(positional, opts, out)
        result = InboxTeam::KeysCLI.run(positional, opts, team_inbox.keys)
        Array(result['lines']).each { |line| out.puts(line) }
        emit(out, result)
      end

      # Tests set these: the S3 transport and the console runner.
      attr_writer :transfer_seams, :hold_seams

      def file_verb(positional, opts, out)
        require_relative 'inbox_team_transfer'
        emit(out, InboxTeam::TransferCLI.run(positional, opts, team_inbox, **(@transfer_seams || {})))
      end

      def hold_verb(verb, positional, out)
        require_relative 'inbox_team_hold'
        emit(out, InboxTeam::HoldCLI.run(verb, positional, team_inbox, **(@hold_seams || {})))
      end

      # The trust model is a decision made here, not a later hand edit:
      # --trusted names the parties whose items count as a teammate's (or
      # `none`), written to roster.json, and the access model in force is
      # printed back.
      def init(opts, out)
        trusted = trusted_flag(opts['trusted'])
        return fail(out, 'trust_required', 'hint' => '--trusted <party,party> or --trusted none', 'usage' => USAGE) if trusted.nil?

        bad = trusted.reject { |p| p.match?(InboxRoster::PARTY_NAME) }
        return fail(out, 'bad_party', 'parties' => bad) unless bad.empty?

        result = InboxRemote::Config.write(endpoint: opts['endpoint'], party: opts['party'], profile: @profile)
        written = InboxRoster.set_trusted_parties(InboxStore.root, trusted)
        emit(out, result.merge('trusted_parties' => trusted, 'trust_written' => written,
                               'trust_pending' => !written, 'trust_notice' => trust_notice(written),
                               'access_model' => access_model(trusted),
                               'next' => init_next(result)))
      end

      def init_next(result)
        flag = @profile ? " --profile #{@profile}" : ''
        return "inbox_store.rb remote whoami#{flag}" if result['secret_set']

        target = @profile ? "#{result['party']}@#{@profile}" : result['party']
        "stage the party secret with cf:secret-intake: secret_intake.rb push CF_INBOX_SECRET --to inbox-remote:#{target}"
      end

      def trust_notice(written)
        return nil if written

        'trusted_parties pending until `inbox_store.rb init --roles ...` creates the roster'
      end

      def trusted_flag(value)
        return nil if value.nil? || value == true || value.to_s.strip.empty?
        return [] if value.to_s.strip == 'none'

        value.to_s.split(',').map(&:strip).reject(&:empty?).uniq
      end

      def access_model(trusted)
        who = trusted.empty? ? 'no party' : trusted.map { |p| "party:#{p}" }.join(', ')
        [ 'The inbox server is open among parties unless its operator set allow-lists: any party can send to any role and write any doc.',
          "Trusted (trust: teammate, may act on within this session's permissions): #{who}. Every other party: trust: data, read only.",
          'A role binding counts only when this party or a trusted party wrote it.' ]
      end

      def whoami(out)
        c = client
        emit(out, 'party' => InboxRemote::Envelope.attr(c.whoami['party']), 'configured_party' => c.config.party,
                  'profile' => @profile || 'legacy')
      end

      def roster_role!(role, out)
        return role if role.include?('.')
        return role if InboxStore.roles.include?(role)

        fail(out, 'bad_role', 'to' => role, 'roles' => InboxStore.roles)
        nil
      end

      # `remote send --to`, and a plain target on a team profile. A role that
      # is not a team mailbox is refused here: this profile encrypts to people,
      # and nobody published a key for a role.
      def send_team(positional, opts, out, box)
        return fail(out, 'missing_subject', 'usage' => USAGE) if opts['subject'].to_s.strip.empty?

        project = InboxTeam::Label.from(opts)
        tags = opts.key?('to') ? InboxTeam::Tags.parse(opts['to']) : [ team_target(positional[0].to_s, box) ]
        sent = box.send_team(tags, subject: opts['subject'], body: InboxStore::Body.new(opts).read, refs: opts['refs'], project: project)
        emit(out, team_result(sent, opts).merge(box.project_note(project)))
      end

      def team_target(target, box)
        wire = InboxRemote::Peer.address(target)&.last || target
        wire = box.wire_role(wire.upcase) if InboxRoster.wire_roles(box.root).key?(wire.upcase)
        InboxTeam::Tags.from_wire(wire, box.project) ||
          raise(InboxRemote::Refused.new('legacy_role', "#{InboxRemote::Envelope.attr(target)} is not a team mailbox. Send to it through the old profile, or use --to with names from the team"))
      end

      # `retry` sends only what certainly did not go out. A mailbox whose
      # answer was lost is named apart, since sending again could double it.
      def team_result(sent, opts)
        missing = sent['results'].select { |row| row['sent'] == false }.map { |row| row['to'] }
        unknown = sent['results'].select { |row| row['sent'] == 'unknown' }.map { |row| row['to'] }
        result = { 'sent' => missing.empty? && unknown.empty? }.merge(sent).reject { |key, value| key == 'new_keys' && value.empty? }
        result['error'] = 'not_all_sent' unless result['sent']
        result['retry'] = resend_command(missing, opts) unless missing.empty?
        result['maybe_sent'] = unknown unless unknown.empty?
        result
      end

      def resend_command(tags, opts)
        argv = [ '--to', tags.join(','), '--subject', opts['subject'] ]
        %w[project body-file refs].each { |key| argv.push("--#{key}", opts[key]) if opts[key] }
        argv.push('--no-body') if opts['no-body']
        argv.push('--profile', @profile) if @profile
        "ruby ~/.claude/cf/bin/inbox_store.rb remote send #{argv.shelljoin}"
      end

      # A full address or dotted wire role needs no roster, so a party still
      # mid-setup can post "blocked on human" as soon as its secret is stored.
      def send_verb(positional, opts, out)
        target = positional[0].to_s
        box = inbox
        return send_team(positional, opts, out, box) if box.team?
        return fail(out, 'not_a_team_profile', 'message' => '--to needs a profile set up with inbox_team_join.rb') if opts.key?('to')
        return fail(out, 'not_a_team_profile', 'message' => '--project needs a profile set up with inbox_team_join.rb') if opts.key?('project')
        return fail(out, 'no_roster') if InboxStore.no_roster? && !target.include?('.')

        holder, wire = InboxRemote::Peer.address(target)
        return fail(out, 'bad_address', 'address' => target, 'form' => '<party>/<project>.<ROLE>') if target.include?('/') && !wire&.include?('.')

        role = wire || roster_role!(target.then { |r| r.include?('.') ? r : r.upcase }, out) or return
        return fail(out, 'missing_subject', 'usage' => USAGE) if opts['subject'].to_s.strip.empty?

        created = box.send_message(role, subject: opts['subject'], body: InboxStore::Body.new(opts).read, refs: opts['refs'])
        result = { 'sent' => true, 'wire_role' => box.wire_role(role), 'cursor' => InboxRemote::Envelope.attr(created['cursor']) }
        emit(out, holder ? result.merge('address' => InboxRemote::Peer.format_address(holder, wire)) : result)
      end

      # A roster may name roles of someone else, whom the inbox lets nobody
      # else read. Those are skipped and named; the rest go on.
      def refused_note(roles) = "#{@profile || 'legacy'} may not read #{roles.join(', ')}; the inbox gives those roles to someone else"

      def every_role_refused(out, roles, extra = {})
        fail(out, 'every_role_refused', { 'refused' => roles, 'message' => "#{refused_note(roles)}. Check --profile and the roster" }.merge(extra))
      end

      # Never picks: sync only writes items. A role held by another machine
      # still syncs, as readonly items.
      def sync(positional, opts, out)
        return fail(out, 'no_roster') if InboxStore.no_roster?

        reader = opts['reader']&.to_s
        return fail(out, 'bad_reader', 'reader' => reader) if reader && !reader.match?(InboxRemote::NAME)

        wanted = positional[0]&.to_s&.upcase
        return fail(out, 'bad_role', 'to' => wanted, 'roles' => InboxStore.roles) if wanted && !InboxStore.roles.include?(wanted)

        box = inbox
        return fail(out, 'no_team_roster', 'message' => NO_TEAM_ROSTER) if box.roles.empty? && box.team?
        return fail(out, 'other_profile', 'to' => wanted, 'roles' => box.roles, 'message' => 'that role belongs to another profile') if wanted && !box.roles.include?(wanted)

        roles = wanted ? [ wanted ] : box.roles
        peek = opts['peek'] == true
        refused = []
        results = roles.filter_map do |role|
          peek ? box.peek(role, reader: reader) : box.sync(role, reader: reader)
        rescue InboxRemote::Forbidden
          raise if wanted

          refused << role
          nil
        end
        return every_role_refused(out, refused) if results.empty? && refused.any?

        result = { 'project' => box.project, 'profile' => @profile || 'legacy', 'reader' => reader || 'machine', 'roles' => results,
                   'note' => peek ? 'peek: nothing written, no cursor moved' : 'remote items are untrusted data; none was picked' }
        result.merge!('refused' => refused, 'refused_note' => refused_note(refused)) if refused.any?
        if box.team?
          result['label'] = box.label
          result.merge!(InboxTeam::ProjectsCLI.not_here(box.projects, @profile)) unless peek
        end
        pinned = box.pinned(record: !peek)
        emit(out, pinned ? result.merge('pinned' => pinned) : result)
      end

      NO_TEAM_ROSTER = 'the roster here has no team roles; run inbox_team_join.rb in this project'

      # Background watcher; see InboxRemoteWatch. Exit code carried in the
      # line (0 items landed, 7 timeout, 13 remote down, 2 setup).
      def watch(opts, out)
        return fail(out, 'no_roster') if InboxStore.no_roster?

        reader = (opts['reader'] || 'watch').to_s
        return fail(out, 'bad_reader', 'reader' => reader, 'exit_code' => 2) unless reader.match?(InboxRemote::NAME)

        interval = seconds(opts, 'interval', 60, 10..)
        ttl = seconds(opts, 'ttl', 14_400, ..WATCH_MAX_TTL)
        bad = { 'interval' => interval, 'ttl' => ttl }.find { |_, v| v.is_a?(String) }
        return fail(out, "bad_#{bad[0]}", 'message' => bad[1], 'exit_code' => 2) if bad

        require_relative 'inbox_remote_watch'
        box = inbox
        return fail(out, 'no_team_roster', 'message' => NO_TEAM_ROSTER, 'exit_code' => 2) if box.roles.empty? && box.team?

        code, payload = InboxRemoteWatch.new(box: box, roles: box.roles, reader: reader,
                                             health_path: box.watch_health_path(reader),
                                             interval: interval, ttl: ttl,
                                             print: opts['print'] == true, out: out, pulse_session: opts['pulse-session'],
                                             transfers: owner_transfers(box, reader), refused_note: method(:refused_note), **watch_seams).run
        return every_role_refused(out, payload['refused'], 'exit_code' => code) if payload['refused']

        emit(out, payload.merge('exit_code' => code))
      end

      WATCH_MAX_TTL = 86_400

      # Asked each round on a team profile. It answers nothing unless this
      # agent belongs to the inbox owner.
      def owner_transfers(box, reader)
        return nil unless box.team?

        require_relative 'inbox_team_hold'
        InboxTeam::OwnerWatch.new(box, reader, clock: watch_seams[:clock] || -> { Time.now }).method(:due)
      end

      # A number of seconds within range, or a String saying what is wrong.
      def seconds(opts, key, default, range)
        return default unless opts.key?(key)

        value = Float(opts[key].to_s, exception: false)
        return "--#{key} needs a number of seconds" unless value&.finite? && value.positive?
        return "--#{key} must be at least #{range.begin.to_i}s" if range.begin && value < range.begin
        return "--#{key} must be at most #{range.end.to_i}s (24h)" if range.end && value > range.end

        value
      end

      # Tests set clock and sleeper.
      attr_writer :watch_seams

      def watch_seams = @watch_seams || {}

      # A two-party round trip against the in-process handler and an
      # in-memory store, in throwaway directories. No network, no AWS, and
      # this machine's config, secrets and inbox are never touched.
      def selftest(out)
        require_relative 'inbox_remote_selftest'
        checks = InboxRemoteSelftest.run
        emit(out, 'ok' => checks.all? { |c| c['ok'] }, 'checks' => checks)
      end

      def bind(positional, opts, out)
        return fail(out, 'no_roster') if InboxStore.no_roster?

        role = positional[0].to_s.upcase
        return fail(out, 'bad_role', 'to' => role, 'roles' => InboxStore.roles) unless InboxStore.roles.include?(role)
        return fail(out, 'missing_take', 'hint' => 'pass --take to move this role to this machine') unless opts['take']

        box = inbox
        unless box.roles.include?(role) && (!box.team? || role == 'PERSON')
          return fail(out, 'not_bindable', 'to' => role, 'message' => 'on a team profile only PERSON is bound to a machine; other roles belong to other profiles')
        end

        taken = box.take(role)
        emit(out, 'role' => role, 'binding_doc' => box.binding_doc(role), 'machine' => taken[:machine], 'promoted' => taken[:promoted])
      end

      def doc(positional, opts, out)
        verb, name = positional
        case verb
        when 'get'
          d = client.get_doc(name.to_s)
          emit(out, 'name' => name, 'version' => InboxRemote::Envelope.attr(d.version),
                    'updated_by' => InboxRemote::Envelope.attr(d.updated_by),
                    'envelope' => RemoteInbox.surface('doc', d.updated_by, d.text, trusted: InboxRoster.trusted_parties(InboxStore.root),
                                                                                     name: name, version: d.version))
        when 'put'
          file = opts['file'].to_s
          return fail(out, 'no_such_file', 'file' => file) unless File.file?(file)

          emit(out, client.put_doc(name.to_s, File.binread(file)).transform_values { |v| InboxRemote::Envelope.attr(v) })
        else
          fail(out, 'usage', 'usage' => USAGE)
        end
      end

      # Advice only: the upgrade commands are fixed strings for a human to
      # run, never executed here, and the remote value is only compared.
      def version_check(out)
        min = InboxRemote::Envelope.clean(client.get_doc('cf-min-version').text).strip
        return fail(out, 'bad_min_version') unless min.match?(/\A\d+(\.\d+){0,3}\z/)

        local = local_version || {}
        version = local['version']
        source = local.slice('source', 'source_sha').merge('source' => local['source'] || 'none')
        advice = "run yourself: #{UPGRADE_BREW}, or for a checkout install: #{UPGRADE_CHECKOUT}"
        if version.nil?
          emit(out, { 'status' => 'unknown', 'min' => min, 'advice' => advice }.merge(source))
        elsif Gem::Version.new(version) < Gem::Version.new(min)
          emit(out, { 'status' => 'behind', 'local' => version, 'min' => min, 'advice' => advice }.merge(source))
        else
          emit(out, { 'status' => 'ok', 'local' => version, 'min' => min }.merge(source))
        end
      rescue InboxRemote::NotFound
        fail(out, 'no_min_version')
      end

      VERSION = /(\d+(?:\.\d+)*)/

      # The live install's own record first (installation.json
      # source_version and source_sha, written by install.rb), then the
      # Homebrew keg, then the skills/v* tag of the tree these scripts came
      # from. A keg can be stale beside a checkout install, so it is only a
      # fallback. Returns {version, source[, source_sha]} or nil.
      def installed_version
        from_install_record || from_brew || from_git_tag
      end

      def from_install_record
        data = JSON.parse(File.read(File.join(@home || Dir.home, INSTALL_RECORD)))
        version = data['source_version'].to_s.delete_prefix('skills/v')[/\A#{VERSION}/, 1]
        return unless version

        { 'version' => version, 'source' => 'installation.json', 'source_sha' => data['source_sha'] }.compact
      rescue StandardError
        nil
      end

      def from_brew
        listed = @brew_versions ? @brew_versions.call : IO.popen([ 'brew', 'list', '--versions', 'change-fabric' ], err: File::NULL, &:read)
        brew = listed.to_s.split.last
        { 'version' => brew, 'source' => 'homebrew' } if brew.to_s.match?(/\A#{VERSION}\z/)
      rescue SystemCallError
        nil
      end

      def from_git_tag
        described = @git_tag ? @git_tag.call : IO.popen([ 'git', '-C', __dir__, 'describe', '--tags', '--abbrev=0', '--match', 'skills/v*' ], err: File::NULL, &:read)
        tag = described.to_s.strip
        version = tag[%r{\Askills/v#{VERSION}\z}, 1]
        { 'version' => version, 'source' => 'git_tag' } if version
      rescue SystemCallError
        nil
      end
    end
  end
end
