# frozen_string_literal: true

require 'json'
require 'time'
require_relative 'pulse_store'
require_relative 'supervisor_core'

# Reads the bounded tail of one agent's transcript to confirm a suspected
# stall. The transcript is an internal format, so anything unexpected raises
# Unreadable: the caller then says "cannot confirm", never "fine".
#
# A subagent writes <project>/<session>/subagents/**/agent-<id>.jsonl; the main
# agent writes <project>/<session>.jsonl.
class SupervisorTranscript
  class Unreadable < StandardError; end
  class InputTooLarge < StandardError; end

  TAIL_BYTES = 256 * 1024
  # About the largest turn seen; what lies further back is missed.
  TALK_BYTES = 2 * 1024 * 1024
  EXCERPT_ENTRIES = 8
  EXCERPT_BYTES = 8 * 1024
  AGENT_ID = /\A[\w-]+\z/
  # Esc fires no hook; Claude Code writes one of these as the last message.
  INTERRUPTED = [ '[Request interrupted by user]', '[Request interrupted by user for tool use]' ].freeze

  def initialize(session:, agent_id:, root: File.join(Dir.home, '.claude', 'projects'))
    @session = session.to_s
    @agent_id = agent_id.to_s
    @root = root
  end

  # What was said in the main conversation after `time`, oldest first: rows of
  # [time, :agent or :user, text]. The Stop hook gets the last message only, not
  # what the agent wrote before a tool call. Rows of other senders (another
  # session, a finished task) and rows that make no sense are left out.
  def talk_since(time)
    tail(TALK_BYTES).filter_map do |line|
      next unless line.include?('"assistant"') || line.include?('"human"')

      at, who, text = spoken(JSON.parse(line))
      [ at, who, text ] if who && at > time && !text.strip.empty?
    rescue JSON::ParserError, ArgumentError, TypeError, NoMethodError
      next
    end
  end

  # When the agent last wrote a message.
  def last_activity_at
    messages.map { |entry| Time.iso8601(entry['timestamp']) }.max || raise(Unreadable, 'no messages in tail')
  rescue ArgumentError, TypeError
    raise Unreadable, 'bad timestamp'
  end

  # Whether the user stopped the agent and nothing was written since.
  def interrupted?
    last = messages.last or return false
    content = last.dig('message', 'content')
    texts = content.is_a?(Array) ? content.grep(Hash).map { |block| block['text'] } : [ content ]
    last['type'] == 'user' && texts.any? { |text| INTERRUPTED.include?(text) }
  rescue Unreadable, TypeError
    false
  end

  # Whether a stall of `agent` (its stamp hook entry) is real: [verdict, last
  # activity], where the verdict is `confirmed`, `active` or `cannot confirm`.
  # It is the same stall rule on the transcript's clock. "Wrote anything after
  # last_tool_at" would not do: the last tool result is itself written a moment
  # after the hook stamps, so every stall would read as active.
  def confirm(agent, now)
    stamped = Time.parse(agent['last_tool_at'] || agent['started_at'])
    latest = [ last_activity_at, stamped ].max
    still = SupervisorCore.stalled?(agent.merge('last_tool_at' => latest.utc.iso8601), now)
    [ still ? 'confirmed' : 'active', latest ]
  rescue Unreadable
    [ 'cannot confirm', stamped ]
  end

  # [agents, unconfirmed ids]: the stamp hook's entries, with one that looks
  # stalled but still writes its transcript moved up to its last message. Only
  # an entry over its limit costs a read, and the main agent never does: only
  # the scanner reports that one.
  def self.refresh(session, agents, now)
    unconfirmed = []
    fresh = agents.to_h do |id, agent|
      next [ id, agent ] if id == 'main' || !SupervisorCore.stalled?(agent, now)

      verdict, latest = new(session: session, agent_id: id).confirm(agent, now)
      unconfirmed << id if verdict == 'cannot confirm'
      [ id, verdict == 'active' ? agent.merge('last_tool_at' => latest.utc.iso8601) : agent ]
    rescue SupervisorCore::Unreadable
      [ id, agent ] # the caller's own rule reports it
    end
    [ fresh, unconfirmed ]
  end

  # The only method that returns transcript text, and only the judge may use
  # it. Tool output, tool input and thinking are dropped; over the byte bound
  # raises instead of cutting.
  def excerpt(entries: EXCERPT_ENTRIES, max_bytes: EXCERPT_BYTES)
    text = messages.filter_map { |entry| render(entry) }.last(entries).join("\n")
    raise Unreadable, 'no text in tail' if text.empty?
    raise InputTooLarge, "excerpt is #{text.bytesize} bytes, over #{max_bytes}" if text.bytesize > max_bytes

    text
  end

  private

  def messages
    lines = tail
    rows = lines.each_with_index.filter_map do |line, index|
      JSON.parse(line)
    rescue JSON::ParserError
      # The last line may still be being written.
      raise Unreadable, 'malformed line' unless index == lines.size - 1
    end
    raise Unreadable, 'unknown shape' unless rows.all?(Hash)

    rows.select { |row| %w[user assistant].include?(row['type']) }
  end

  def spoken(row)
    return if row['isSidechain']

    queued = row['attachment'] if row.dig('attachment', 'type') == 'queued_command'
    who = :agent if row['type'] == 'assistant'
    who = :user if (queued || row).dig('origin', 'kind') == 'human'
    content = queued ? queued['prompt'] : row.dig('message', 'content')
    content = content.grep(Hash).select { |block| block['type'] == 'text' }.map { |block| block['text'] }.join("\n") if content.is_a?(Array)
    [ Time.iso8601(row['timestamp']), who, content.to_s ] if who
  end

  def tail(bytes = TAIL_BYTES)
    File.open(path, 'rb') do |file|
      start = [ file.size - bytes, 0 ].max
      file.seek(start)
      text = (file.read(bytes) || +'').force_encoding('UTF-8').scrub
      lines = text.lines
      start.zero? ? lines : lines.drop(1)
    end
  rescue SystemCallError => e
    raise Unreadable, e.class.name
  end

  def path
    raise Unreadable, 'bad id' unless @session.match?(Pulse::SESSION_ID) && @agent_id.match?(AGENT_ID)

    pattern = @agent_id == 'main' ? "*/#{@session}.jsonl" : "*/#{@session}/subagents/**/agent-#{@agent_id}.jsonl"
    Dir.glob(pattern, base: @root).map { |found| File.join(@root, found) }.max_by { |found| File.mtime(found) } ||
      raise(Unreadable, 'no transcript')
  end

  def render(entry)
    content = entry.dig('message', 'content')
    text = content.is_a?(Array) ? content.filter_map { |block| block_text(block) }.join("\n") : content.to_s
    "#{entry['type']}: #{text}" unless text.strip.empty?
  end

  def block_text(block)
    return unless block.is_a?(Hash)

    case block['type']
    when 'text' then block['text']
    when 'tool_use' then "[tool call: #{block['name']}]"
    end
  end
end
