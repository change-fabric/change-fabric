# frozen_string_literal: true

require "stringio"
require_relative "team_inbox"
require_relative "../../scripts/inbox_team_join"

# Runs inbox_team_join.rb for an agent of TeamHomes, with typed input.
module TeamJoining
  # A terminal: the first line is read hidden, the rest in the open.
  class Terminal
    attr_reader :hidden

    def initialize(*lines, tty: true)
      @lines, @tty, @hidden = lines, tty, 0
    end

    def tty? = @tty

    def gets = @lines.shift&.then { |line| "#{line}\n" }

    def noecho
      @hidden += 1
      yield self
    end
  end

  def run_join(agent, *lines, tty: true, **changes)
    @out = StringIO.new
    @err = StringIO.new
    options = { profile: "demo", project: "demo", party: agent, endpoint: TeamStandIn::URL, trusted: "bob,carol" }.merge(changes)
    argv = options.flat_map { |name, value| [ "--#{name}", value ] }
    as(agent) do
      InboxTeamJoin.new(stdin: Terminal.new(*lines, tty: tty), stdout: @out, stderr: @err, home: home(agent), cwd: @base, root: root(agent),
                        client_factory: ->(settings) { client(agent, secret: settings.secret) }).run(argv)
    end
  end

  def said = @out.string + @err.string

  def lines_from(agent)
    as(agent) do
      RemoteInbox::CLI.client_factory = ->(_name) { client(agent) }
      out = StringIO.new
      InboxStore::CLI.run(%w[remote keys show --team --profile demo], out: out)
      out.string.lines(chomp: true)[0..-2]
    end
  end
end
