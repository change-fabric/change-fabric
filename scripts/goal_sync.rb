#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'time'
require 'timeout'
require_relative 'cf_secret_store'
require_relative 'inbox_team_messages'
require_relative 'queue_goal'

# Carries the ranked goals (QueueGoal) between one person's Macs through their
# team inbox. Each Mac writes one doc of its own, `<project>.g.<person>_<agent>`,
# and reads those of the person's other agents. The newest list replaces the
# others whole; two lists are never merged.
#
#   goal_sync.rb check     one pass, run by every supervisor scan
#
# A list is taken only from the agent its doc is named after: the server must
# name that agent as the last writer, from the request's signature, and the box
# must open as sealed by it for this doc. Nothing in the text says who sent it.
#
# On when goal-sync.json exists: { "profile", "checked_at", "error", "notes",
# "overwritten" }. No request is made, and git is not asked, under the lock of
# QueueGoal.edit.
class GoalSync
  FORMAT = 1
  # The server refuses a clock more than 5 minutes off, so no honest stamp is
  # further ahead than this.
  AHEAD_MS = 600_000
  # For the reads of one pass together, and for the write.
  NET_S = 5
  DAY = 86_400

  List = Struct.new(:goals, :stamp, :party, keyword_init: true) do
    def newer?(other) = ([ stamp, party ] <=> [ other.stamp, other.party ]).positive?
  end

  class << self
    # Tests replace this; it is handed the profile name.
    attr_writer :client_factory

    def client(profile)
      return @client_factory.call(profile) if @client_factory

      settings = InboxRemote::Config.load(profile)
      InboxRemote::Client.new(settings, stamps: InboxRemote::StampFile.for(settings))
    end

    def path = File.join(File.dirname(QueueGoal.path), 'goal-sync.json')

    # The goals of this Mac from before sync was turned on.
    def before_path = File.join(File.dirname(QueueGoal.path), 'goal-before-sync.json')

    # nil when sync is off.
    def state
      data = JSON.parse(File.read(path, encoding: 'UTF-8'))
      data if data.is_a?(Hash) && data['profile'].is_a?(String)
    rescue SystemCallError, JSON::ParserError
      nil
    end

    # True when the inbox was reached, nil when sync is off.
    def check
      on = state or return
      new(on['profile']).check
    end

    # Runs one edit of the goals between a look at the other Macs and a write.
    # Returns its goals, and a line when the change could not be sent.
    def edit
      on = state or return [ yield, nil ]
      sync = new(on['profile'])
      looked = sync.look
      goals = yield
      [ goals, (sync.late unless looked && sync.send_own) ]
    end

    # Needs the inbox: a list replaced later, by a scan, would go unseen.
    # Returns [this Mac's goals, the other list, whether that one won], or nil
    # when there was nothing to choose between.
    def turn_on(profile)
      unless InboxRemote::Config.team(profile) && InboxRemote::Config.read(InboxRemote::Config.party_path(profile))
        raise QueueGoal::Invalid, "#{profile} is not a team inbox this Mac has joined"
      end

      new(profile).turn_on
    rescue InboxRemote::Error, Timeout::Error, QueueGoal::Unanswered => e
      raise QueueGoal::Invalid, "goal sync was not turned on: #{e.message}"
    end

    def turn_off = QueueGoal.edit { FileUtils.rm_f(path) }

    # Where the list came from and how fresh it is, for people.
    def lines
      on = state or return []
      list = QueueGoal.standing
      from = list['origin'] ? "these goals came from #{list['origin']} #{ago(list['received_at'])}" : 'these goals were set here'
      reached = on['checked_at'] ? ago(on['checked_at']) : 'never'
      fresh = on['error'] ? "the inbox was last reached #{reached} (#{on['error']})" : "last checked #{reached}"
      [ "Sync: #{from}; #{fresh}", *own_repos_line(list), *Array(on['notes']).map { |note| "  #{note}" }, *overwritten_line(on['overwritten']) ]
    end

    private

    def own_repos_line(list)
      count = list['origin'] ? 0 : QueueGoal.all.flat_map(&:repos).count { |repo| remote_of(repo).nil? }
      count.zero? ? [] : [ "  not shared, since they have no usable remote: #{count} of the repos" ]
    end

    def overwritten_line(row)
      row && Time.now.to_i - row['at'] < DAY ? [ "  #{row['by']} wrote over this Mac's goal doc #{ago(row['at'])}; ignored and restored" ] : []
    end

    def ago(at)
      minutes = [ (Time.now.to_i - at.to_i) / 60, 0 ].max
      count, unit = minutes < 120 ? [ minutes, 'minute' ] : [ minutes / 60, 'hour' ]
      "#{count} #{unit}#{'s' if count != 1} ago"
    end
  end

  # A goal pinned by an older toolkit has no remote in the file.
  def self.remote_of(repo) = repo['remote'] || (QueueGoal.origin_id(repo['id']) if repo['id'])
  def self.remote_of!(repo) = repo['remote'] || (QueueGoal.origin_id!(repo['id']) if repo['id'])

  def initialize(profile)
    @profile = profile
    @notes = []
  end

  def check
    reached do
      take(newest)
      write_own
    end
  end

  def look = reached { take(newest) }

  def send_own = reached { write_own }

  def late = "Not sent to the other Macs yet (#{@error}); it goes out with the next check."

  def turn_on
    theirs = newest
    shared(QueueGoal.all) # raises here, not halfway, when git does not answer
    # A list that cannot be read here now, or one written while this Mac could not
    # send, can replace this one later, when nobody looks.
    QueueGoal.edit do
      keep_before if local.goals.any? && !on?
      store('profile' => @profile)
    end
    mine, won = take(theirs)
    send_own
    [ mine.goals, theirs, won ] if theirs && mine.stamp.positive? && shared(mine.goals) != shared(theirs.goals)
  end

  private

  def reached
    yield
    note('checked_at' => Time.now.to_i, 'error' => nil, 'notes' => @notes)
    true
  rescue StandardError => e
    @error = e.is_a?(InboxRemote::Refused) ? e.code : e.class.name.split('::').last
    note('error' => @error)
    false
  end

  # Asked again wherever a check that ends late could act: sync may be off by now.
  def note(changes)
    QueueGoal.edit { on? && store(GoalSync.state.merge(changes)) }
  end

  def keep_before = CfSecretStore.atomic_write(GoalSync.before_path, File.read(QueueGoal.path, encoding: 'UTF-8'))

  def on? = GoalSync.state&.fetch('profile') == @profile

  def store(data) = CfSecretStore.atomic_write(GoalSync.path, JSON.pretty_generate(data.compact))

  def doc_name(party) = "#{@project}.g.#{party.tr('.', '_')}"

  # Not in the constructor: a profile that is broken must not stop an edit here.
  def connect
    @client = GoalSync.client(@profile)
    @party = @client.config.party
    @project = InboxRemote::Config.team(@profile)&.fetch('project')
    @keys = InboxTeam::Keys.new(client: @client, profile: @profile)
    @messages = InboxTeam::Messages.new(keys: @keys, project: @project)
  end

  # The newest list of this person's other agents, or nil.
  def newest
    connect
    Timeout.timeout(NET_S) do
      @directory = @keys.directory
      (@directory.agents_of(InboxTeam::Names.person(@party)) - [ @party ]).filter_map { |agent| read(agent) }
    end.max_by { |list| [ list.stamp, list.party ] }
  end

  def read(agent)
    doc = @client.get_doc(doc_name(agent))
    return ignore("#{InboxRemote::Envelope.attr(doc.updated_by)} wrote over the goal doc of #{agent}; ignored") unless doc.updated_by == agent

    data, = @messages.open_doc(doc)
    goals = data && goals_in(data)
    return ignore("the goals of #{agent} cannot be read here yet") unless goals
    return ignore("the goals of #{agent} are not used: their time is ahead of the inbox's clock") if data['stamp'] > (Time.iso8601(doc.updated).to_i * 1000) + AHEAD_MS

    List.new(goals: goals, stamp: data['stamp'], party: agent)
  rescue InboxRemote::NotFound
    nil
  end

  def ignore(text)
    @notes |= [ text ]
    nil
  end

  # nil unless every part of it has the shape `shared` writes.
  def goals_in(data)
    return unless data['v'] == FORMAT && data['stamp'].is_a?(Integer) && data['goals'].is_a?(Array)

    goals = data['goals'].map do |row|
      name, repos, set_at = row.values_at('name', 'repos', 'set_at') if row.is_a?(Hash)
      next unless name.is_a?(String) && set_at.is_a?(Integer) && repos.is_a?(Array) && repos.all? { |repo| remote?(repo) }

      QueueGoal::Goal.new(name: tidy(name), repos: repos.map { |repo| { 'remote' => repo } }, set_at: set_at)
    end
    goals unless goals.any? { |goal| goal.nil? || goal.name.empty? }
  end

  def remote?(text) = text.is_a?(String) && QueueGoal.remote_id("https://#{text}") == text

  def tidy(name) = QueueGoal.clean(InboxRemote::Envelope.clean(name).tr("\n\t", ' ')[0, QueueGoal::NAME_MAX])

  def shared(goals) = goals.map { |goal| { 'name' => goal.name, 'repos' => goal.repos.filter_map { |repo| GoalSync.remote_of!(repo) }.uniq } }

  # Stores `list` when it is newer than what is here at that moment. Returns
  # what was here, and whether it was replaced.
  def take(list)
    unshared = list ? QueueGoal.all.flat_map(&:repos).select { |repo| GoalSync.remote_of!(repo).nil? } : []
    QueueGoal.edit do
      mine = local
      won = !list.nil? && on? && list.newer?(mine)
      QueueGoal.save(list.goals.map { |goal| keep_unshared(goal, mine.goals, unshared) }, stamp: list.stamp, origin: list.party, received_at: Time.now.to_i) if won
      [ mine, won ]
    end
  end

  # A repo without a remote was never in the doc, so its absence there does not
  # mean that anyone took it off the goal.
  def keep_unshared(goal, before, unshared)
    old = before.find { |other| tidy(other.name) == goal.name }
    goal.repos += old.repos & unshared if old
    goal
  end

  # The list here, read inside the lock. A stamp from a clock that was wrong
  # would be refused by the other Macs, and would win over every list here.
  def local
    goals = QueueGoal.entries
    raise QueueGoal::Invalid, 'goal.json cannot be read by this version' if goals.include?(nil)

    list = QueueGoal.standing
    if !list['origin'] && list['stamp'] > QueueGoal.now_ms + AHEAD_MS
      QueueGoal.save(goals, stamp: list['stamp'] = QueueGoal.now_ms)
    end
    List.new(goals: goals, stamp: list['stamp'], party: list['origin'] || @party)
  end

  # Writes this agent's doc unless it already says this to every own agent. A
  # list from another Mac is never passed on, so nothing can echo.
  def write_own = one_writer { write_newest }

  # Two processes of this Mac: the one that read the older list must not write last.
  def one_writer
    File.open("#{GoalSync.path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      yield
    end
  end

  def write_newest
    mine = QueueGoal.edit { local if on? }
    return if mine.nil? || mine.party != @party || mine.stamp.zero?

    goals = shared(mine.goals).zip(mine.goals).map { |row, goal| row.merge('set_at' => goal.set_at.to_i) }
    readers, skipped, fresh = @messages.own_readers(@directory)
    skipped.each { |row| ignore("#{row['party']} gets no goals (#{row['reason']})#{"; #{row['accept']}" if row['accept']}") }
    fresh.each { |row| ignore("now shared with #{row['party']}, key #{row['fingerprint']}") }
    Timeout.timeout(NET_S) do
      next if current?(mine.stamp, readers) || !on?

      name = doc_name(@party)
      @client.put_doc(name, @messages.seal_doc(name, { 'v' => FORMAT, 'stamp' => mine.stamp, 'goals' => goals }, @directory))
      note('overwritten' => @overwritten) if @overwritten
    end
  end

  def current?(stamp, readers)
    doc = @client.get_doc(doc_name(@party))
    unless doc.updated_by == @party
      @overwritten = { 'by' => InboxRemote::Envelope.attr(doc.updated_by), 'at' => Time.now.to_i }
      return false
    end
    data, wraps = @messages.open_doc(doc)
    !data.nil? && data['stamp'] == stamp && wraps.to_h { |wrap| wrap.values_at('party', 'key') } == readers.transform_values { |raw| InboxTeam::Crypto.fingerprint(raw) }
  rescue InboxRemote::NotFound
    false
  end
end

if $PROGRAM_NAME == __FILE__
  abort('goal_sync.rb check') unless ARGV == %w[check]
  exit(GoalSync.check == false ? 1 : 0)
end
