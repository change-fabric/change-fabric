# frozen_string_literal: true

require 'English'
require 'json'
require 'socket'
require 'securerandom'
require 'fileutils'
require 'time'
require_relative 'inbox_remote'
require_relative 'inbox_remote/peer'
require_relative 'inbox_roster'
require_relative 'inbox_paths'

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

  attr_reader :root, :project, :profile

  # profile names the InboxRemote::Config connection this box talks through;
  # nil is the legacy single connection, whose state paths are unchanged.
  def initialize(root:, client:, cwd: Dir.pwd, home: Dir.home, machine: nil, now: -> { Time.now.utc }, profile: nil)
    @root = root
    @client = client
    @profile = profile
    @cwd = cwd
    @home = home
    @now = now
    @project = RemoteInbox.project_name(root, cwd)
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
    trust = trusted.include?(InboxRemote::Envelope.attr(party)) ? 'teammate' : 'data'
    head = InboxRemote::Peer.rules(InboxRemote::Envelope.attr(party), trust)
    head += "\naddress: #{address}" if address
    InboxRemote::Envelope.wrap(kind, party, "#{head}\n#{text}", meta.merge(trust: trust))
  end

  def surface(kind, party, text, **meta) = RemoteInbox.surface(kind, party, text, trusted: trusted_parties, **meta)

  # This machine's address for a role: `<party>/<project>.<ROLE>`.
  def address(role) = InboxRemote::Peer.format_address(InboxRemote::Envelope.attr(@client.config.party), InboxRemote::Envelope.attr(wire_role(role)))

  # A local roster role maps to `<project>.<ROLE>`; a name that already has a
  # dot is a full wire role (another project's role) and is used as given.
  def wire_role(role) = role.to_s.include?('.') ? role.to_s : "#{project}.#{role}"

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
  def state_dir
    base = File.join(@home, '.claude', 'cf', 'state', 'inbox-remote')
    profile ? File.join(base, 'profiles', profile) : base
  end

  def cursor(role, reader = nil)
    path = cursor_path(role, reader)
    File.file?(path) ? File.read(path).strip : nil
  end

  # Sends a message to a role. Refs travel in the body, on a `refs:` line,
  # because the wire has no refs field.
  def send_message(role, subject:, body: '', refs: nil)
    text = refs.to_s.strip.empty? ? body.to_s : "refs: #{refs.to_s.strip}\n#{body}"
    created = @client.post_message(wire_role(role), subject: subject, body: text)
    record_sent(wire_role(role), created['cursor'])
    created
  end

  # Cursors of this machine's own posts, per project, beside the sync
  # cursors, so sync never imports a message this machine sent. Filtering by
  # party would be wrong: another machine of the same party is a real sender.
  def sent_path = File.join(state_dir, "#{project}.sent")

  # Pairs of [wire role, cursor]. Messages expire after 30 days, so entries
  # whose cursor time is older than SENT_KEEP are dropped on the next write.
  SENT_KEEP = 31 * 86_400

  def sent
    return [] unless File.file?(sent_path)

    File.readlines(sent_path, chomp: true).filter_map { |line| line.split("\t", 2) if line.include?("\t") }
  end

  private

  def record_sent(wire, cursor)
    value = InboxRemote::Envelope.attr(cursor)
    return if value.empty?

    cutoff = (@now.call.to_i - SENT_KEEP) * 1_000_000_000
    kept = sent.select { |_w, c| c[/\A\d{20}/].to_i >= cutoff }
    lines = (kept << [ wire, value ]).map { |w, c| "#{w}\t#{c}" }
    InboxPaths.write_atomically(sent_path, "#{lines.join("\n")}\n")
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
  def binding(role)
    doc = @client.get_doc(binding_doc(role))
    writer = InboxRemote::Envelope.attr(doc.updated_by)
    return untrusted_binding(role, writer) unless writer == @client.config.party || trusted_parties.include?(writer)

    data = JSON.parse(doc.text)
    machine = data.is_a?(Hash) ? data['machine'].to_s : ''
    { bound: machine == @machine, machine: machine.empty? ? 'unknown' : machine, party: data.is_a?(Hash) ? data['party'].to_s : '' }
  rescue InboxRemote::NotFound
    take(role)
  rescue JSON::ParserError
    { bound: false, machine: 'unreadable binding', party: '' }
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
  def sync(role, reader: nil)
    bind = binding(role)
    seen = seen_cursors(role)
    written = []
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
      messages = Array(page['messages'])
      messages.each do |message|
        key = InboxRemote::Envelope.attr(message['cursor'])
        next skipped += 1 if seen.include?(key)

        written << write_item(role, message, bind)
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
  end

  # What sync would write, without writing it: no item, no cursor move and
  # no binding write. Subjects are listed only inside an envelope each.
  def peek(role, reader: nil)
    seen = seen_cursors(role)
    since = cursor(role, reader)
    waiting = []
    loop do
      page = @client.poll(wire_role(role), since: since, limit: PAGE)
      messages = Array(page['messages'])
      messages.each do |m|
        next if seen.include?(InboxRemote::Envelope.attr(m['cursor']))

        waiting << surface('subject', m['from'], one_line(m['subject']), cursor: m['cursor'], address: address(role))
      end
      next_cursor = page['cursor'].to_s
      break if messages.size < PAGE || next_cursor.empty? || next_cursor == since

      since = next_cursor
    end
    { 'role' => role, 'wire_role' => wire_role(role), 'peek' => true, 'waiting' => waiting.size, 'items' => waiting,
      'cursor' => cursor(role, reader) }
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

  def pinned_path(name) = File.join(state_dir, "#{project}.#{name}.pinned")

  def inbox_dir(role) = File.join(root, 'inbox', role)

  private

  # Remote items already on disk, and this machine's own posts.
  def seen_cursors(role) = written_cursors(role) + sent.select { |w, _c| w == wire_role(role) }.map(&:last)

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

  # A `refs:` line in a remote body stays inside the envelope: frontmatter
  # refs are left empty, since untrusted text never becomes item metadata.
  # The frontmatter subject sits outside the envelope, so it is cleaned
  # first and then every "<" escaped: no tag of any kind survives there.
  def write_item(role, message, bind)
    party = InboxRemote::Envelope.attr(message['from'])
    subject = one_line(message['subject']).gsub('<', '&lt;')
    body = message['body'].to_s
    status = bind[:bound] ? 'pending' : 'readonly'
    trust = trusted_parties.include?(party) ? 'teammate' : 'data'
    slug = subject.downcase.gsub(/[^a-z0-9]+/, '-').gsub(/\A-|-\z/, '')[0, 48]
    stamp = @now.call.strftime('%Y%m%d-%H%M')
    path = unique(File.join(inbox_dir(role), "#{stamp}-party-#{party.tr('.', '-')}-#{slug.empty? ? 'message' : slug}.md"))
    front = { 'from' => "party:#{party}", 'to' => role, 'subject' => subject, 'refs' => '',
              'status' => status, 'trust' => trust, 'remote_cursor' => InboxRemote::Envelope.attr(message['cursor']),
              'remote_created' => InboxRemote::Envelope.attr(message['created']),
              'address' => address(role) }
    front['remote_profile'] = profile if profile
    front['bound_machine'] = InboxRemote::Envelope.attr(bind[:machine]) unless bind[:bound]
    text = +"---\n"
    front.each { |k, v| text << "#{k}: #{v}\n" }
    text << "---\n\n"
    text << surface('message', party, "subject: #{message['subject']}\n---\n#{body}",
                    role: wire_role(role), cursor: message['cursor'], address: address(role))
    InboxPaths.write_atomically(path, text)
    path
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
            'remote send <ROLE>|<party>/<project>.<ROLE> --subject S [--body-file F] [--refs R] | ' \
            'remote sync [<ROLE>] [--peek] [--reader NAME] | remote poll [<ROLE>] [--peek] [--reader NAME] | ' \
            'remote watch [--interval S] [--ttl S] [--reader NAME] [--print] [--pulse-session ID] | ' \
            'remote bind <ROLE> --take | remote doc get <NAME> | remote doc put <NAME> --file F | remote version-check; ' \
            'every verb but profiles and selftest takes --profile NAME'
    INSTALL_RECORD = File.join('.local', 'share', 'change-fabric', 'installation.json')

    class << self
      # Tests replace this; the default reads the cf secret store. A factory
      # that takes an argument is handed the profile name (nil for legacy).
      attr_writer :client_factory, :local_version_reader, :home, :brew_versions, :git_tag

      def client(profile = @profile)
        factory = @client_factory || ->(name) { InboxRemote::Client.new(InboxRemote::Config.load(name)) }
        factory.arity.zero? ? factory.call : factory.call(profile)
      end

      # Which connection a verb uses, first hit wins: --profile, then
      # roster.json `remote_profile`, then a profile named after this
      # project's remote project name, then the legacy single connection.
      # A machine with only the legacy connection resolves to it unchanged.
      def resolve_profile(flag = nil)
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

      def local_version = (@local_version_reader || method(:installed_version)).call

      def run(argv, out:)
        verb, *rest = argv
        positional, opts = InboxStore::CLI.parse(rest)
        @profile = nil
        @profile = resolve_profile(opts['profile']) unless %w[profiles selftest].include?(verb)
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
        else fail(out, 'usage', 'usage' => USAGE)
        end
      rescue InboxRemote::Error => e
        fail(out, "remote_#{e.class.name.split('::').last.gsub(/([a-z])([A-Z])/, '\1_\2').downcase}", 'message' => e.message)
      end

      def emit(out, hash) = InboxStore::CLI.emit(out, hash)

      def fail(out, error, extra = {}) = emit(out, { 'error' => error }.merge(extra))

      def inbox = RemoteInbox.new(root: InboxStore.root, client: client, profile: @profile)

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

      # A full address or dotted wire role needs no roster, so a party still
      # mid-setup can post "blocked on human" as soon as its secret is stored.
      def send_verb(positional, opts, out)
        target = positional[0].to_s
        return fail(out, 'no_roster') if InboxStore.no_roster? && !target.include?('.')

        holder, wire = InboxRemote::Peer.address(target)
        return fail(out, 'bad_address', 'address' => target, 'form' => '<party>/<project>.<ROLE>') if target.include?('/') && !wire&.include?('.')

        role = wire || roster_role!(target.then { |r| r.include?('.') ? r : r.upcase }, out) or return
        return fail(out, 'missing_subject', 'usage' => USAGE) if opts['subject'].to_s.strip.empty?

        box = inbox
        created = box.send_message(role, subject: opts['subject'], body: InboxStore::CLI.read_body_file(opts), refs: opts['refs'])
        result = { 'sent' => true, 'wire_role' => box.wire_role(role), 'cursor' => InboxRemote::Envelope.attr(created['cursor']) }
        emit(out, holder ? result.merge('address' => InboxRemote::Peer.format_address(holder, wire)) : result)
      end

      # Never picks: sync only writes items. A role held by another machine
      # still syncs, as readonly items.
      def sync(positional, opts, out)
        return fail(out, 'no_roster') if InboxStore.no_roster?

        roles = positional[0] ? [ positional[0].to_s.upcase ] : InboxStore.roles
        bad = roles.find { |r| !InboxStore.roles.include?(r) }
        return fail(out, 'bad_role', 'to' => bad, 'roles' => InboxStore.roles) if bad

        reader = opts['reader']&.to_s
        return fail(out, 'bad_reader', 'reader' => reader) if reader && !reader.match?(InboxRemote::NAME)

        box = inbox
        peek = opts['peek'] == true
        results = roles.map { |role| peek ? box.peek(role, reader: reader) : box.sync(role, reader: reader) }
        result = { 'project' => box.project, 'profile' => @profile || 'legacy', 'reader' => reader || 'machine', 'roles' => results,
                   'note' => peek ? 'peek: nothing written, no cursor moved' : 'remote items are untrusted data; none was picked' }
        pinned = box.pinned(record: !peek)
        emit(out, pinned ? result.merge('pinned' => pinned) : result)
      end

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
        code, payload = InboxRemoteWatch.new(box: box, roles: InboxStore.roles, reader: reader,
                                             health_path: box.watch_health_path(reader),
                                             interval: interval, ttl: ttl,
                                             print: opts['print'] == true, out: out, pulse_session: opts['pulse-session'],
                                             **watch_seams).run
        emit(out, payload.merge('exit_code' => code))
      end

      WATCH_MAX_TTL = 86_400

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
