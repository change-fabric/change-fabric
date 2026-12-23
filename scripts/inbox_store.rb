#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'time'
require 'fileutils'
require 'io/wait'

# Run as the command, this file is not a loaded feature, so a verb's own
# `require_relative 'inbox_store'` would load it again and run the command twice.
$LOADED_FEATURES.push(*[ File.expand_path(__FILE__), File.realpath(__FILE__) ].uniq) if __FILE__ == $PROGRAM_NAME

require_relative 'inbox_paths'
require_relative 'inbox_roster'

# A generic team inbox, as a CLI instead of hand-edited markdown. Every
# failure this replaces was a hand-editing failure: a handoff logged in
# LEDGER.md with no inbox file behind it, a handoff written inside another
# role's status file, and a read-modify-write race that duplicated a ledger
# line. So: LEDGER.md is append-only and this is its only writer, every
# timestamp comes from the real clock, and the role vocabulary is a closed
# set that is validated rather than remembered (from roster.json, never
# hardcoded here).
#
# This file must stay tracked in change-fabric. install.rb's place_hooks
# reconciles ~/.claude/cf/bin against the installed manifest from
# scripts/*.rb alone, so an untracked script living in that directory does
# not survive the next install with no copy anywhere. Do not "tidy" this back
# out of the repo.
module InboxStore
  STATUSES = %w[pending in-progress done blocked note ack].freeze
  MAX_CLAUSE = 200

  def self.root
    raw = InboxPaths.root
    File.realpath(raw)
  rescue SystemCallError
    File.expand_path(raw)
  end

  def self.root_source = InboxPaths.root_source

  def self.inbox_dir(role) = File.join(root, 'inbox', role)

  def self.done_dir = File.join(root, 'done')

  def self.ledger_path = File.join(root, 'LEDGER.md')

  def self.status_path(role) = File.join(root, 'status', "#{role}.md")

  def self.roles = InboxRoster.roles(root)

  def self.humans = InboxRoster.humans(root)

  def self.actors = InboxRoster.actors(root)

  def self.normalize_actor(value) = InboxRoster.normalize_actor(root, value)

  def self.sessions = InboxRoster.sessions(root)

  def self.session_name(role) = InboxRoster.session_name(root, role)

  def self.no_roster? = InboxRoster.no_roster?(root)

  def self.now = Time.now.utc

  def self.stamp_minute(time = now) = time.strftime('%Y-%m-%d %H:%M')

  def self.file_stamp(time = now) = time.strftime('%Y%m%d-%H%M')

  def self.slugify(text)
    text.to_s.downcase.gsub(/[^a-z0-9]+/, '-').gsub(/\A-|-\z/, '')[0, 48]
  end

  # One open, one write, one close. Two sessions appending concurrently
  # interleave whole lines at worst; neither can lose the other's line, which
  # is exactly what the read-modify-write pattern this replaces could not
  # promise.
  def self.append_ledger(line)
    FileUtils.mkdir_p(root)
    File.open(ledger_path, 'a') { |file| file.write("#{line}\n") }
    line
  end

  # No caller can bypass the cap: this is the only place a clause reaches the
  # ledger line, called from inside ledger_line itself.
  def self.clamp_clause(text)
    flat = text.to_s.gsub(/\s+/, ' ').strip
    return flat if flat.length <= MAX_CLAUSE

    "#{flat[0, MAX_CLAUSE]} ...(truncated, see item body)"
  end

  def self.ledger_line(from, to, status, slug, clause)
    "#{stamp_minute} #{from}->#{to} #{status} #{slug} - #{clamp_clause(clause)}"
  end

  def self.write_atomically(path, content) = InboxPaths.write_atomically(path, content)

  # Writes one item file: frontmatter plus body, atomically. Shared by
  # append (one recipient) and announce (one call per configured role).
  def self.write_item(path, from:, to:, subject:, refs:, status:, body:)
    text = +"---\nfrom: #{from}\nto: #{to}\nsubject: #{subject}\nrefs: #{refs}\nstatus: #{status}\n---\n\n"
    text << body
    text << "\n" unless text.end_with?("\n")
    write_atomically(path, text)
  end

  def self.frontmatter(text)
    match = text.match(/\A---\n(.*?)\n---\n/m)
    return {} unless match

    match[1].each_line.each_with_object({}) do |line, memo|
      key, value = line.split(':', 2)
      memo[key.to_s.strip] = value.to_s.strip if key && value
    end
  rescue StandardError
    {}
  end

  def self.set_status(path, status)
    text = File.read(path)
    updated = text.sub(/^status:.*$/, "status: #{status}")
    write_atomically(path, updated)
    updated
  end

  # Pending items for a role, oldest first. The filename carries the UTC stamp
  # that orders them, so a plain sort is the chronological sort.
  def self.pending(role)
    Dir.glob(File.join(inbox_dir(role), '*.md')).sort.filter_map do |path|
      meta = frontmatter(File.read(path))
      next if meta['status'] == 'done' || meta['status'] == 'fyi'

      item = { 'path' => path, 'from' => meta['from'], 'to' => meta['to'],
               'subject' => meta['subject'], 'refs' => meta['refs'],
               'status' => meta['status'] || 'pending' }
      # Remote items carry their trust level and, when another machine holds
      # the role, the machine that does.
      TEAM_FIELDS.each { |key| item[key] = meta[key] if meta[key] }
      item
    end
  rescue StandardError
    []
  end

  # What a remote item may carry beyond a local one. All of it is written by
  # RemoteInbox from checked names and ids, never free sender text.
  TEAM_FIELDS = %w[trust bound_machine address sealed unreadable tagged file file_size transfer].freeze
  # Messages can be read for 7 days, so a team notice is listed that long.
  NOTICE_AGE = 7 * 86_400

  # Set on the server's own notice about a large transfer, and only there: the
  # party name is one no signer can hold, and RemoteInbox writes `sealed` and
  # `transfer` for team items alone.
  def self.transfer_of(item)
    return nil unless item['from'] == 'party:inbox-system' && item['sealed'] == 'false'

    item['transfer'].to_s[/\A[0-9a-f]{16,64}\z/]
  end

  # The one line shown for such a notice, in place of its text.
  def self.decision_line(id) = "transfer #{id} needs your decision: run remote transfers, then ask with AskUserQuestion"

  # The everyone mailbox: read-only items `pending` leaves out, newest first,
  # none older than `age` seconds. Empty without the team role.
  def self.notices(age: NOTICE_AGE)
    return [] unless InboxRoster.wire_roles(root).key?('EVERYONE')

    Dir.glob(File.join(inbox_dir('EVERYONE'), '*.md')).filter_map do |path|
      meta = frontmatter(File.read(path))
      next unless meta['status'] == 'fyi' && meta['remote_cursor']

      # One parked for another folder counts from when it got here.
      since = meta['remote_arrived'] ? meta['remote_arrived'].to_i : meta['remote_cursor'][/\A\d{20}/].to_i / 1_000_000_000
      next if since < now.to_i - age

      item = { 'path' => path, 'from' => meta['from'], 'to' => meta['to'], 'subject' => meta['subject'], 'refs' => meta['refs'], 'status' => 'fyi' }
      TEAM_FIELDS.each { |key| item[key] = meta[key] if meta[key] }
      [ [ since, meta['remote_cursor'] ], item ]
    end.sort_by(&:first).reverse.map(&:last)
  rescue StandardError
    []
  end

  def self.ledger_tail(count = 8)
    File.readlines(ledger_path).map(&:chomp).reject { |l| l.empty? || l.start_with?('#') }.last(count)
  rescue StandardError
    []
  end

  # The only paths the inbox capability ever writes. A shared root -- the
  # project root itself, or a directory inside another worktree -- can carry
  # unrelated tracked or staged changes; scoping every git call to exactly
  # these paths keeps a session-end commit from ever picking those up, no
  # matter what else lives alongside the inbox tree.
  OWNED_PATHS = [ 'inbox', 'done', 'status', 'LEDGER.md', 'roster.json' ].freeze

  def self.owned_paths
    OWNED_PATHS.select { |rel| File.exist?(File.join(root, rel)) }
  end

  # Every owned top-level entry that git status --porcelain reports as
  # changed, restricted to OWNED_PATHS so a shared root's unrelated tracked
  # or staged changes never surface here. A directory with no changes under
  # it is left out entirely rather than passed through as an empty pathspec,
  # which `git commit -- <path>` treats as "nothing matched" and fails.
  #
  # -z gives NUL-terminated, unquoted records instead of the default
  # human-readable format, which wraps a path containing whitespace or other
  # special characters in double quotes; slicing those quote characters into
  # the pathspec makes the subsequent add/commit match nothing. A rename
  # record carries two NUL-separated paths (old, then new); both are real
  # paths worth including.
  def self.dirty_paths
    paths = owned_paths
    return [] if paths.empty?

    out = IO.popen([ 'git', '-C', root, 'status', '--porcelain', '-z', '--', *paths ], err: File::NULL, &:read)
    records = out.to_s.split("\0")
    result = []
    until records.empty?
      entry = records.shift
      next unless entry && entry.length > 3

      status = entry[0, 2]
      result << entry[3..]
      result << records.shift if status.include?('R') || status.include?('C')
    end
    result.compact.reject(&:empty?)
  rescue StandardError
    []
  end

  # No shell, so no quoting question about the root path at all.
  def self.dirty?
    !dirty_paths.empty?
  end

  def self.commit(role)
    paths = dirty_paths
    return { 'committed' => false, 'reason' => 'clean' } if paths.empty?

    message = "#{role || 'auto'}: #{now.strftime('%Y-%m-%d %H:%M:%S')} UTC"
    system('git', '-C', root, 'add', '--', *paths, out: File::NULL, err: File::NULL)
    ok = system('git', '-C', root, 'commit', '-q', '-m', message, '--', *paths, out: File::NULL, err: File::NULL)
    { 'committed' => !!ok, 'message' => message }
  rescue StandardError => e
    { 'committed' => false, 'reason' => e.class.name }
  end

  # The text of a message, or a refusal before anything is written or sent. An
  # empty body is refused unless --no-body says so: it used to be sent as if all
  # were well.
  class Body
    class Refused < StandardError
      attr_reader :code

      def initialize(code, message)
        super(message)
        @code = code
      end
    end

    STDIN_NAMES = %w[- /dev/stdin /dev/fd/0].freeze
    MAX_BYTES = 1024 * 1024
    HOW = 'Give the text with --body-file FILE, or pipe it in (--body-file - waits longer for it). To send only a subject, add --no-body.'

    SILENT = 'If a message is coming, add --body-file -; if not, add --no-body.'

    # Agents often run these with a stdin that is open and never written to, so
    # each wait for data ends: for the first byte (longer when asked for with
    # `-`) and between two reads.
    WAITS = { piped: 2, asked: 30, idle: 10 }.freeze

    class << self
      attr_writer :waits

      def waits = @waits || WAITS
    end

    def initialize(opts, input: $stdin)
      @opts = opts
      @input = input
    end

    # `optional`: a file send, whose message may be left out.
    def read(optional: false)
      raise Refused.new('bad_flag', "There is no --body. #{HOW}") if @opts.key?('body')

      named = @opts.key?('body-file')
      raise Refused.new('bad_flag', '--no-body and --body-file exclude each other') if named && @opts['no-body']
      return '' if @opts['no-body']

      text = (named ? from_name(@opts['body-file'].to_s) : piped).dup.force_encoding(Encoding::UTF_8)
      raise Refused.new('bad_encoding', 'Nothing was sent: the text is not valid UTF-8') unless text.valid_encoding?
      return text unless text.strip.empty?
      raise Refused.new('stdin_silent', "Nothing was sent: stdin is open but gave no text in time. #{SILENT}") if optional && @silent && !named
      return '' if optional && !named

      raise Refused.new('empty_body', "Nothing was sent: the message has no text. #{HOW}")
    end

    private

    def from_name(name)
      return from_stdin(:asked) if STDIN_NAMES.include?(name)
      raise Refused.new('no_such_file', "Nothing was sent: no such body file: #{name}") if !File.exist?(name) || File.directory?(name)

      return File.read(name) if File.file?(name)

      # A pipe such as <(cmd): NONBLOCK, or one with no writer never opens.
      File.open(name, File::RDONLY | File::NONBLOCK) { |pipe| drain(pipe, :asked) }
    rescue SystemCallError => e
      raise Refused.new('unreadable_body_file', "Nothing was sent: cannot read the body file (#{e.class.name})")
    end

    # Text that came in this way is marked, so a printed retry command says so.
    def piped
      from_stdin(:piped).tap { |text| @opts['body-file'] = '-' unless text.strip.empty? }
    end

    def from_stdin(first)
      return '' if @input.nil? || @input.closed? || @input.tty?

      drain(@input, first)
    end

    def drain(input, first)
      text = String.new(encoding: Encoding::BINARY)
      wait = self.class.waits.fetch(first)
      loop do
        unless input.wait_readable(wait)
          @silent = true
          return text if text.empty?

          raise Refused.new('body_cut_off', 'Nothing was sent: the piped text stopped before its end')
        end
        text << input.readpartial(64 * 1024)
        raise Refused.new('body_too_large', "Nothing was sent: the piped text is over #{MAX_BYTES / 1024} KB") if text.bytesize > MAX_BYTES

        wait = self.class.waits.fetch(:idle)
      end
    rescue EOFError
      text
    end
  end

  class CLI
    USAGE = 'inbox_store.rb init --roles A,B,C | root | ' \
            'append <TO> --from <FROM> --subject S [--refs R] --body-file F|-|--no-body | ' \
            'announce --from <ROLE> --subject S --body-file F|-|--no-body [--refs R] [--remote [--project P|all]] | ' \
            'bind <ROLE> [--session-name NAME] [--session ID] | ' \
            'list [--role R] [--json] | pick <path> | done <path> [--clause C] [--note N] [--blocked] | ' \
            'unblock <path> | ' \
            'ledger <FROM> <TO> <status> <slug> <clause> | status [--role R] | stamp <ROLE> | ' \
            'commit [--role R] | remote <verb> (run remote alone for its usage)'

    # Loaded only here, so the local verbs and the prompt hook never load the
    # network client.
    def self.remote(argv, out)
      require_relative 'inbox_remote_sync'
      RemoteInbox::CLI.run(argv, out: out)
    end

    def self.run(argv, out: $stdout)
      command, *rest = argv
      positional, opts = parse(rest)
      case command
      when 'init' then init(opts, out)
      when 'root' then root_verb(out)
      when 'append' then append(positional, opts, out)
      when 'announce' then announce(opts, out)
      when 'bind' then bind(positional, opts, out)
      when 'list' then list(opts, out)
      when 'pick' then pick(positional, out)
      when 'done' then done(positional, opts, out)
      when 'unblock' then unblock(positional, out)
      when 'ledger' then ledger(positional, out)
      when 'status' then status(opts, out)
      when 'stamp' then stamp(positional, out)
      when 'commit' then commit(opts, out)
      when 'remote' then remote(rest, out)
      else emit(out, 'error' => 'usage', 'usage' => USAGE)
      end
    rescue Body::Refused => e
      fail(out, e.code, 'message' => e.message)
    end

    def self.emit(out, hash)
      out.puts(JSON.generate(hash))
      hash
    end

    def self.init(opts, out)
      roles = opts['roles'].to_s.split(',').map { |r| r.strip.upcase }.reject(&:empty?)
      return fail(out, 'missing_roles', 'usage' => USAGE) if roles.empty?

      bad_role = roles.find { |role| !safe_role?(role) }
      return fail(out, 'bad_role', 'role' => bad_role) if bad_role

      root = InboxStore.root
      return fail(out, 'roster_exists', 'path' => InboxRoster.path(root)) if File.exist?(InboxRoster.path(root))

      FileUtils.mkdir_p(root)
      roles.each { |role| FileUtils.mkdir_p(InboxStore.inbox_dir(role)) }
      FileUtils.mkdir_p(InboxStore.done_dir)
      FileUtils.mkdir_p(File.join(InboxStore.done_dir, 'artifacts'))
      FileUtils.mkdir_p(File.join(root, 'status'))
      FileUtils.mkdir_p(File.join(root, 'ledger'))
      FileUtils.touch(InboxStore.ledger_path)
      InboxRoster.write(root, roles: roles)
      emit(out, 'root' => root, 'source' => InboxStore.root_source, 'roles' => roles)
    end

    # One definition of a safe name, shared with the roster loader so a
    # hand-edited or legacy roster.json is held to exactly the rule `init`
    # enforces here.
    def self.safe_role?(role) = InboxRoster.safe_name?(role)

    def self.root_verb(out)
      emit(out, 'root' => InboxStore.root, 'source' => InboxStore.root_source)
    end

    BOOLEAN_FLAGS = %w[blocked json no-body no-wait peek print remote take team].freeze

    def self.parse(argv)
      positional = []
      opts = {}
      index = 0
      while index < argv.length
        token = argv[index]
        if token.start_with?('--')
          key = token.sub(/\A--/, '')
          if BOOLEAN_FLAGS.include?(key)
            opts[key] = true
          else
            opts[key] = argv[index += 1]
          end
        else
          positional << token
        end
        index += 1
      end
      [ positional, opts ]
    end

    def self.fail(out, error, extra = {})
      emit(out, { 'error' => error }.merge(extra))
    end

    def self.append(positional, opts, out)
      return fail(out, 'no_roster') if InboxStore.no_roster?

      to = positional[0].to_s.upcase
      from = InboxStore.normalize_actor(opts['from'])
      subject = opts['subject'].to_s
      return fail(out, 'bad_role', 'to' => to, 'roles' => InboxStore.roles) unless InboxStore.roles.include?(to)
      return fail(out, 'bad_actor', 'from' => from, 'actors' => InboxStore.actors) unless InboxStore.actors.include?(from)
      return fail(out, 'missing_subject', 'usage' => USAGE) if subject.empty?

      body = Body.new(opts).read
      slug = InboxStore.slugify(opts['slug'] || subject)
      name = "#{InboxStore.file_stamp}-#{from}-#{slug}.md"
      path = unique_destination(InboxStore.inbox_dir(to), name)
      refs = opts['refs'].to_s
      InboxStore.write_item(path, from: from, to: to, subject: subject, refs: refs, status: 'pending', body: body)
      line = InboxStore.append_ledger(InboxStore.ledger_line(from, to, 'pending', slug, subject))
      recipient = InboxStore.session_name(to)
      emit(out, 'path' => path, 'to' => to, 'from' => from, 'slug' => slug,
                'ledger' => line, 'recipient' => recipient,
                'doorbell' => "Inbox: #{path} - #{subject}")
    end

    # Writes one non-actionable fyi item per configured role (including the
    # sender's own, so the archive is uniform) and appends exactly one
    # ledger line, not one per role. InboxStore.pending skips status: fyi the
    # same way it skips done, so no role's actionable list ever shows it.
    def self.announce(opts, out)
      return fail(out, 'no_roster') if InboxStore.no_roster?

      from = InboxStore.normalize_actor(opts['from'])
      subject = opts['subject'].to_s
      return fail(out, 'bad_actor', 'from' => from, 'actors' => InboxStore.actors) unless InboxStore.actors.include?(from)
      return fail(out, 'missing_subject', 'usage' => USAGE) if subject.empty?

      return fail(out, 'project_needs_remote', 'message' => '--project sorts a remote announcement; add --remote') if opts.key?('project') && !opts['remote']

      project = announce_project(opts)
      body = Body.new(opts).read
      slug = InboxStore.slugify(opts['slug'] || subject)
      refs = opts['refs'].to_s
      roles = InboxStore.roles
      name = "#{InboxStore.file_stamp}-#{from}-#{slug}.md"
      paths = roles.map do |role|
        path = unique_destination(InboxStore.inbox_dir(role), name)
        InboxStore.write_item(path, from: from, to: role, subject: subject, refs: refs, status: 'fyi', body: body)
        path
      end
      line = InboxStore.append_ledger(InboxStore.ledger_line(from, 'all', 'note', slug, subject))
      result = { 'paths' => paths, 'roles' => roles, 'slug' => slug, 'ledger' => line,
                 'doorbell' => "Inbox announce: #{subject} - notify #{roles.join(', ')}" }
      result['remote'] = announce_remote(subject, body, refs, opts['profile'], project) if opts['remote']
      emit(out, result)
    end

    # Checked before the local half is written, so a typo announces nothing.
    def self.announce_project(opts)
      return nil unless opts.key?('project')

      require_relative 'inbox_remote_sync'
      InboxTeam::Label.from(opts)
    rescue InboxRemote::Refused => e
      raise Body::Refused.new(e.code, e.message)
    end

    # One remote post per roster role. Each is sent once and never retried;
    # a failure is reported for that role and the rest still go.
    def self.announce_remote(subject, body, refs, profile_flag, project = nil)
      require_relative 'inbox_remote_sync'
      begin
        profile = RemoteInbox::CLI.resolve_profile(profile_flag)
        client = RemoteInbox::CLI.client(profile)
      rescue InboxRemote::ConfigMissing, InboxRemote::Invalid => e
        # The local announcement is already written; only the remote half failed.
        return { 'sent' => false, 'error' => 'remote_config_missing', 'message' => e.message }
      end
      box = RemoteInbox.new(root: InboxStore.root, client: client, profile: profile)
      return announce_team(box, subject, body, refs, project) if box.team?
      return { 'sent' => false, 'error' => 'not_a_team_profile', 'message' => '--project needs a profile set up with inbox_team_join.rb' } if project

      box.roles.map do |role|
        box.send_message(role, subject: subject, body: body, refs: refs)
        { 'wire_role' => box.wire_role(role), 'sent' => true }
      rescue InboxRemote::Error => e
        { 'wire_role' => box.wire_role(role), 'sent' => false, 'error' => e.class.name.split('::').last }
      end
    end

    # A team inbox has one mailbox for this, so it is one encrypted post.
    def self.announce_team(box, subject, body, refs, project = nil)
      sent = box.send_team([ 'everyone' ], subject: subject, body: body, refs: refs, project: project)
      extra = box.project_note(project)
      extra['new_keys'] = sent['new_keys'] unless sent['new_keys'].empty?
      sent['results'].map { |row| row.merge(extra) }
    rescue InboxRemote::Refused => e
      [ { 'to' => 'everyone', 'sent' => false, 'error' => e.code, 'message' => e.message } ]
    rescue InboxRemote::Error => e
      [ { 'to' => 'everyone', 'sent' => false, 'error' => e.class.name.split('::').last } ]
    end

    # Resolves the calling session's id: an explicit --session, then
    # CLAUDE_CODE_SESSION_ID, no other fallback.
    def self.resolve_session_id(opts)
      return opts['session'] if opts.key?('session')
      return ENV['CLAUDE_CODE_SESSION_ID'] if ENV.key?('CLAUDE_CODE_SESSION_ID')

      nil
    end

    def self.bind(positional, opts, out)
      return fail(out, 'no_roster') if InboxStore.no_roster?

      role = positional[0].to_s.upcase
      return fail(out, 'bad_role', 'to' => role, 'roles' => InboxStore.roles) unless InboxStore.roles.include?(role)

      session_id = resolve_session_id(opts)
      return fail(out, 'no_session') if session_id.to_s.empty?

      session_dir = File.join(Dir.home, '.claude', 'cf', 'sessions', session_id)
      FileUtils.mkdir_p(session_dir)
      InboxStore.write_atomically(File.join(session_dir, 'inbox-role'), role)

      roster_updated = false
      if opts['session-name']
        roster_updated = InboxRoster.bind_session(InboxStore.root, role: role, name: opts['session-name'])
      end

      emit(out, 'role' => role, 'session' => session_id, 'session_name' => opts['session-name'],
                'roster_updated' => roster_updated,
                'doorbell' => "Bound this session to #{role}. Next: inbox_store.rb list --role #{role}")
    end

    # A remote item's subject and refs are sender text: list shows them only
    # inside the untrusted-data envelope, never as plain fields.
    def self.enveloped(item)
      return item unless item['from'].to_s.start_with?('party:')

      require_relative 'inbox_remote_sync'
      transfer = InboxStore.transfer_of(item)
      return item.except('subject', 'refs').merge('decision' => InboxStore.decision_line(transfer)) if transfer

      text = "subject: #{item['subject']}\nrefs: #{item['refs']}"
      envelope = RemoteInbox.surface('item', item['from'].delete_prefix('party:'), text,
                                     trusted: InboxRoster.trusted_parties(InboxStore.root), **{ address: item['address'] }.compact)
      item.except('subject', 'refs').merge('untrusted' => envelope)
    end

    def self.list(opts, out)
      return fail(out, 'no_roster') if InboxStore.no_roster?

      if opts['role']
        role = opts['role'].to_s.upcase
        return fail(out, 'bad_role', 'to' => role, 'roles' => InboxStore.roles) unless InboxStore.roles.include?(role)

        roles = [ role ]
      else
        roles = InboxStore.roles
      end
      items = roles.flat_map { |role| InboxStore.pending(role) }
      items += InboxStore.notices if roles.include?('EVERYONE')
      items = items.map { |item| enveloped(item) }
      emit(out, 'items' => items, 'count' => items.length,
                'ledger_tail' => InboxStore.ledger_tail)
    end

    def self.pick(positional, out)
      path = positional[0].to_s
      return fail(out, 'no_such_item', 'path' => path) unless File.exist?(path)

      meta = InboxStore.frontmatter(File.read(path))
      status = meta['status'] || 'pending'
      if status == 'readonly'
        return fail(out, 'readonly', 'bound_machine' => meta['bound_machine'],
                                     'hint' => "this role is bound to #{meta['bound_machine']}; pick it there, " \
                                               'or move the role here with: inbox_store.rb remote bind <ROLE> --take')
      end
      return fail(out, 'not_pending', 'status' => status) unless status == 'pending'

      InboxStore.set_status(path, 'in-progress')
      meta = InboxStore.frontmatter(File.read(path))
      line = InboxStore.append_ledger(InboxStore.ledger_line(meta['to'], meta['from'], 'in-progress',
                                                             InboxStore.slugify(meta['subject']),
                                                             'picked up'))
      emit(out, 'path' => path, 'status' => 'in-progress', 'ledger' => line)
    end

    # base-2.md, base-3.md, ... until the name is free. Never overwrites an
    # existing done/ file on a same-minute same-sender same-slug collision.
    def self.unique_destination(dir, basename)
      candidate = File.join(dir, basename)
      return candidate unless File.exist?(candidate)

      ext = File.extname(basename)
      stem = basename[0, basename.length - ext.length]
      suffix = 2
      loop do
        candidate = File.join(dir, "#{stem}-#{suffix}#{ext}")
        return candidate unless File.exist?(candidate)

        suffix += 1
      end
    end

    def self.done(positional, opts, out)
      path = positional[0].to_s
      return fail(out, 'no_such_item', 'path' => path) unless File.exist?(path)

      blocked = opts['blocked']
      final = blocked ? 'blocked' : 'done'
      InboxStore.set_status(path, final)
      meta = InboxStore.frontmatter(File.read(path))
      target = path
      unless blocked
        FileUtils.mkdir_p(InboxStore.done_dir)
        target = unique_destination(InboxStore.done_dir, File.basename(path))
        FileUtils.mv(path, target)
      end
      clause = opts['clause'] || opts['note'] || (blocked ? 'blocked' : 'completed')
      line = InboxStore.append_ledger(InboxStore.ledger_line(meta['to'], meta['from'], final,
                                                             InboxStore.slugify(meta['subject']), clause))
      emit(out, 'path' => target, 'status' => final, 'ledger' => line)
    end

    def self.unblock(positional, out)
      path = positional[0].to_s
      return fail(out, 'no_such_item', 'path' => path) unless File.exist?(path)

      meta = InboxStore.frontmatter(File.read(path))
      return fail(out, 'not_blocked', 'status' => meta['status']) unless meta['status'] == 'blocked'

      InboxStore.set_status(path, 'pending')
      line = InboxStore.append_ledger(InboxStore.ledger_line(meta['to'], meta['from'], 'pending',
                                                             InboxStore.slugify(meta['subject']),
                                                             'unblocked'))
      emit(out, 'path' => path, 'status' => 'pending', 'ledger' => line)
    end

    def self.ledger(positional, out)
      from, to, status, slug, *clause = positional
      return fail(out, 'no_roster') if InboxStore.no_roster?

      from = InboxStore.normalize_actor(from)
      to = InboxStore.normalize_actor(to)
      return fail(out, 'bad_actor', 'actors' => InboxStore.actors) unless InboxStore.actors.include?(from) && InboxStore.actors.include?(to)
      return fail(out, 'bad_status', 'statuses' => InboxStore::STATUSES) unless InboxStore::STATUSES.include?(status.to_s)
      return fail(out, 'missing_clause', 'usage' => USAGE) if clause.empty?

      line = InboxStore.append_ledger(InboxStore.ledger_line(from, to, status, slug.to_s, clause.join(' ')))
      emit(out, 'ledger' => line)
    end

    def self.status(opts, out)
      return fail(out, 'no_roster') if InboxStore.no_roster?

      roles = opts['role'] ? [ opts['role'].to_s.upcase ] : InboxStore.roles
      bodies = roles.each_with_object({}) do |role, memo|
        path = InboxStore.status_path(role)
        memo[role] = File.exist?(path) ? File.read(path) : ''
      end
      emit(out, 'status' => bodies)
    end

    # Rewrites only the Updated line, so a role's freeform Notes survive. The
    # notes are the most useful content in the directory; a "status set"
    # command would flatten them, so there is not one.
    def self.stamp(positional, out)
      role = positional[0].to_s.upcase
      path = InboxStore.status_path(role)
      return fail(out, 'no_such_status', 'role' => role) unless File.exist?(path)

      stamped = "Updated #{InboxStore.stamp_minute} UTC."
      text = File.read(path)
      text = text.match?(/^Updated .*$/) ? text.sub(/^Updated .*$/, stamped) : text.sub(/\n/, "\n\n#{stamped}\n")
      InboxStore.write_atomically(path, text)
      emit(out, 'role' => role, 'updated' => stamped)
    end

    def self.commit(opts, out)
      emit(out, InboxStore.commit(opts['role']))
    end
  end
end

if __FILE__ == $PROGRAM_NAME
  response = InboxStore::CLI.run(ARGV)
  exit(response['exit_code']) if response.is_a?(Hash) && response['exit_code'].is_a?(Integer)
  exit(response.is_a?(Hash) && response.key?('error') ? 1 : 0)
end
