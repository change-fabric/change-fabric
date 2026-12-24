#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'open3'
require 'rbconfig'
require 'time'
require 'fileutils'
require_relative 'pulse_store'
require_relative 'supervisor_core'
require_relative 'supervisor_alerts'
require_relative 'supervisor_notify'
require_relative 'supervisor_transcript'
require_relative 'supervisor_wait'
require_relative 'triage/command'

# One pass over every live Claude session: find stalled agents, confirm each
# against its transcript, hand alerts to the session's waiter, and email when
# no waiter is there to hear one or it may not speak. launchd runs it every 5 minutes
# (supervisor_launchd.rb); it runs once and exits, within RUN_LIMIT_S.
#
# The order matters: every session is read, then the judge is asked, then every
# alert is written, and mail comes last. Judge and mail each have a budget, so
# neither can keep an alert from its session. The goals are synced last of all.
#
# The session files are an internal format. One that cannot be read is a
# problem of kind `unreadable`, never a healthy session.
class SupervisorScan
  # The stamp hook drops an agent after a day (PulseStamp::AGENT_TTL_S), but
  # only when the session fires a hook; a silent session needs the same limit.
  AGENT_TTL_S = 86_400
  # Past this the scan is stopped and its child processes are killed.
  RUN_LIMIT_S = 120
  TIMED_OUT = 124
  # For all mails of a scan together. One is not begun with less than MAIL_MIN_S.
  MAIL_TOTAL_S = 45
  MAIL_MIN_S = 5
  LOG_MAX_BYTES = 1024 * 1024
  # A session records its start just after its process starts.
  START_SLACK_S = 60

  # launchd skips runs while the machine sleeps, and the agents slept too, so
  # after a gap this long their quiet time counts from the scan that ends it.
  SLEPT_S = 600

  # Naming the goals is worth a few seconds, and none of the scan's last ones.
  GOALS_MAX_S = 5
  GOALS_LATEST_S = RUN_LIMIT_S - 30
  # Parsing JSON stops every thread, the watchdog's too, so a huge file is not read.
  GOALS_MAX_BYTES = 1024 * 1024

  Session = Data.define(:id, :pid, :project, :cwd)

  # What the judge is given. `transcript.excerpt` is the only source of text.
  Stall = Data.define(:session, :project, :cwd, :agent_id, :agent, :transcript)

  # The judge seam: call(Stall, held:, wait_s:) returns a SupervisorJudge::Review, or nil
  # to send the alert unjudged. It is asked once, about a new stall that the
  # transcript confirmed, outside the alert and session locks. A "no" holds the
  # alert until the next scan and never longer; any failure sends it. All calls
  # of one scan share JUDGE_TOTAL_S, and the first outage ends them: the alerts
  # after that go out unjudged.
  NO_JUDGE = ->(_stall, held:, wait_s:) { }
  JUDGE_TOTAL_S = 30
  OUTAGE = /\Aunconfirmed \((?:timeout|unreachable|http_\d+)\)\z/
  TYPESAFE_JUDGE = lambda do |stall, held:, wait_s:|
    require_relative 'supervisor_judge'
    judge = SupervisorJudge.new(project: stall.cwd, max_wait_s: 0)
    judge.review(held: held, timeout_s: [ SupervisorJudge::TIMEOUT_S, wait_s ].min) { stall.transcript.excerpt }
  end

  # A late sync could run into RUN_LIMIT_S and make a good scan a failed one.
  GOAL_SYNC_UNTIL_S = 75
  # In a child with a limit of its own; it records its own result.
  GOAL_SYNC = -> { Triage::Command.run([ RbConfig.ruby, File.join(__dir__, 'goal_sync.rb'), 'check' ], 15) }

  def initialize(now: Time.now, notify: nil, judge: NO_JUDGE, alive: self.class.method(:alive?),
                 started_at: self.class.method(:started_at), timer: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                 judge_total: JUDGE_TOTAL_S, goal_sync: GOAL_SYNC, goals_max: GOALS_MAX_S, goals_latest: GOALS_LATEST_S)
    @now = now
    @notify = notify || SupervisorNotify.new(now: now)
    @judge = judge
    @alive = alive
    @started_at = started_at
    @timer = timer
    @judge_left = judge_total
    @goal_sync = goal_sync
    @goals_max = goals_max
    @goals_latest = goals_latest
    @alerts = SupervisorAlerts.new(now: now)
    @unknown_sessions = []
    @unknown_pids = []
    @blind = false
    @resting = []
  end

  # Returns the log row, or nil when another scan is running.
  def run
    @begun = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    FileUtils.mkdir_p(SupervisorAlerts.root, mode: 0o700)
    path = File.join(SupervisorAlerts.root, 'scan.lock')
    first = !File.exist?(path)
    File.open(path, File::RDWR | File::CREAT, 0o600) do |lock|
      next unless lock.flock(File::LOCK_EX | File::LOCK_NB)

      # The lock's mtime is the time of the last scan, its text that of the last wake.
      @slept = !first && @now - lock.mtime > SLEPT_S
      File.write(path, @now.utc.iso8601) if @slept
      @woke_at = File.read(path)[/\A\d{4}-\S+Z\z/]&.then { |at| Time.iso8601(at) }
      File.utime(@now, @now, path)
      log(scan)
    rescue StandardError => e
      log('ok' => false, 'error' => e.class.name)
      raise
    end
  end

  def timed_out = log('ok' => false, 'error' => 'timeout')

  # Runs the scan under the watchdog and returns the exit code. The scan has a
  # thread of its own, so that stopping it does not end the process before its
  # children are gone. Call exit! with the code: that thread may be stuck.
  def self.main(scan, limit: RUN_LIMIT_S)
    worker = Thread.new { scan.run }
    worker.report_on_exception = false # join raises it here
    finished = worker.join(limit)
    return 0 if finished

    worker.kill # first, or it would start the next child
    kill_children
    worker.join(2)
    kill_children
    scan.timed_out
    TIMED_OUT
  ensure
    kill_children if finished # a judge call that was given up may have left one
  end

  # Every descendant, with the process group of each: the mail command runs in
  # one of its own.
  def self.kill_children
    out, = SnsPublisher.run({}, [ 'ps', '-A', '-o', 'pid=', '-o', 'ppid=' ], timeout: 5)
    children = out.lines.map { |line| line.split.map(&:to_i) }.group_by(&:last)
    found = [ Process.pid ]
    found.each { |pid| found.concat(children.fetch(pid, []).map(&:first) - found) }
    found.drop(1).flat_map { |pid| [ -pid, pid ] }.each do |pid|
      Process.kill('KILL', pid)
    rescue SystemCallError
      next # already gone, or not the leader of a group
    end
  rescue SystemCallError
    nil # no ps on this host
  end

  def self.alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  rescue Errno::EPERM
    true
  end

  def self.started_at(pid)
    out, status = Open3.capture2({ 'LC_ALL' => 'C' }, 'ps', '-o', 'lstart=', '-p', pid.to_s)
    Time.parse(out) if status.success?
  rescue StandardError
    nil
  end

  private

  def scan
    began = @timer.call
    @decisions = []
    problems = []
    sessions = live_sessions(problems)
    sessions.each { |session| problems.concat(check(session)) }
    problems, holds = judged(problems)
    result = @alerts.apply(problems, keep: method(:undecided?))
    save_holds(holds)
    row = { 'ok' => !@blind, 'slept' => (true if @slept), 'sessions' => sessions.size, 'problems' => problems.size, 'sent' => result[:sent], 'resolved' => result[:resolved],
            'decisions' => @decisions, 'notify' => notify }
    sync_goals if @timer.call - began < GOAL_SYNC_UNTIL_S
    row.merge('goals' => goals_row(sessions)).compact
  end

  def sync_goals
    @goal_sync.call
  rescue StandardError
    nil
  end

  # Which sessions work on the pinned goals, for `supervisor_launchd.rb status`;
  # nil without a goal. It comes after the mails, and whatever goes wrong here
  # changes nothing else in the row.
  def goals_row(sessions)
    return { 'error' => 'no time left' } if Process.clock_gettime(Process::CLOCK_MONOTONIC) - @begun > @goals_latest

    read = Thread.new { goals_of(sessions) }
    read.report_on_exception = false # value raises it here
    return read.value if read.join(@goals_max)

    read.kill
    { 'error' => 'took too long' }
  rescue StandardError, ScriptError, NoMemoryError, SystemStackError => e
    { 'error' => e.class.name }
  end

  # Loaded here, so that a fault in this code cannot stop a scan from starting.
  def goals_of(sessions)
    require_relative 'live_sessions'
    return { 'error' => 'a file is too large' } if [ QueueGoal.path, GoalLinks.path ].any? { |file| File.size?(file).to_i > GOALS_MAX_BYTES }

    entries = QueueGoal.entries
    return if entries.empty?

    links = GoalLinks.load
    repos = sessions.map(&:cwd).uniq.to_h { |cwd| [ cwd, QueueGoal.repo_id(cwd, timeout: @goals_max * 0.4) ] }
    remotes = repos.values.compact.uniq.to_h { |repo| [ repo, QueueGoal.origin_id(repo) ] }
    # By id: the folder lists its files in any order.
    on = sessions.sort_by(&:id).map do |session|
      repo = repos[session.cwd]
      [ GoalLinks.of(entries.compact, session: session.id, repo: repo, remote: remotes[repo], links: links), session ]
    end
    ranked = entries.compact.map do |goal|
      mine = on.select { |link, _| link.goal == goal }
      { 'name' => LiveSessions.clean(goal.name), 'on' => mine.map { |link, session| goal_session(link, session) } }
    end
    unread = [ ('some goals' if entries.include?(nil)), ('the corrections' if links.nil?) ].compact
    homeless = sessions.count { |session| repos[session.cwd].nil? }
    { 'ranked' => ranked, 'unread' => (unread if unread.any?), 'no_repo' => (homeless if homeless.positive?) }.compact
  end

  def goal_session(link, session)
    { 'session' => LiveSessions.clean(session.id)[0, LiveSessions::MIN_ID], 'project' => LiveSessions.clean(session.project), 'why' => link.why }
  end

  # A problem not seen this time has cleared, unless its source was unreadable
  # or its agent has not had its time since the machine woke.
  def undecided?(entry)
    @blind || @unknown_sessions.include?(entry['session']) || @unknown_pids.include?(entry['pid']) ||
      @resting.include?(entry.values_at('session', 'subject'))
  end

  def live_sessions(problems)
    dir = File.join(Dir.home, '.claude', 'sessions')
    names = Dir.children(dir).grep(/\A\d+\.json\z/)
    names.filter_map { |name| live_session(File.join(dir, name), name.to_i, problems) }.uniq(&:id)
  rescue SystemCallError => e
    @blind = true
    problems << unreadable('scanner', 'sessions', 'unknown', reason: e.class.name).merge('no_file' => true)
    []
  end

  def live_session(path, pid, problems)
    return unless @alive.call(pid)

    data = read_hash(path)
    id, cwd = data.values_at('sessionId', 'cwd')
    raise TypeError, 'unknown shape' unless id.is_a?(String) && id.match?(Pulse::SESSION_ID) && !id.include?('..') && cwd.is_a?(String)

    Session.new(id: id, pid: pid, project: File.basename(cwd), cwd: cwd) unless reused?(pid, data['startedAt'])
  rescue Errno::ENOENT
    nil # the session ended between the listing and the read
  rescue StandardError => e
    @unknown_pids << pid
    problems << unreadable("pid-#{pid}", 'session', 'unknown', reason: e.class.name).merge('pid' => pid, 'no_file' => true)
    nil
  end

  # A crash leaves the file behind, and its pid can come back as another process.
  def reused?(pid, started_ms)
    process = @started_at.call(pid)
    process && started_ms.is_a?(Integer) && process > Time.at(started_ms / 1000.0) + START_SLACK_S
  end

  # A writer may be mid-write, so a file that does not parse is read twice.
  def read_hash(path)
    tries ||= 0
    data = JSON.parse(File.read(path, encoding: 'UTF-8'))
    raise TypeError, 'not an object' unless data.is_a?(Hash)

    data
  rescue JSON::ParserError
    raise if (tries += 1) > 1

    sleep 0.05
    retry
  end

  def check(session)
    file = File.join(Pulse.session_dir(session.id), 'pulse_agents.json')
    return [] unless File.exist?(file)

    agents = read_hash(file).reject { |id, agent| interrupted?(session, id, agent) }
    agents.filter_map { |id, agent| check_agent(session, id, agent, agents) }
  rescue StandardError => e
    @unknown_sessions << session.id
    [ unreadable(session.id, 'pulse_agents', session.project, reason: e.class.name).merge('pid' => session.pid) ]
  end

  # Only an entry over its limit costs a read.
  def interrupted?(session, id, agent)
    SupervisorCore.stalled?(agent, @now) && SupervisorTranscript.new(session: session.id, agent_id: id).interrupted?
  rescue SupervisorCore::Unreadable
    false # check_agent reports it
  end

  # The main agent counts only when a call of its own hangs with no subagent
  # open: otherwise it is idle or waiting on a subagent. The call may also stand
  # at a permission prompt, and the user should hear of either.
  def check_agent(session, id, agent, agents)
    return unless SupervisorCore.stalled?(agent, @now)
    return if id == 'main' && !(agent['tool_in_flight'] && agents.size == 1)
    return if agent['spawning'] && SupervisorCore.waits_on_agent?(id, SupervisorTranscript.refresh(session.id, agents, @now).first, @now)

    since = agent['last_tool_at'] || agent['started_at']
    at = Time.parse(since)
    return if @now - at > AGENT_TTL_S

    agent = agent.merge('last_tool_at' => @woke_at.iso8601) if @woke_at && @woke_at > at
    return rest(session, id) unless SupervisorCore.stalled?(agent, @now)

    transcript = SupervisorTranscript.new(session: session.id, agent_id: id)
    confirmation, at = transcript.confirm(agent, @now)
    decide(session.id, id, 'stall', confirmation)
    return if confirmation == 'active'

    { 'session' => session.id, 'kind' => 'stall', 'subject' => id, 'since' => since, 'project' => session.project,
      'pid' => session.pid, 'confirmation' => confirmation, 'line' => stall_line(session, id, at, confirmation),
      'stall' => Stall.new(session: session.id, project: session.project, cwd: session.cwd, agent_id: id, agent: agent,
                           transcript: transcript) }
  rescue SupervisorCore::Unreadable
    @unknown_sessions << session.id
    unreadable(session.id, id, session.project, reason: 'activity time').merge('pid' => session.pid)
  end

  def rest(session, id)
    @resting << [ session.id, id ]
    nil
  end

  def stall_line(session, id, since, confirmation)
    who = id == 'main' ? 'main agent' : "agent #{id}"
    "[cf] supervisor: #{session.project} #{who} has made no progress for #{((@now - since) / 60).floor} minutes (#{confirmation})"
  end

  def unreadable(session, subject, project, reason:)
    decide(session, subject, 'unreadable', reason)
    { 'session' => session, 'kind' => 'unreadable', 'subject' => subject, 'project' => project, 'confirmation' => 'cannot confirm',
      'line' => "[cf] supervisor: #{project} unhealthy: unreadable (#{subject})" }
  end

  def decide(session, subject, kind, outcome)
    @decisions << { 'session' => session, 'subject' => subject, 'kind' => kind, 'outcome' => outcome }
  end

  # Returns the problems to alert on now and the holds to keep. A held stall is
  # left out of this scan's problems, so nothing is sent or mailed for it yet.
  def judged(problems)
    entries = @alerts.entries
    before = SupervisorAlerts.with_json(holds_path, &:dup)
    holds = before.select { |_, hold| undecided?(hold) }
    now = problems.reject do |problem|
      stall = problem.delete('stall')
      next unless stall && problem['confirmation'] == 'confirmed' && @alerts.new?(problem, entries)

      key = @alerts.key(problem)
      held = before.dig(key, 'since') == problem['since']
      review = review(stall, held)
      row = @decisions.find { |d| d['kind'] == 'stall' && d.values_at('session', 'subject') == [ stall.session, stall.agent_id ] }
      row['judge'] = review ? [ review.action, review.mark ].compact.join(': ') : 'not_asked'
      next holds[key] = problem.slice('session', 'subject', 'pid', 'since') if review&.action == :hold && !held

      problem['line'] += "; judge: #{review.mark.delete_prefix('judge ')}" if review&.mark
      holds.delete(key)
      false
    end
    [ now, holds ]
  end

  # nil when the judge is out of reach or out of time in this scan. A stall that
  # was held before is never asked about again, so that call costs nothing.
  def review(stall, held)
    return if @judge_left <= 0 && !held

    started = @timer.call
    call = Thread.new { @judge.call(stall, held: held, wait_s: @judge_left) }
    call.report_on_exception = false # value raises it here
    unless call.join([ @judge_left, 1 ].max)
      call.kill
      @judge_left = 0
      return
    end
    review = call.value
    @judge_left -= @timer.call - started
    @judge_left = 0 if review&.mark.to_s.match?(OUTAGE)
    review
  rescue StandardError => e
    decide(stall.session, stall.agent_id, 'judge', e.class.name)
    nil
  end

  # Saved after the alerts: a crash in between can only ask the judge again.
  def save_holds(holds)
    SupervisorAlerts.with_json(holds_path) { |data| data.replace(holds) }
  end

  def holds_path = File.join(SupervisorAlerts.root, 'holds.json')

  # Tried on every scan, not only when an alert repeats, so a waiter that dies
  # or a failed publish is covered on the next one. The notifier limits the rate.
  # The alert tried longest ago goes first, so a slow one cannot use up the time
  # of the others on every scan.
  def notify
    left = MAIL_TOTAL_S
    due = @alerts.entries.select { |_, entry| mail_due?(entry) }
    due.sort_by { |_, entry| [ entry.dig('mail', 'attempted_at').to_s, entry['first_seen'] ] }.map do |key, entry|
      started = @timer.call
      result = left < MAIL_MIN_S ? defer(key) : @alerts.mail(key) { send_mail(entry, left) }
      left -= @timer.call - started
      @alerts.ack(key, first_seen: entry['first_seen']) if main_stall?(entry) && result == 'sent'
      { 'session' => entry['session'], 'kind' => entry['kind'], 'result' => result }
    end
  end

  # A mail that is owed stays due until SNS takes it, also when a waiter has
  # come and spoken since. A problem is mailed once, so a false one cannot fill
  # a day. A hung main call is always mailed: no waiter speaks for it.
  def mail_due?(entry)
    return false if entry['resolved_at']

    return true if SupervisorAlerts.mail_waits?(entry)
    return false if entry.dig('mail', 'sent_at')

    !entry['acked_at'] && (main_stall?(entry) || !heard?(entry['session']))
  end

  def send_mail(entry, left)
    @notify.call(entry, timeout_s: left)
  rescue StandardError => e
    "failed (#{e.class.name})"
  end

  def defer(key)
    @alerts.want_mail(key)
    'deferred'
  end

  def main_stall?(entry) = entry.values_at('kind', 'subject') == %w[stall main]

  # Whether a waiter runs and may speak: it is silent while a dialog is open and
  # once it has reached its cap.
  def heard?(session)
    return false if session.start_with?('pid-') || !SupervisorAlerts.waiter?(session)

    !SupervisorWaiting.new(session).question_open? && !SupervisorWait::Wakes.new(session).capped?(@now)
  end

  def log(row)
    file = SupervisorAlerts.scan_log
    File.rename(file, "#{file}.1") if File.size?(file).to_i > LOG_MAX_BYTES
    row = { 'at' => @now.utc.iso8601 }.merge(row)
    File.write(file, "#{JSON.generate(row)}\n", mode: 'a', perm: 0o600)
    row
  end
end

exit!(SupervisorScan.main(SupervisorScan.new(judge: SupervisorScan::TYPESAFE_JUDGE))) if __FILE__ == $PROGRAM_NAME
