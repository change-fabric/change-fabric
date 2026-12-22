# frozen_string_literal: true

require 'digest'
require 'json'
require 'time'

# The shared rules of the session supervisor: backoff schedule, suspend
# counter, stall limits, alert identity and band diff. Pure functions: the
# caller passes the clock and does all reading, writing and locking.
#
# Hashes that are stored as JSON (facts, state, agent and alert entries) use
# string keys. `tick` returns a symbol-keyed envelope.
#
# facts, one snapshot of a session:
#   session           session id, used in alert keys
#   open_subagents    list (or count) of open agents
#   workflow_active   true while a workflow runs
#   background_tasks  count (or list)
#   session_crons     count (or list)
#   pending_events    count (or list) of unconsumed watcher events
#   agents            { id => { last_tool_at, tool_in_flight, spawning } }
#   waiting_on_user   true while SupervisorWaiting may still remind the user
#   errors            [ { kind, subject } ], including kind "unreadable"
#   report            `triage.rb report --json`, or absent when not read
module SupervisorCore
  # An agent entry whose activity time cannot be read. Never "fine".
  class Unreadable < ArgumentError; end

  DELAYS = [ 300, 600, 1200, 2400, 3300 ].freeze
  EMPTY_LIMIT = 3
  STALL_S = 900
  IN_FLIGHT_STALL_S = 2700
  WORK = %w[open_subagents background_tasks session_crons pending_events].freeze
  LINE_ITEMS = 3

  module_function

  def next_delay(step) = DELAYS.fetch(step, DELAYS.last)

  # Nothing to manage. Counts that were never stamped read as zero; facts that
  # could not be read, or that carry an error, are never empty. A wait for the
  # user, or a main agent still in a call, keeps the session armed but is not
  # work, so it leaves the backoff alone.
  def empty?(facts)
    return false unless facts.is_a?(Hash)

    facts = stringify(facts)
    !facts['workflow_active'] && !facts['waiting_on_user'] && !main_in_call?(facts['agents']) && [ *WORK, 'errors' ].all? { |key| count(facts[key]).zero? }
  end

  # One check. Returns { state:, action: :sleep | :alert | :suspend, delay:,
  # line: }. Persist `state` and pass it back. `delay` is nil on :suspend and
  # `line` is nil except on :alert. A problem is spoken once per episode.
  def tick(state, facts, now)
    state = stringify(state || {})
    facts = facts.is_a?(Hash) ? stringify(facts) : { 'errors' => [ { 'kind' => 'unreadable', 'subject' => 'facts' } ] }
    found = problems(facts, now)
    known = state['open'] || {}
    said = found.reject { |p| known.key?(p['key']) && known[p['key']] == p['since'] }.map { |p| p['text'] } +
           band_change(state['bands'], facts['report']).map { |c| "#{clean(c['name'])} #{c['from']} to #{c['to']}" }

    fresh = advance(state, facts, found.to_h { |p| [ p['key'], p['since'] ] })
    return result(fresh, :alert, line: line(said)) unless said.empty?
    return result(fresh.merge('suspended_at' => now.utc.iso8601), :suspend) if fresh['empty'] >= EMPTY_LIMIT

    result(fresh, :sleep)
  end

  # The state for a fresh waiter after a suspend: step 0, no empty checks, with
  # what was already said kept so that re-arming does not repeat it.
  def rearm(state) = stringify(state || {}).slice('open', 'bands')

  # 15 minutes without activity, 45 while a tool call is in flight. An agent
  # that has not used a tool yet is measured from its start.
  def stalled?(agent, now)
    raise Unreadable, 'agent entry is not a hash' unless agent.is_a?(Hash)

    agent = stringify(agent)
    now - time(agent['last_tool_at'] || agent['started_at']) >= (agent['tool_in_flight'] ? IN_FLIGHT_STALL_S : STALL_S)
  end

  # A parent in an Agent call is quiet for as long as its nested agent works. The
  # hooks do not say whose agent is whose, so any other one counts that works, or
  # that stalls without waiting itself: then that one is named, not its parent.
  def waits_on_agent?(id, agents, now)
    return false unless agents[id].is_a?(Hash) && agents[id]['spawning']

    agents.any? { |other, agent| ![ id, 'main' ].include?(other) && accounts_for?(agent, now) }
  end

  # --- alert identity ------------------------------------------------------
  # An alert entry is { first_seen, last_sent, step, acked_at, resolved_at }.

  def alert_key(session, kind, subject) = Digest::SHA256.hexdigest([ session, kind, subject ].join('|'))

  # Call only while the condition holds. No entry, or a resolved one, is a new
  # alert and due at once; an acked one is never due; the rest repeat on the
  # backoff.
  def alert_due?(entry, now)
    return true if entry.nil?

    entry = stringify(entry)
    return true if entry['resolved_at']
    return false if entry['acked_at']

    entry['last_sent'].nil? || now - time(entry['last_sent']) >= next_delay(entry['step'].to_i)
  end

  # The entry after a send. The first send waits step 0 before a repeat.
  def alert_sent(entry, now)
    entry = entry ? stringify(entry) : {}
    entry = {} if entry['resolved_at']
    { 'first_seen' => entry['first_seen'] || now.utc.iso8601, 'last_sent' => now.utc.iso8601,
      'step' => entry['last_sent'] ? later(entry['step']) : 0, 'acked_at' => entry['acked_at'], 'resolved_at' => nil }
  end

  def alert_acked(entry, now) = stamp_once(entry, 'acked_at', now)

  def alert_resolved(entry, now) = stamp_once(entry, 'resolved_at', now)

  # --- bands -----------------------------------------------------------------

  # { group id => { name, band } } from a triage report. A group with an
  # escalated unit is red. One with no units, or with a unit whose state could
  # not be read, has no band, so an outage is not a band change.
  def bands(report)
    units = Array(report['units']).group_by { |unit| unit['group'] }
    Array(report['groups']).each_with_object({}) do |group, out|
      states = Array(units[group['group']]).map { |unit| unit['state'] }
      band = band(group, states)
      out[group['group']] = { 'name' => group['name'], 'band' => band } if band
    end
  end

  # [ { group, name, from, to } ] for every group in both whose band differs.
  # Each argument is a triage report or the map `bands` returns; nil (never
  # seen, or not read this time) changes nothing.
  def band_change(prev, bands)
    before = band_map(prev)
    band_map(bands).filter_map do |id, now|
      from = before.dig(id, 'band')
      next if from.nil? || from == now['band']

      { 'group' => id, 'name' => now['name'], 'from' => from, 'to' => now['band'] }
    end
  end

  # --- internals -------------------------------------------------------------

  def advance(state, facts, open)
    bands = (state['bands'] || {}).merge(band_map(facts['report']))
    digest = Digest::SHA256.hexdigest(JSON.generate([ work(facts), open.sort, bands.transform_values { |b| b['band'] }.sort ]))
    { 'step' => digest == state['digest'] ? later(state['step']) : 0,
      'empty' => empty?(facts) ? state['empty'].to_i + 1 : 0, 'digest' => digest, 'open' => open, 'bands' => bands }
  end

  # What counts as change. Tool activity is left out on purpose: a busy agent
  # would otherwise hold the backoff at its first step.
  def work(facts)
    ids = facts['open_subagents']
    ids = ids.map { |a| a.is_a?(Hash) ? a['id'].to_s : a.to_s }.sort if ids.is_a?(Array)
    [ ids, facts['workflow_active'] ? true : false, *WORK.drop(1).map { |key| count(facts[key]) } ]
  end

  def problems(facts, now)
    session = facts['session']
    agents = facts['agents'] || {}
    stalls = agents.filter_map { |id, agent| agent_problem(session, id.to_s, agent, agents, now) }
    errors = Array(facts['errors']).map do |error|
      error = error.is_a?(Hash) ? stringify(error) : { 'kind' => 'error', 'subject' => error.to_s }
      problem(session, error['kind'], error['subject'], nil, "#{clean(error['kind'])} #{clean(error['subject'])}")
    end
    stalls + errors
  end

  # Never the main agent: a wake cannot reach it in a call, and the call may be
  # a permission prompt. The scanner mails about that one.
  def agent_problem(session, id, agent, agents, now)
    return if !stalled?(agent, now) || id == 'main' || waits_on_agent?(id, agents, now)

    agent = stringify(agent)
    since = agent['last_tool_at'] || agent['started_at']
    problem(session, 'stall', id, since, "stall #{clean(id)} quiet #{((now - time(since)) / 60).floor}m")
  rescue Unreadable
    problem(session, 'unreadable', id, nil, "unreadable agent #{clean(id)}")
  end

  def accounts_for?(agent, now)
    !stalled?(agent, now) || !agent['spawning']
  rescue Unreadable
    false
  end

  def main_in_call?(agents)
    main = agents['main'] if agents.is_a?(Hash)
    main.is_a?(Hash) && main['tool_in_flight'] ? true : false
  end

  def problem(session, kind, subject, since, text)
    { 'key' => alert_key(session, kind, subject), 'since' => since, 'text' => text }
  end

  def band(group, states)
    return 'red' if states.include?('escalated')
    return if states.include?('unknown') || !group['total'].to_i.positive?

    percent = group['done'].to_i * 100 / group['total'].to_i
    return 'red' if percent < 34

    percent < 80 ? 'yellow' : 'green'
  end

  def band_map(value)
    return {} unless value.is_a?(Hash)

    value.key?('groups') ? bands(value) : value
  end

  def line(items)
    more = items.size - LINE_ITEMS
    "[cf] supervisor: #{items.first(LINE_ITEMS).join('; ')}#{" (+#{more} more)" if more.positive?}"
  end

  def result(state, action, line: nil)
    { state: state, action: action, delay: action == :suspend ? nil : next_delay(state['step']), line: line }
  end

  def later(step) = [ step.to_i + 1, DELAYS.size - 1 ].min

  def stamp_once(entry, field, now)
    entry = stringify(entry)
    entry[field] ? entry : entry.merge(field => now.utc.iso8601)
  end

  def count(value) = value.is_a?(Array) || value.is_a?(Hash) ? value.size : value.to_i

  def clean(text) = text.to_s.gsub(/[[:space:][:cntrl:]]+/, ' ').strip[0, 60]

  def stringify(hash) = hash.transform_keys(&:to_s)

  def time(value)
    value.is_a?(Time) ? value : Time.parse(value)
  rescue ArgumentError, TypeError
    raise Unreadable, 'activity time is missing or not a time'
  end

  private_class_method :advance, :work, :problems, :agent_problem, :accounts_for?, :main_in_call?, :problem, :band, :band_map, :line, :result,
                       :later, :stamp_once, :count, :clean, :stringify, :time
end
