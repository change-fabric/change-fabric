#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'io/console'
require 'optparse'
require_relative 'cf_secret_store'
require_relative 'inbox_remote'
require_relative 'inbox_roster'
require_relative 'inbox_store'
require_relative 'inbox_team_keys'

# Joins a team inbox as one agent. The joiner runs it in a real terminal, in
# the project's directory:
#
#   inbox_team_join.rb --profile demo --project demo --party alice.mbp
#     --endpoint https://... --trusted bob,carol
#
# It asks for the agent's secret with the input hidden, and for the
# fingerprint lines that came with it. Everything is checked against the inbox
# before anything is written: who the secret signs as, which project it is,
# and that the keys the inbox serves are the ones the owner sees. Then it
# stores the connection, adds the team roles to the roster, makes and
# publishes this agent's key, and prints its fingerprint to send back.
#
# The secret is never printed, put on argv or read from a pipe. Running it
# again is safe: Enter keeps the stored secret, and the key stays the same.
# Like cf_keys.rb, the terminal check is friction against an agent piping a
# secret in, not a sandbox.
class InboxTeamJoin
  EXIT_USAGE = 1
  EXIT_NO_TTY = 2
  EXIT_REFUSED = 3
  # A project name this short leaves room for the longest mailbox and its
  # binding doc inside the 64 characters a wire name may have.
  PROJECT = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,31}\z/
  USAGE = 'usage: inbox_team_join.rb --profile NAME --project NAME --party PERSON.AGENT --endpoint https://... --trusted A,B|none'
  OPTIONS = %w[profile project party endpoint trusted].freeze

  Stop = Class.new(StandardError)

  def initialize(stdin: $stdin, stdout: $stdout, stderr: $stderr, home: Dir.home, cwd: Dir.pwd, root: nil,
                 client_factory: ->(settings) { InboxRemote::Client.new(settings, stamps: InboxRemote::StampFile.for(settings)) })
    @in, @out, @err, @home, @cwd, @root, @client_factory = stdin, stdout, stderr, home, cwd, root, client_factory
  end

  def run(argv)
    opts = parse(argv) or return usage
    problem = option_problem(opts)
    return fail_with(problem, EXIT_USAGE) if problem
    return fail_with('refusing: run this yourself in a real terminal; the secret is never piped, pasted in chat or put on a command line', EXIT_NO_TTY) unless hidden_input?

    join(opts)
    0
  rescue Stop, ArgumentError, InboxPaths::NotAProject => e
    fail_with(e.message, EXIT_REFUSED)
  rescue InboxRemote::Refused => e
    fail_with([ "#{e.code}: #{e.message}", *Array(e.extra['parties']) ].join(' '), EXIT_REFUSED)
  rescue InboxRemote::Error => e
    fail_with(e.message, EXIT_REFUSED)
  end

  private

  def parse(argv)
    opts = {}
    parser = OptionParser.new { |o| OPTIONS.each { |name| o.on("--#{name} VALUE") { |value| opts[name.to_sym] = value } } }
    rest = parser.parse(argv)
    opts if rest.empty? && OPTIONS.all? { |name| opts[name.to_sym] }
  rescue OptionParser::ParseError
    nil
  end

  def usage
    @err.puts(USAGE)
    EXIT_USAGE
  end

  def fail_with(message, code)
    @err.puts("inbox_team_join: #{message}")
    code
  end

  def option_problem(opts)
    party = opts[:party]
    return "--party is PERSON.AGENT in lower case, such as alice.mbp: #{party.inspect}" unless InboxRemote::Team.valid_party?(party) && InboxRemote::Team.agent(party)
    return "#{InboxRemote::Team.person(party)} is a reserved name" if InboxRemote::Team.reserved?(party)
    return "bad --project: #{opts[:project].inspect}" unless opts[:project].match?(PROJECT)
    return "bad --profile: #{opts[:profile].inspect}" unless opts[:profile].match?(InboxRemote::NAME) && opts[:profile] != 'legacy'
    return 'the endpoint must be an https URL' unless opts[:endpoint].match?(%r{\Ahttps://[A-Za-z0-9.-]+(?::\d+)?/?\z})

    bad = trusted(opts).reject { |name| InboxRemote::Team.valid_party?(name) && !InboxRemote::Team.reserved?(name) }
    "bad --trusted name: #{bad.first.inspect}" unless bad.empty?
  end

  def trusted(opts) = opts[:trusted].strip == 'none' ? [] : opts[:trusted].split(',').map(&:strip).reject(&:empty?).uniq

  # A terminal that cannot hide input is refused, never read in the open.
  def hidden_input? = @in.respond_to?(:tty?) && @in.tty? && @in.respond_to?(:noecho)

  def join(opts)
    root = @root || InboxStore.root
    check_place!(opts, root)
    settings = InboxRemote::Config::Settings.new(endpoint: opts[:endpoint], party: opts[:party], profile: opts[:profile], secret: secret_for(opts))
    client = @client_factory.call(settings)
    check_identity!(client, opts)
    keys = InboxTeam::Keys.new(client: client, profile: opts[:profile], home: @home)
    directory = keys.directory
    check_team!(directory, opts)
    verified = compare_fingerprints(keys, directory)
    store(settings, opts, root)
    finish(keys, keys.ensure_published(directory), verified, directory)
  end

  # Nothing already on this machine is replaced: not another agent's profile,
  # and not a roster whose roles would move to another project.
  def check_place!(opts, root)
    here = InboxRemote::Config.profiles.find { |row| row['profile'] == opts[:profile] && !row['legacy'] }
    if here && [ here['party'], here['endpoint'].to_s.chomp('/') ] != [ opts[:party], opts[:endpoint].chomp('/') ]
      raise Stop, "the profile #{opts[:profile]} here belongs to #{here['party']} at #{here['endpoint']}; pick another --profile"
    end
    mapped = InboxRoster.wire_roles(root)['AGENT']
    raise Stop, "this project's inbox here already belongs to #{mapped}; each agent needs its own inbox root" if mapped && mapped != opts[:party]

    clash = mapped ? [] : InboxRoster.roles(root) & InboxRoster::TEAM_ROLES
    raise Stop, "roster.json already uses the role #{clash.first} for something else; set INBOX_ROOT to a new directory" unless clash.empty?

    others = InboxRoster.roles(root) - InboxRoster::TEAM_ROLES
    project = InboxRoster.remote_project(root) || derived_project(root) unless others.empty?
    unless [ nil, opts[:project] ].include?(project)
      raise Stop, "roster.json already has roles for the project #{project}; set INBOX_ROOT to a new directory for #{opts[:project]}"
    end

    check_default!(opts, InboxRoster.remote_profile(root), others)
  end

  # The team profile becomes the one used when no --profile is given, so a
  # plain `remote send` is encrypted. It never takes that place from another
  # connection by itself.
  def check_default!(opts, current, others)
    return if current == opts[:profile] || (current.nil? && others.empty?)

    why = current ? "roster.json uses the profile #{current} by default" : "roster.json has roles of another connection (#{others.join(', ')})"
    raise Stop, "#{why}. Either set INBOX_ROOT to a new directory, or set \"remote_profile\": \"#{opts[:profile]}\" in roster.json first; " \
                'the older roles then need --profile (legacy, or their own) on each command'
  end

  def derived_project(root)
    require_relative 'inbox_remote_sync'
    RemoteInbox.project_name(root, @cwd)
  end

  def secret_for(opts)
    stored = InboxRemote::Config.read(InboxRemote::Config.secret_path(opts[:party], opts[:profile]))
    keep = stored ? ', or Enter to keep the stored one' : ''
    @err.print("Secret for #{opts[:party]} (input hidden#{keep}): ")
    typed = @in.noecho(&:gets).to_s.strip
    @err.puts
    value = typed.empty? && stored ? stored : typed
    return value if value.bytesize >= InboxRemote::MIN_SECRET_BYTES

    raise Stop, "that is not a party secret (it has at least #{InboxRemote::MIN_SECRET_BYTES} characters); nothing was stored"
  end

  def check_identity!(client, opts)
    party = InboxRemote::Envelope.attr(client.whoami['party'])
    raise Stop, "the inbox answered as #{party}, not #{opts[:party]}; nothing was stored" unless party == opts[:party]
  rescue InboxRemote::Unauthorized
    raise Stop, "the inbox refused that secret for #{opts[:party]}. Check that it is this agent's secret and that this clock is right; nothing was stored"
  end

  def check_team!(directory, opts)
    unless directory.project == opts[:project]
      raise Stop, "that inbox serves the project #{InboxRemote::Envelope.attr(directory.project)}, not #{opts[:project]}; nothing was stored"
    end
    raise Stop, "#{opts[:party]} is not in the team list; nothing was stored" unless directory.parties.include?(opts[:party])
  end

  # Skipped only when nobody else has a key yet. A mismatch stops the join
  # with nothing stored.
  def compare_fingerprints(keys, directory)
    others = directory.parties.reject { |party| party == keys.party || directory.public_raw(party).nil? }
    return [] if others.empty?

    @err.puts('Paste the fingerprint lines that came with the secret, then an empty line:')
    lines = []
    while (line = @in.gets)
      break if line.strip.empty?

      lines << line
    end
    already = others.all? { |party| keys.status_of(party, directory.public_raw(party)) == 'verified' }
    return [] if lines.empty? && already
    raise Stop, 'no fingerprint lines were given, and the keys here are not verified yet. Ask the inbox owner for the lines; nothing was stored' if lines.empty?

    keys.verify_lines(lines, directory)
  end

  # The team marker goes first: from then on this profile encrypts, even if a
  # later step fails and the join is run again.
  def store(settings, opts, root)
    InboxRemote::Config.write_team(opts[:profile], project: opts[:project])
    InboxRemote::Config.write(endpoint: settings.endpoint, party: settings.party, profile: opts[:profile])
    InboxRemote::Config.write_secret(settings.party, settings.secret, profile: opts[:profile])
    person, agent = settings.party.split('.', 2)
    FileUtils.mkdir_p(root)
    InboxRoster.set_team(root, project: opts[:project], person: person, agent: agent, profile: opts[:profile])
    InboxRoster.set_trusted_parties(root, InboxRoster.trusted_parties(root) | trusted(opts) | [ person ])
    [ *InboxRoster::TEAM_ROLES.map { |role| File.join('inbox', role) }, 'done', 'status', 'ledger' ].each { |dir| FileUtils.mkdir_p(File.join(root, dir)) }
    FileUtils.touch(File.join(root, 'LEDGER.md'))
  end

  def finish(keys, fingerprint, verified, directory)
    _ready, skipped, fresh = keys.usable(directory.parties - [ keys.party ], directory)
    @out.puts("joined #{directory.project} as #{keys.party} (profile #{keys.profile})")
    @out.puts("verified: #{verified.join(', ')}") unless verified.empty?
    fresh.each { |row| @out.puts("first use, not compared: #{row['party']} #{row['fingerprint']}") }
    skipped.each { |row| @out.puts("#{row['party']}: #{row['reason']}") }
    @out.puts('note: this inbox does not limit who can poll which mailbox yet; messages are encrypted either way') unless directory.scoped?
    @out.puts('', 'Send this line to the inbox owner by text or call, not through the inbox:', "#{keys.party} #{fingerprint}", '',
              "Next: ruby ~/.claude/cf/bin/inbox_store.rb remote sync --profile #{keys.profile}")
  end
end

exit(InboxTeamJoin.new.run(ARGV)) if __FILE__ == $PROGRAM_NAME
