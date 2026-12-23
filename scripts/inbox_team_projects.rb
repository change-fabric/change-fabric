# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require_relative 'cf_secret_store'
require_relative 'inbox_remote'
require_relative 'inbox_remote/team'
require_relative 'inbox_paths'
require_relative 'inbox_roster'

# One team inbox, several repos. Every folder has a project label, a message
# carries its sender's label inside the encryption, and a message for another
# folder is parked on this Mac until that folder syncs. The sorting is for
# tidiness, not security: every folder can read what every other one gets.
module InboxTeam
  # A project label: a repo's name in lower case. `all` means no label.
  module Label
    PATTERN = /\A[a-z0-9][a-z0-9._-]{0,63}\z/
    ALL = 'all'

    module_function

    def valid?(value) = value.is_a?(String) && value != ALL && value.match?(PATTERN)

    # What a person typed after --project: a label, or `all`.
    def parse(text)
      value = text.to_s.strip.downcase
      return value if value == ALL || valid?(value)

      raise InboxRemote::Refused.new('bad_project', 'a project is a repo name such as app (letters, digits, dot, dash and underscore), or all; nothing was sent')
    end

    # The --project flag, or nil when it was not given.
    def from(opts) = opts.key?('project') ? parse(opts['project']) : nil

    # A folder's label: roster.json `remote_label`, else its repo's name. nil
    # when there is no usable one; such a folder is shown every message.
    def of(root, cwd)
      require_relative 'inbox_remote_sync'
      value = InboxRoster.remote_label(root) || RemoteInbox.repo_name(cwd).to_s.gsub(/[^A-Za-z0-9._-]/, '-').sub(/\A[^A-Za-z0-9]+/, '')[0, 64]
      value = value.downcase
      value if valid?(value)
    end
  end

  # What this Mac knows of one profile's folders, and the messages parked for
  # them, beside the profile's other state:
  #   projects.json                         { folder: { root, label, synced } }
  #   parked/<label>/<ROLE>/<name>.json     a message as the server sent it
  # A parked message is still sealed. The folder that takes it opens it with
  # its own roster, so its own trust list decides.
  class Projects
    # A claim this old is taken over even if some process has its pid.
    CLAIM_KEEP = 600

    def initialize(dir)
      @dir = dir
    end

    def path = File.join(@dir, 'projects.json')

    # Every folder ever recorded. A damaged file reads as empty: each sync
    # writes its folder again, and nothing is hidden because of it.
    def all
      data = JSON.parse(File.read(path))
      data.is_a?(Hash) ? data.select { |_folder, row| row.is_a?(Hash) } : {}
    rescue SystemCallError, JSON::ParserError
      {}
    end

    # The folders that still exist and still have a roster.
    def live = all.select { |folder, row| File.directory?(folder) && File.file?(InboxRoster.path(row['root'].to_s)) }

    def labels = live.values.map { |row| row['label'] }.select { |label| Label.valid?(label) }.uniq

    def record(folder, root:, label:, synced: nil)
      FileUtils.mkdir_p(@dir)
      File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        data = all
        row = { 'root' => root, 'label' => label, 'synced' => synced || data.dig(folder, 'synced') }.compact
        CfSecretStore.atomic_write(path, JSON.pretty_generate(data.merge(folder => row))) unless data[folder] == row
      end
    end

    # Keeps a row for the folder it is for. The name comes from the cursor, so
    # parking it again changes nothing. False when the row cannot be written as
    # JSON; the caller then stores the message where it is.
    def park(label, role, row)
      target = File.join(place(label, role), "#{Digest::SHA256.hexdigest(row['cursor'].to_s)[0, 32]}.json")
      return true if File.file?(target)

      text = JSON.generate(row)
      FileUtils.mkdir_p(File.dirname(target))
      CfSecretStore.atomic_write(target, text)
      true
    rescue JSON::GeneratorError
      false
    end

    # The rows parked for a folder, oldest first, without taking them. A
    # damaged one is nil.
    def waiting(label, role) = in_order(files(label, role).reject { |file| held?(file) }).map(&:last)

    # Takes them: [file, row] each, oldest first. Whoever renames a file owns
    # it, so two watchers never store the same one. The caller deletes it once
    # the row is stored; until then a crash leaves it to be taken again.
    def claim(label, role) = in_order(files(label, role).reject { |file| held?(file) }.filter_map { |file| take(file) }.uniq)

    # Messages parked per label.
    def parked
      Dir.children(File.join(@dir, 'parked')).select { |label| Label.valid?(label) }.sort
         .to_h { |label| [ label, files(label, '*').map { |file| base(file) }.uniq.size ] }.select { |_label, count| count.positive? }
    rescue Errno::ENOENT
      {}
    end

    # Parked for a project that no folder here has.
    def not_here = parked.except(*labels).map { |label, count| { 'project' => label, 'messages' => count } }

    private

    def place(label, role)
      raise InboxRemote::Invalid, "bad project label: #{label.inspect}" unless Label.valid?(label)

      File.join(@dir, 'parked', label, role)
    end

    # `<name>.json`, and `<name>.json.<pid>` once taken.
    def files(label, role) = Dir.glob(File.join(place(label, role), '*.json{,.*}')).select { |file| file.match?(/\.json(\.\d+)?\z/) }

    def base(file) = file.sub(/\.\d+\z/, '')

    def in_order(files) = files.map { |file| [ file, read(file) ] }.sort_by { |file, row| [ row ? row['cursor'].to_s : '', file ] }

    # nil for a damaged row, or one another process just took. A file that
    # cannot be read now raises: it may be readable later, so it is kept.
    def read(file)
      row = JSON.parse(File.read(file))
      row if row.is_a?(Hash)
    rescue Errno::ENOENT, JSON::ParserError
      nil
    end

    def take(file)
      mine = "#{base(file)}.#{Process.pid}"
      File.utime(Time.now, Time.now, file)
      File.rename(file, mine)
      mine
    rescue Errno::ENOENT
      nil
    end

    def held?(file)
      pid = file[/\.json\.(\d+)\z/, 1].to_i
      return false if pid.zero? || pid == Process.pid

      File.mtime(file) > Time.now - CLAIM_KEEP && alive?(pid)
    rescue Errno::ENOENT
      true
    end

    def alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end
  end

  # One folder's place in a team inbox: its roster and its directories. Both
  # inbox_team_join.rb and `remote project add` write it through here.
  class Folder
    Stop = Class.new(StandardError)

    def initialize(root:, cwd:, profile:, project:, party:)
      @root, @cwd, @profile, @project, @party = root, cwd, profile, project, party
    end

    # Nothing already here is replaced: a roster whose roles would move to
    # another project or agent stops this.
    def check!
      mapped = InboxRoster.wire_roles(@root)['AGENT']
      raise Stop, "this project's inbox here already belongs to #{mapped}; each agent needs its own inbox root" if mapped && mapped != @party

      clash = mapped ? [] : InboxRoster.roles(@root) & InboxRoster::TEAM_ROLES
      raise Stop, "roster.json already uses the role #{clash.first} for something else; set INBOX_ROOT to a new directory" unless clash.empty?

      others = InboxRoster.roles(@root) - InboxRoster::TEAM_ROLES
      project = InboxRoster.remote_project(@root) || derived_project unless others.empty?
      unless [ nil, @project ].include?(project)
        raise Stop, "roster.json already has roles for the project #{project}; set INBOX_ROOT to a new directory for #{@project}"
      end

      check_default!(InboxRoster.remote_profile(@root), others)
    end

    # `trusted` is added to what the roster already trusts.
    def write(trusted:, label: nil)
      person, agent = @party.split('.', 2)
      FileUtils.mkdir_p(@root)
      InboxRoster.set_team(@root, project: @project, person: person, agent: agent, profile: @profile)
      InboxRoster.set_trusted_parties(@root, InboxRoster.trusted_parties(@root) | trusted | [ person ])
      InboxRoster.set_remote_label(@root, label) if label
      [ *InboxRoster::TEAM_ROLES.map { |role| File.join('inbox', role) }, 'done', 'status', 'ledger' ].each { |dir| FileUtils.mkdir_p(File.join(@root, dir)) }
      FileUtils.touch(File.join(@root, 'LEDGER.md'))
    end

    private

    # The team profile becomes the one used when no --profile is given, so a
    # plain `remote send` is encrypted. It never takes that place from another
    # connection by itself.
    def check_default!(current, others)
      return if current == @profile || (current.nil? && others.empty?)

      why = current ? "roster.json uses the profile #{current} by default" : "roster.json has roles of another connection (#{others.join(', ')})"
      raise Stop, "#{why}. Either set INBOX_ROOT to a new directory, or set \"remote_profile\": \"#{@profile}\" in roster.json first; " \
                  'the older roles then need --profile (legacy, or their own) on each command'
    end

    def derived_project
      require_relative 'inbox_remote_sync'
      RemoteInbox.project_name(@root, @cwd)
    end
  end

  # `remote project add|list`. Neither reads a secret nor uses the network.
  module ProjectsCLI
    USAGE = 'remote project add --profile NAME [--trusted A,B|none] [--label NAME] | remote project list --profile NAME'
    JOIN = 'join it first, in your own terminal: ruby ~/.claude/cf/bin/inbox_team_join.rb --profile NAME --project NAME --party PERSON.AGENT --endpoint https://... --trusted A,B|none. ' \
           'If this Mac has joined, name the profile with --profile'

    module_function

    def run(positional, opts, profile:, home: Dir.home, cwd: Dir.pwd)
      verb, extra = positional
      raise InboxRemote::Refused.new('usage', USAGE) unless %w[add list].include?(verb) && extra.nil?

      team = InboxRemote::Config.team(profile)
      party = team && InboxRemote::Config.read(InboxRemote::Config.party_path(profile))
      raise InboxRemote::Refused.new('not_a_team_profile', JOIN) unless party

      projects = Projects.new(InboxRemote.state_dir(home, profile))
      verb == 'add' ? add(opts, projects, profile, team['project'], party, cwd) : list(projects, profile)
    end

    def add(opts, projects, profile, project, party, cwd)
      root = InboxPaths.root(cwd: cwd)
      label = label_flag(opts)
      folder = Folder.new(root: root, cwd: cwd, profile: profile, project: project, party: party)
      folder.check!
      trusted, from = trust(opts, projects, root)
      folder.write(trusted: trusted, label: label)
      label = Label.of(root, cwd)
      projects.record(cwd, root: root, label: label)
      result = { 'added' => true, 'profile' => profile, 'party' => party, 'folder' => cwd, 'root' => root, 'label' => label,
                 'trusted_parties' => InboxRoster.trusted_parties(root), 'trusted_from' => from, 'parked' => projects.parked.fetch(label, 0),
                 'next' => "ruby ~/.claude/cf/bin/inbox_store.rb remote sync --profile #{profile}" }
      label ? result : result.merge('note' => 'this folder has no repo name to use as its label, so it is shown every message; set one with --label')
    rescue Folder::Stop, ArgumentError, InboxPaths::NotAProject => e
      raise InboxRemote::Refused.new('folder_refused', e.message)
    end

    def label_flag(opts)
      return nil unless opts.key?('label')

      value = opts['label'].to_s.strip.downcase
      raise InboxRemote::Refused.new('bad_project', '--label is a repo name such as app; all is reserved') unless Label.valid?(value)

      value
    end

    # Who this folder trusts, and where that came from: the flag, this
    # folder's own list when it was set up before, or the list the user chose
    # for the folder of this profile that synced last.
    def trust(opts, projects, root)
      return [ named(opts['trusted']), '--trusted' ] if opts.key?('trusted')
      return [ [], root ] if InboxRoster.wire_roles(root).key?('AGENT')

      other = projects.live.values.reject { |row| row['root'] == root }.max_by { |row| row['synced'].to_i }
      return [ InboxRoster.trusted_parties(other['root']), other['root'] ] if other

      [ [], 'only your own agents: no other folder of this profile has synced here yet; add people with --trusted' ]
    end

    def named(text)
      names = text.to_s.split(',').map(&:strip).reject(&:empty?).uniq
      raise InboxRemote::Refused.new('usage', USAGE) if names.empty?
      return [] if names == %w[none]

      bad = names.reject { |name| InboxRemote::Team.valid_party?(name) && !InboxRemote::Team.reserved?(name) }
      raise InboxRemote::Refused.new('bad_party', "bad --trusted name: #{bad.first.inspect}") unless bad.empty?

      names
    end

    def list(projects, profile)
      parked = projects.parked
      rows = projects.live.sort.map { |folder, row| { 'folder' => folder, 'label' => row['label'], 'parked' => parked.fetch(row['label'], 0) } }
      { 'profile' => profile, 'projects' => rows }.merge(ProjectsCLI.not_here(projects, profile))
    end

    def not_here(projects, profile)
      rows = projects.not_here
      return {} if rows.empty?

      { 'not_here' => rows,
        'not_here_note' => "messages for projects no folder on this Mac has; add one with: inbox_store.rb remote project add --profile #{profile}" }
    end
  end
end
