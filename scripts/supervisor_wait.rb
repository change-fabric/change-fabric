#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'open3'
require 'time'
require 'fileutils'

# A partial runtime copy must not turn a hook into a stack trace.
begin
  require_relative 'hook_event'
  require_relative 'cf_state'
  require_relative 'pulse_store'
  require_relative 'pulse_precheck'
  require_relative 'supervisor_core'
  require_relative 'supervisor_alerts'
  require_relative 'supervisor_transcript'
  require_relative 'supervisor_waiting'
  require_relative 'triage/paths'
rescue LoadError
  exit 0 if __FILE__ == $PROGRAM_NAME
  raise
end

# The hook-armed waiter: an asyncRewake hook that sleeps beside the session and
# exits 2 with one line on stderr, which wakes an idle model, only for a new
# fact (a stall, an error, unreadable state or a band change) or for a reminder
# that the session waits on its user (SupervisorWaiting). Every other end is a
# silent exit 0. The next hook event arms another.
#
# It runs where pulse engaged. A wait on the user arms it anywhere else, for that
# wait and for scanner alerts only: the scanner leaves those to whoever holds
# the lock.
#
# It arms only in a session a person sits at. `claude -p` waits for its hooks
# before it exits, so a waiter there would hold the run for hours.
#
# Measured on Claude Code 2.1.354 (macOS, interactive), and relied on here:
# - Exit 2 wakes a session idle for 60 minutes and stderr reaches the model.
#   Exit 0 wakes nothing.
# - The hook `timeout` is enforced by SIGTERM with no wake, and is 600 s when
#   unset. Values up to 3000000 s are accepted; how long one is honored is not
#   measured. An early SIGTERM is no worse than leaving: the next event arms
#   another. So the installer sets TIMEOUT_S and the waiter leaves before it.
# - Every event starts a new process; nothing is deduped or cancelled. A wake is
#   itself a UserPromptSubmit ("<task-notification>...") and then a Stop, so a
#   hook that always exits 2 loops without bound. Hence the lock, the cap, and
#   no reset of cap or backoff by either event.
# - /exit and a closed terminal end the hook. SIGKILL of the host orphans it, and
#   /clear leaves it running to wake the new conversation under a new session
#   id. Hence the owner checks on every poll.
# - CLAUDE_CODE_ENTRYPOINT is `cli` and CLAUDE_CODE_SESSION_ATTENDED is `1` in the
#   hooks of a terminal session. The host sets both itself: `-p`, piped input
#   and stream-json give `sdk-cli` (or the SDK's own name) and `0`, whatever the
#   caller's environment held.
# - A running waiter is not in background_tasks, so it never counts as work.
class SupervisorWait
  TIMEOUT_S = 86_400
  LIFETIME_S = 82_800
  POLL_S = 30
  # A poll this late means the machine slept: agents were asleep too, so their
  # quiet time counts from the wake. Everything else gets WAKE_GRACE_S to settle.
  SLEPT_S = 120
  WAKE_GRACE_S = 300
  # Hooks for one event run in parallel; the stamp hook must land first.
  SETTLE_S = 5
  # Whether a wake from a SubagentStart hook reaches the main thread is not
  # measured, so events known to run there get the first claim on the lock.
  SUBAGENT_SETTLE_S = 10
  EVENTS = %w[SessionStart UserPromptSubmit SubagentStart PostToolUse Stop].freeze
  STARTS_WORK = %w[Agent Task Workflow].freeze
  LINE_MAX = 400
  PREFIX = '[cf] supervisor: '

  # The session's waiter lock, or nil when another waiter has it. The scanner
  # probes with a shared lock for an instant, so a busy lock is tried again.
  # The caller keeps the file open for as long as it waits.
  def self.lock(session)
    path = SupervisorAlerts.waiter_lock(session)
    FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
    file = File.open(path, File::RDWR | File::CREAT, 0o600)
    5.times do
      return file if file.flock(File::LOCK_EX | File::LOCK_NB)

      sleep 0.05
    end
    file.close
    nil
  end

  # The host process this hook belongs to, and the session it is running now.
  # A marker file per host pid is written by every event, so a waiter from
  # before a /clear sees that its session is gone.
  class Owner
    SHELLS = %w[sh bash zsh dash].freeze

    def initialize(pid: nil)
      @parent = Process.ppid
      @pid = pid || host_pid(@parent)
    end

    def alive?
      return false unless Process.ppid == @parent

      Process.kill(0, @pid)
      true
    rescue Errno::EPERM
      true
    rescue SystemCallError
      false
    end

    def claim(session)
      FileUtils.mkdir_p(dir, mode: 0o700)
      prune
      tmp = "#{path}.#{Process.pid}.tmp"
      File.write(tmp, session, perm: 0o600)
      File.rename(tmp, path)
    end

    def current?(session)
      File.read(path) == session
    rescue Errno::ENOENT
      true
    end

    private

    def dir = File.join(SupervisorAlerts.root, 'owners')
    def path = File.join(dir, @pid.to_s)

    # A hook may run under a shell that outlives the host, so step over it.
    def host_pid(pid)
      3.times do
        out, status = Open3.capture2('ps', '-o', 'ppid=', '-o', 'comm=', '-p', pid.to_s)
        parent, name = out.strip.split(/\s+/, 2)
        break unless status.success? && parent.to_i > 1 && SHELLS.include?(File.basename(name.to_s).delete_prefix('-'))

        pid = parent.to_i
      end
      pid
    rescue SystemCallError
      pid
    end

    def prune
      Dir.children(dir).grep(/\A\d+\z/).each do |name|
        Process.kill(0, name.to_i)
      rescue Errno::ESRCH
        FileUtils.rm_f(File.join(dir, name))
      rescue SystemCallError
        next
      end
    end
  end

  # The hard cap on wakes in a row, kept on disk because each waiter is a new
  # process. A prompt the user typed ends the run, and so does an hour without
  # a wake, so an unattended session still hears what was held back.
  class Wakes
    CAP = 5
    RESET_S = 3600

    def initialize(session)
      @path = File.join(SupervisorAlerts.session_dir(session), 'wakes.json')
    end

    def capped?(now) = SupervisorAlerts.with_json(@path) { |data| run(data, now) >= CAP }

    def record(now)
      SupervisorAlerts.with_json(@path) { |data| data['wakes'] = { 'count' => run(data, now) + 1, 'last_at' => now.utc.iso8601 } }
    end

    def reset = FileUtils.rm_f(@path)

    private

    def run(data, now)
      wakes = data['wakes']
      return 0 unless wakes.is_a?(Hash)

      # abs: a clock set back must not hold the cap for longer than an hour.
      (now - Time.parse(wakes['last_at'])).abs >= RESET_S ? 0 : wakes['count'].to_i
    rescue ArgumentError, TypeError
      0
    end
  end

  # Scanner alerts for one session that no waiter has printed yet.
  class Inbox
    def initialize(session, clock:)
      @session = session
      @clock = clock
      @file = SupervisorAlerts.alert_file(session)
    end

    # A stat unless the file changed since the last read that found nothing.
    def unread
      mtime = File.mtime(@file)
      return [] if mtime == @read_at

      rows = pending
      @read_at = mtime if rows.empty?
      rows
    rescue Errno::ENOENT
      []
    end

    def ack(rows)
      alerts = SupervisorAlerts.new(now: @clock.call)
      rows.each { |row| alerts.ack(row['key'], first_seen: row['first_seen']) }
    end

    private

    # `entries` waits for a scan that is still writing. An unknown line is
    # skipped: its entry stays unacked, so the scanner repeats or emails it. So
    # is a hung main call, which the scanner always emails.
    def pending
      entries = SupervisorAlerts.new(now: @clock.call).entries
      rows = File.readlines(@file, encoding: 'UTF-8').filter_map do |line|
        JSON.parse(line)
      rescue JSON::ParserError
        nil
      end
      rows.grep(Hash).to_h { |row| [ row['key'], row ] }.values.select do |row|
        next if row.values_at('kind', 'subject') == %w[stall main]

        entry = entries[row['key']]
        entry && !entry['acked_at'] && !entry['resolved_at'] && entry['first_seen'] == row['first_seen'] && row['line'].is_a?(String)
      end
    end
  end

  # One snapshot for SupervisorCore.tick, from the stamp hook's record and the
  # pulse files. What cannot be read becomes an `unreadable` error.
  class Facts
    AGENT_TTL_S = 86_400
    # Task and cron counts are seen only on Stop and events only on a pass, so
    # an old one stops counting as work. Otherwise it would block suspend.
    STALE_S = 3600
    ERROR_EVENTS = %w[ci_red resource_gate_fail].freeze

    # `open` is what the core has said: { alert key => since }.
    def initialize(session, record, now, woke_at: nil, open: nil)
      @session = session
      @record = record
      @now = now
      @woke_at = woke_at
      @open = open || {}
    end

    def to_h
      check = PulsePrecheck.new(@session, now: @now)
      agents, unconfirmed = self.agents
      events = pending_events(check)
      { 'session' => @session, 'open_subagents' => Array(@record['open_subagents']).select { |a| fresh?(a, 'started_at', AGENT_TTL_S) },
        'workflow_active' => @record['workflow_active'] ? true : false,
        'background_tasks' => background_tasks, 'session_crons' => counted('session_crons'),
        'pending_events' => events.size, 'agents' => agents, 'unconfirmed' => unconfirmed,
        'waiting_on_user' => SupervisorWaiting.new(@session).active?,
        'errors' => deadline_errors(check, agents) + event_errors(events), 'report' => report }
    rescue StandardError
      { 'session' => @session, 'errors' => [ { 'kind' => 'unreadable', 'subject' => 'pulse state' } ] }
    end

    # [agents, ids whose stall the transcript could not confirm].
    def agents
      SupervisorTranscript.refresh(@session, recent(@record['agents']).to_h { |id, agent| [ id, rested(id, agent) ] }, @now)
    end

    private

    # Quiet time from the wake, for an agent that has not moved since. A stall
    # that was said already keeps its time, so a sleep does not repeat it.
    def rested(id, agent)
      return agent unless @woke_at

      at = Time.parse(agent['last_tool_at'] || agent['started_at'])
      return agent if at >= @woke_at

      said = @open[stall_key(id)]
      agent.merge('last_tool_at' => said && Time.parse(said) >= at ? said : @woke_at.utc.iso8601)
    rescue ArgumentError, TypeError, NoMethodError
      agent # the core reports it
    end

    def stall_key(id) = SupervisorCore.alert_key(@session, 'stall', id)

    # A child known only from its events, before it had its time since the wake.
    def resting?(id) = !@woke_at.nil? && @now - @woke_at < SupervisorCore::STALL_S && !@open.key?(stall_key(id))

    # An entry whose time cannot be read is kept: the core reports it.
    def recent(agents)
      agents.is_a?(Hash) ? agents.select { |_, agent| fresh?(agent, 'last_tool_at', AGENT_TTL_S) } : {}
    end

    def fresh?(row, field, ttl)
      @now - Time.parse(row[field]) < ttl
    rescue ArgumentError, TypeError, NoMethodError
      true
    end

    def within?(at) = !at.nil? && @now - Time.parse(at) < STALE_S

    def counted(name) = within?(@record['counts_at']) ? @record[name].to_i : 0

    # A launch since the last Stop is not in the count yet.
    def background_tasks
      launched = @record['background_at']
      newer = within?(launched) && (@record['counts_at'].nil? || Time.parse(launched) > Time.parse(@record['counts_at']))
      [ counted('background_tasks'), newer ? 1 : 0 ].max
    end

    def pending_events(check)
      rows = check.read_events.drop(PulseStore.new(@session).cursor['consumed_events'].to_i)
      rows.select { |row| row['event'] && !row['fingerprint'] && fresh?(row, 'at', STALE_S) }
    end

    # The pre-check's other deadlines. Agent stalls are the core's own rule.
    def deadline_errors(check, agents)
      check.deadlines.filter_map do |deadline|
        kind, subject = deadline['reason'].split(':', 2)
        { 'kind' => kind, 'subject' => subject.to_s } unless kind == 'stall' && (agents.key?(subject) || resting?(subject))
      end
    end

    def event_errors(events)
      events.select { |row| ERROR_EVENTS.include?(row['event']) }.map do |row|
        { 'kind' => row['event'], 'subject' => row.values_at('pr', 'head_sha', 'detail').compact.join(' ') }
      end
    end

    # The report triage last published, cut to this session's repo. No read of
    # the forge happens here; no report, or a broken one, is no band.
    def report
      data = JSON.parse(File.read(Triage::Paths.report_file, encoding: 'UTF-8'))
      units = data['units'].select { |unit| @record['project_id'].to_s.end_with?("/#{unit['repo']}") }
      { 'units' => units, 'groups' => data['groups'].select { |group| units.any? { |unit| unit['group'] == group['group'] } } }
    rescue StandardError
      nil
    end
  end

  def initialize(event, home: Dir.home, clock: -> { Time.now }, sleeper: method(:sleep), owner: nil, err: $stderr, lifetime: LIFETIME_S, env: ENV) # rubocop:disable Metrics/ParameterLists
    @event = event
    @name = event['hook_event_name'].to_s
    @session = event['session_id'].to_s
    @home = home
    @clock = clock
    @sleeper = sleeper
    @owner = owner
    @err = err
    @lifetime = lifetime
    @env = env
  end

  # Returns the exit code: 2 with a line on stderr, or 0.
  def run
    return 0 unless attended?
    return 0 unless EVENTS.include?(@name) && @session.match?(/\A\w[\w.-]*\z/) && File.directory?(@event['cwd'].to_s)
    # A subagent's own tool call: its hook may report to the subagent.
    return 0 if @name == 'PostToolUse' && (@event['agent_id'] || !starts_work?)

    @owner ||= Owner.new
    @owner.claim(@session)
    @wakes = Wakes.new(@session)
    @wakes.reset if user_prompt?
    return nudge if SupervisorAlerts.waiter?(@session)

    @sleeper.call(@name == 'SubagentStart' ? SUBAGENT_SETTLE_S : SETTLE_S)
    return 0 unless armed? { waiting.active? }
    return nudge unless (lock = self.class.lock(@session))

    begin
      supervise
    rescue SignalException => e
      log('terminated', 'signal' => e.message)
      waiting.clear # the session closed, and resuming it takes a prompt anyway
      0
    ensure
      lock.close
    end
  rescue StandardError => e
    log('failed', 'error' => e.class.name) if lock
    0
  end

  private

  # Anything else, an unset variable included, is not known to be a terminal.
  def attended? = @env.values_at('CLAUDE_CODE_ENTRYPOINT', 'CLAUDE_CODE_SESSION_ATTENDED') == %w[cli 1]

  def starts_work? = @name == 'SubagentStart' || (@name == 'PostToolUse' && STARTS_WORK.include?(@event['tool_name']))

  def user_prompt?
    @name == 'UserPromptSubmit' && !SupervisorWaiting.machine_prompt?(@event['prompt']) && !waiting.cron?(@event['prompt'])
  end

  # Another waiter has the session. New work brings its next check forward.
  def nudge
    FileUtils.touch(nudge_file) if starts_work?
    0
  end

  # Kept, because the directory the session started in may be deleted later.
  def record
    @record ||= CfState.new(host: 'claude', project: @event['cwd'], session_id: @session, root: CfState.root(home: @home), home: @home)
    @record.pulse
  end

  # Where pulse engaged, or for a wait on the user (the block), and never after
  # `/cf:pulse off`. A record that cannot be read counts as engaged if a waiter
  # ran here before, so it gets reported.
  def armed?
    data = record
    @engaged = !data['engaged_at'].nil?
    @opted_out = data['opted_out']
    !@opted_out && (@engaged || yield)
  rescue StandardError
    @engaged = File.file?(state_file)
  end

  def waiting = @waiting ||= SupervisorWaiting.for(@session, project: @event['cwd'], clock: @clock)

  # What only the waiter knows about a wait: away mode, and a main agent that
  # is still at work or stands at a permission prompt.
  def wait_facts
    data = record
    { away: @record.read['availability'] == 'away', busy: data['agents'].is_a?(Hash) && data['agents'].key?('main') }
  end

  # True when a reminder to the user is due and nothing holds it back.
  def reminder?
    result = waiting.check(**wait_facts)
    log('waiting', 'verdict' => result[:note]) if result[:note]
    log('waiting_held', 'reason' => result[:reason]) if result[:reason] && result[:reason] != @wait_hold
    @wait_hold = result[:reason]
    result[:action] == :remind
  rescue StandardError => e
    log('waiting_failed', 'error' => e.class.name) unless @wait_hold == 'failed'
    @wait_hold = 'failed'
    false
  end

  def supervise
    load_state
    @inbox = Inbox.new(@session, clock: @clock)
    @started = @last_poll = @clock.call
    @quiet_until = @started
    @nudged_at = nudge_mtime
    return 0 unless resume

    log('armed', 'event' => @name)
    SupervisorWaiting.prune(@started)
    loop do
      code = poll(@clock.call)
      return code if code

      @sleeper.call(POLL_S)
    end
  end

  # A suspended session stays suspended until there is work or a user again.
  def resume
    return true unless @state['suspended_at']
    return false unless user_prompt? || starts_work? || @inbox.unread.any? || !SupervisorCore.empty?(facts(@started))

    @state = SupervisorCore.rearm(@state)
    @next_check = nil
    save
    true
  end

  # One look every POLL_S. Returns an exit code, or nil to keep waiting.
  def poll(now)
    if (reason = over)
      log(reason)
      waiting.clear unless reason == 'done'
      return 0
    end
    note_gaps(now)
    expired = now - @started >= @lifetime
    return if now < @quiet_until || (@held && @wakes.capped?(now) && !expired)
    return leave_quietly(expired) if waiting.question_open?

    @held = false
    alerts = @inbox.unread
    remind = reminder?
    code = check(now, alerts, remind) if expired || remind || alerts.any? || @next_check.nil? || now >= @next_check || new_stall?(now)
    return code if code || !expired

    log('expired')
    0
  end

  # A question is open, so nothing is said, not even on the way out.
  def leave_quietly(expired)
    return unless expired

    log('expired')
    0
  end

  # A stall does not wait for the backoff step to end. Only one the core has
  # not said yet counts, so a stall that goes on never brings a check forward.
  def new_stall?(now)
    return false unless @engaged

    agents, = snapshot(now).agents
    agents.any? do |id, agent|
      next if id == 'main' || SupervisorCore.waits_on_agent?(id, agents, now)

      SupervisorCore.stalled?(agent, now) &&
        @state.dig('open', SupervisorCore.alert_key(@session, 'stall', id)) != (agent['last_tool_at'] || agent['started_at'])
    end
  rescue StandardError
    false # unreadable state is the full check's to report
  end

  # Why this waiter should no longer run.
  def over
    return 'orphaned' unless @owner.alive?
    return 'stale_session' unless @owner.current?(@session)

    return if armed? { waiting.pending? }

    @opted_out ? 'off' : 'done'
  end

  # Wall clock throughout: a machine that slept past a check is due at once,
  # after a grace for its agents to move again.
  def note_gaps(now)
    if now - @last_poll > SLEPT_S
      @quiet_until = now + WAKE_GRACE_S
      @woke_at = now
      save # the next waiter counts from it too
      log('machine_slept', 'seconds' => (now - @last_poll).round)
    end
    @last_poll = now
    touched = nudge_mtime
    return if touched == @nudged_at

    @nudged_at = touched
    @next_check = [ @next_check, now + SupervisorCore.next_delay(0) ].compact.min
  end

  # A full check. The core says each problem once; a scanner alert for a
  # problem the core has already said, or for an agent that has moved since, is
  # acked without a second wake.
  def check(now, alerts, remind = false)
    known = @state['open'] || {}
    facts = facts(now)
    result = SupervisorCore.tick(@state, facts, now)
    open = result[:state]['open']
    fresh = alerts.reject { |row| open.key?(row['key']) || (row['kind'] == 'stall' && facts['agents'].to_h.key?(row['subject'])) }
    lines = [ result[:line], *unconfirmed(facts, open, known), *fresh.map { |row| row['line'] } ].compact
    return speak(now, result, alerts, lines, remind) if remind || lines.any?

    keep(result, now)
    @inbox.ack(alerts)
    log(result[:action].to_s, 'delay' => result[:delay], 'step' => result[:state]['step'])
    0 if result[:action] == :suspend
  end

  # The wake is counted before anything is printed: if it cannot be counted,
  # the session is not woken. A capped wake leaves state and alerts as they
  # were, so both come due again when the cap resets. A reminder is a line of
  # its own, taken only now, so a user who has just answered is not asked. Its
  # text quotes the session and is never logged.
  def speak(now, result, alerts, lines, remind) # rubocop:disable Metrics/ParameterLists
    if @wakes.capped?(now)
      log('capped', 'cap' => Wakes::CAP, 'held' => lines.size + (remind ? 1 : 0))
      @held = true
      return
    end
    @wakes.record(now)
    keep(result, now)
    line = one_line(lines) if lines.any?
    reminder = waiting.remind!(**wait_facts) if remind
    [ line, reminder ].compact.each { |text| @err.puts(text) }
    @err.flush
    @inbox.ack(alerts)
    log('alert', 'line' => line) if line
    log('reminded') if reminder
    2 if line || reminder
  end

  def unconfirmed(facts, open, known)
    new = Array(facts['unconfirmed']).select do |id|
      key = SupervisorCore.alert_key(@session, 'stall', id)
      open.key?(key) && open[key] != known[key]
    end
    [ ("cannot confirm #{new.join(', ')}" unless new.empty?) ]
  end

  def one_line(lines)
    "#{PREFIX}#{lines.map { |line| line.gsub(/[[:space:][:cntrl:]]+/, ' ').delete_prefix(PREFIX) }.join('; ')}"[0, LINE_MAX]
  end

  def facts(now)
    return { 'session' => @session, 'waiting_on_user' => waiting.active? } unless @engaged

    snapshot(now).to_h
  rescue StandardError
    { 'session' => @session, 'errors' => [ { 'kind' => 'unreadable', 'subject' => 'session record' } ] }
  end

  def snapshot(now) = Facts.new(@session, record, now, woke_at: @woke_at, open: @state['open'])

  def keep(result, now)
    @state = result[:state]
    @next_check = result[:delay] && (now + result[:delay])
    save
  end

  # The next check time outlives the process, so re-arming after a wake goes on
  # with the same backoff instead of starting again.
  def load_state
    data = File.file?(state_file) ? JSON.parse(File.read(state_file, encoding: 'UTF-8')) : {}
    @state = data.fetch('state', {}).to_h
    @next_check = data['next_check_at'] && Time.parse(data['next_check_at'])
    @woke_at = data['woke_at'] && Time.parse(data['woke_at'])
  rescue StandardError
    log('state_unreadable')
    @state = {}
    @next_check = @woke_at = nil
  end

  def save
    File.write("#{state_file}.tmp", JSON.generate({ 'state' => @state, 'next_check_at' => @next_check&.utc&.iso8601, 'woke_at' => @woke_at&.utc&.iso8601 }.compact), perm: 0o600)
    File.rename("#{state_file}.tmp", state_file)
  end

  def dir = SupervisorAlerts.session_dir(@session)
  def state_file = File.join(dir, 'supervisor.json')
  def nudge_file = File.join(dir, 'work.stamp')
  def nudge_mtime = File.exist?(nudge_file) ? File.mtime(nudge_file) : nil

  def log(decision, detail = {})
    row = { 'at' => @clock.call.utc.iso8601, 'pid' => Process.pid, 'decision' => decision }.merge(detail)
    File.write(File.join(dir, 'supervisor.log.jsonl'), "#{JSON.generate(row)}\n", mode: 'a', perm: 0o600)
  end
end

exit(SupervisorWait.new(HookEvent.read).run) if __FILE__ == $PROGRAM_NAME
