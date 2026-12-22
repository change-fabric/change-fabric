#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'time'
require 'fileutils'

# A partial runtime copy must not turn every tool call into a stack trace.
begin
  require_relative 'hook_event'
  require_relative 'cf_state'
require_relative 'cf_project_identity'
  require_relative 'pulse_store'
  require_relative 'pulse_precheck'
  require_relative 'pulse_watch'
  require_relative 'supervisor_waiting'
rescue LoadError
  exit 0 if __FILE__ == $PROGRAM_NAME
  raise
end

# Claude hook on the EVENTS below. It stamps the C6 activity fields into the CfState session record and detects engage
# triggers. It never dispatches work: until Pulse::ACTIVATED is true and every
# ready part is installed (C8), it only records, and prints nothing.
class PulseStamp
  EVENTS = %w[SessionStart PreToolUse PermissionRequest PostToolUse PostToolUseFailure UserPromptSubmit SubagentStart SubagentStop
              Stop].freeze
  # A failed call never reaches PostToolUse, so both end a call.
  CALL_ENDS = %w[PostToolUse PostToolUseFailure].freeze
  # A call waiting on the human is not a hung call.
  USER_WAITS = %w[AskUserQuestion ExitPlanMode].freeze
  # A call to one of these lasts as long as the agent it started.
  SPAWNS = %w[Agent Task].freeze
  # Background tasks that are no agent and hold none.
  AGENTLESS = [ 'shell', 'monitor', 'MCP task', 'cloud session' ].freeze
  # What a new process starts without. The old one took its agents with it.
  PROCESS_STATE = %w[agents open_subagents workflow_active background_at background_tasks session_crons counts_at].freeze
  SPEAKS_ON = %w[PostToolUse SubagentStart].freeze
  COALESCE_S = 300
  MISSING_LOG_S = 3600
  # The hook-armed waiter (supervisor_wait.rb) covers an engaged session within
  # seconds. The model is asked for the fallback only if it has not by then.
  ARM_GRACE_S = 60
  AGENT_TTL_S = 86_400
  # A background task has no stop event, so it counts as active work for an
  # hour after the call that started it. A heuristic, stated in the cf:pulse
  # skill; long tasks re-stamp it with every later background call.
  BACKGROUND_S = 3600
  PLAN_FILE = %r{([^\s"'\\]+?)/(?:workflow\.js|plan\.md|goal\.md)(?=[\s"'\\]|\z)}
  SAFE_ID = /\A\w[\w.-]*\z/
  ARM = '[cf] pulse engaged: arm watcher (run pulse_watch.rb --session %s with run_in_background)'
  REARM = '[cf] pulse watcher stale: re-arm (run pulse_watch.rb --session %s with run_in_background)'
  DUE = '[cf] pulse due'

  def initialize(event, home: Dir.home, now: Time.now, activated: Pulse::ACTIVATED, bin: __dir__)
    @event = event
    @name = event['hook_event_name'].to_s
    @home = home
    @now = now
    @activated = activated
    @bin = bin
    @session = event['session_id'].to_s
  end

  # Returns the additionalContext text, or nil. Never raises into the hook.
  def call
    return unless EVENTS.include?(@name) && @session.match?(SAFE_ID) && File.directory?(@event['cwd'].to_s)
    return if state.pulse['opted_out']

    @away = state.read['availability'] == 'away' # read outside the record lock
    record = state.update_pulse { |pulse| stamp(pulse) }
    return if record.empty?

    stamp_waiting
    dispatch(record)
  rescue StandardError
    nil
  end

  def self.missing_parts(bin:, home:)
    Pulse::READY_PARTS.reject { |part| File.file?(installed_path(part, bin: bin, home: home)) }
  end

  # The installer links a skill as ~/.claude/skills/cf:<name>, not <name>.
  def self.installed_path(part, bin:, home:)
    return File.join(bin, "#{part}.rb") unless part.end_with?('.md')

    File.join(home, '.claude', 'skills', part.delete_prefix('skills/').sub(%r{\A(\w+)/}, 'cf:\1/'))
  end

  private

  def state
    @state ||= CfState.new(host: 'claude', project: @event['cwd'], session_id: @session,
                           root: CfState.root(home: @home), home: @home)
  end

  def iso = @now.utc.iso8601

  # False for a time that cannot be read, so a malformed entry is dropped.
  def within?(time, seconds)
    @now - Time.parse(time) < seconds
  rescue ArgumentError, TypeError
    false
  end

  # Whether the turn left the next step to the user, in its own 0600 file, never
  # in the session record: it may hold a sentence of the conversation.
  def stamp_waiting
    SupervisorWaiting.for(@session, project: @event['cwd'], clock: -> { @now }).stamp(@event)
  rescue StandardError
    nil
  end

  def stamp(pulse)
    pulse['last_activity'] = iso
    # Set once, from the first event's cwd and the git remote (CfProjectIdentity), so
    # a grant is bound to the project the session started in, never a caller flag.
    pulse['project_id'] ||= CfProjectIdentity.for(@event['cwd']).id
    PROCESS_STATE.each { |key| pulse.delete(key) } if SupervisorWaiting.new_process?(@event)
    agents = Array(pulse['open_subagents']).select { |a| a.is_a?(Hash) && within?(a['started_at'], AGENT_TTL_S) }
    id = @event['agent_id'].to_s
    agents = agents.reject { |a| a['id'] == id } if @name == 'SubagentStop' && !internal_agent?
    agents << { 'id' => id, 'started_at' => iso } if @name == 'SubagentStart' && !id.empty? && agents.none? { |a| a['id'] == id }
    pulse['open_subagents'] = agents
    stamp_activity(pulse)
    drop_ended(pulse) if @name == 'Stop'
    stamp_counts(pulse) if %w[Stop SubagentStop].include?(@name)
    stamp_tool(pulse) if @name == 'PostToolUse'
    trigger = engage_trigger(pulse)
    pulse['detected_trigger'] ||= { 'trigger' => trigger, 'at' => iso } if trigger
    # Engaged or not: the supervisor scan covers ordinary sessions too.
    PulseStore.new(@session).write_agents(pulse['agents']) if pulse['agents'].is_a?(Hash)
  end

  # Per-agent liveness for the stall check. An agent start, a tool start and a
  # tool completion all count as activity. Calls in flight are tracked by id, so
  # one finishing does not hide a parallel call that is still running.
  def stamp_activity(pulse)
    agents = pulse['agents'].is_a?(Hash) ? pulse['agents'] : {}
    agents = agents.select { |_, a| a.is_a?(Hash) && within?(a['last_tool_at'], AGENT_TTL_S) }
    id = @event['agent_id'].to_s
    return if @name == 'SubagentStop' && (id.empty? || (internal_agent? && open_ids(pulse).include?(id)))

    id = 'main' if id.empty?
    # An interrupted turn fires no tool or Stop event, so the next prompt
    # drops whatever the main agent had in flight.
    if %w[SubagentStop Stop UserPromptSubmit].include?(@name)
      agents.delete(id)
    elsif @name != 'SessionStart'
      agents[id] = touched(agents[id])
    end
    pulse['agents'] = agents
  end

  # The host's own helper agents stop with an empty type and never start, so
  # their stop says nothing about an agent that did start.
  def internal_agent? = @event['agent_type'] == ''

  def open_ids(pulse) = pulse['open_subagents'].map { |agent| agent['id'] }

  # A denied call has no closing event, so each is forgotten once it is older
  # than a call may take.
  def touched(entry)
    calls = entry && entry['in_flight'].is_a?(Hash) ? entry['in_flight'] : {}
    calls = calls.select { |_, call| call.is_a?(Hash) && within?(call['at'], SupervisorCore::IN_FLIGHT_STALL_S) }
    tool = @event['tool_name']
    call = (@event['tool_use_id'] || tool).to_s
    calls[call] = { 'tool' => tool, 'at' => iso } if @name == 'PreToolUse' && !USER_WAITS.include?(tool)
    calls.delete(call) if CALL_ENDS.include?(@name)
    { 'last_tool_at' => iso, 'in_flight' => calls, 'tool_in_flight' => calls.any?,
      'spawning' => calls.any? { |_, open| SPAWNS.include?(open['tool']) } }
  end

  # An agent that was killed or interrupted has no SubagentStop. The task list
  # of a Stop shows it gone, if the list can be trusted to be whole: a workflow
  # or a teammate may run agents of its own, and a nested agent may be missing,
  # but that one started after its parent.
  def drop_ended(pulse)
    return unless (tasks = @event['background_tasks']).is_a?(Array)

    tasks = tasks.reject { |task| task.is_a?(Hash) && AGENTLESS.include?(task['type']) }
    live = pulse['open_subagents'].select { |agent| tasks.any? { |task| task.is_a?(Hash) && task.values_at('type', 'id') == [ 'subagent', agent['id'] ] } }
    return unless live.size == tasks.size

    oldest = live.map { |agent| Time.parse(agent['started_at']) }.min
    pulse['open_subagents'], ended = pulse['open_subagents'].partition { |agent| live.include?(agent) || (oldest && Time.parse(agent['started_at']) >= oldest) }
    tasks.empty? ? pulse['agents'].clear : ended.each { |agent| pulse['agents'].delete(agent['id']) }
  end

  # Both stop events carry the session's live background work, so this is where
  # a finished Workflow stops counting. The list may still hold the subagent
  # that is stopping. Hosts that send no list leave the record as it was.
  def stamp_counts(pulse)
    pulse['session_crons'] = @event['session_crons'].size if @event['session_crons'].is_a?(Array)
    tasks = @event['background_tasks']
    return unless tasks.is_a?(Array)

    tasks = tasks.reject { |t| t.is_a?(Hash) && t['id'] == @event['agent_id'] } if @name == 'SubagentStop'
    pulse['counts_at'] = iso
    pulse['background_tasks'] = tasks.size
    pulse.delete('workflow_active') unless tasks.any? { |t| t.is_a?(Hash) && t['type'].to_s.include?('workflow') }
  end

  def stamp_tool(pulse)
    input = @event['tool_input'].is_a?(Hash) ? @event['tool_input'] : {}
    pulse['background_at'] = iso if input['run_in_background'] == true
    return unless @event['tool_name'] == 'Workflow'

    # A launch returns at once and the run goes on; only a completed result ends it.
    response = @event['tool_response']
    if response.is_a?(Hash) && response['status'] == 'completed'
      pulse.delete('workflow_active')
    else
      pulse['workflow_active'] = true
    end
    dir = plan_dir(input)
    pulse['plan_path'] = dir if dir
  end

  # Any path ending in a plan file whose directory holds goal.md or plan.md.
  # The plans root is configurable, so no directory name is assumed.
  def plan_dir(input)
    JSON.generate(input).scan(PLAN_FILE).flatten.each do |raw|
      dir = File.expand_path(raw.sub(/\A~/, @home))
      return dir if %w[goal.md plan.md].any? { |name| File.file?(File.join(dir, name)) }
    end
    nil
  end

  def active_work?(pulse)
    Array(pulse['open_subagents']).any? || pulse['workflow_active'] ||
      within?(pulse['background_at'], BACKGROUND_S)
  end

  # Only a recorded detection here; whether it engages is decided by dispatch.
  def engage_trigger(pulse)
    return 'workflow' if pulse['workflow_active']
    return 'agents' if Array(pulse['open_subagents']).size >= 2

    'away' if @away && active_work?(pulse)
  end

  def dispatch(record)
    return unless record['detected_trigger'] && ready?

    store = PulseStore.new(@session)
    unless record['engaged_at']
      store.advance_cursor('engaged_at' => iso)
      record = state.update_pulse { |pulse| pulse['engaged_at'] = iso }
    end
    active = !!active_work?(record)
    store.advance_cursor('active' => active) unless store.cursor['active'] == active
    # A silent event must not consume the arm or due line.
    return unless SPEAKS_ON.include?(@name)

    lines = [ watcher_line(record), (DUE if due?(record, store.cursor)) ].compact
    lines.join("\n") unless lines.empty?
  end

  # Every ready part must be installed; otherwise log the miss and stay silent.
  def ready?
    return false unless @activated

    missing = self.class.missing_parts(bin: @bin, home: @home)
    return true if missing.empty?

    stamped = state.pulse['missing_logged_at']
    unless stamped && @now - Time.parse(stamped) < MISSING_LOG_S
      state.update_pulse { |pulse| pulse['missing_logged_at'] = iso }
      log("pulse not engaged: missing #{missing.join(', ')}")
    end
    false
  end

  def watcher_line(record)
    return if @now - Time.parse(record['engaged_at']) < ARM_GRACE_S
    return unless PulseWatch::Health.new(@session, clock: -> { @now }).check == 'rearm'

    last = record['arm_requested_at']
    return if last && @now - Time.parse(last) < COALESCE_S

    state.update_pulse { |pulse| pulse['arm_requested_at'] = iso }
    format(last ? REARM : ARM, @session)
  end

  def due?(record, cursor)
    last = [ cursor['last_pass_at'], cursor['engaged_at'] ].compact.map { |t| Time.parse(t) }.max
    return false unless last && @now - last >= PulsePrecheck::REVIEW_S
    return false unless record['last_activity'] && Time.parse(record['last_activity']) > last
    return false if record['due_at'] && @now - Time.parse(record['due_at']) < COALESCE_S

    state.update_pulse { |pulse| pulse['due_at'] = iso }
    true
  end

  def log(text)
    file = File.join(@home, '.claude', 'cf', 'logs', 'pulse.log')
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "#{iso} #{text}\n", mode: 'a')
  end
end

# `pulse_stamp.rb off|on --session ID [--project DIR]` is the opt-out; the
# cf:pulse skill calls it. With no subcommand it is the hook.
if __FILE__ == $PROGRAM_NAME
  if %w[off on].include?(ARGV.first)
    off = ARGV.first == 'off'
    opts = ARGV.drop(1).each_slice(2).to_h { |flag, value| [ flag.delete_prefix('--'), value ] }
    abort 'usage: pulse_stamp.rb off|on --session ID [--project DIR]' unless opts['session']
    record = CfState.new(host: 'claude', project: opts['project'] || Dir.pwd, session_id: opts['session'])
                    .update_pulse do |pulse|
      # Activity goes unstamped while off, so old entries would read as stalls.
      pulse.delete('agents')
      off ? pulse['opted_out'] = true : pulse.delete('opted_out')
    end
    abort 'no session record for that id; nothing changed' if record.empty? && off
    PulseStore.new(opts['session']).write_agents({}) unless record.empty?
    SupervisorWaiting.new(opts['session']).clear if off
    puts JSON.generate(pulse: off ? 'off' : 'on')
  else
    event = HookEvent.read
    text = PulseStamp.new(event).call
    puts JSON.generate(hookSpecificOutput: { hookEventName: event['hook_event_name'], additionalContext: text }) if text
  end
end
