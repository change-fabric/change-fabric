# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'shellwords'

# Modify only our exact command entries; never replace another hook definition.
class NativeHookInstall
  EVENTS = %w[SessionStart UserPromptSubmit PreToolUse PostToolUse SubagentStart Stop].freeze
  # Pulse stamps run for claude only in v1, as their own command beside the
  # adapter (never routed through cf_host_hook.rb, which is a carve-out path).
  PULSE_EVENTS = %w[SessionStart PreToolUse PermissionRequest PostToolUse PostToolUseFailure UserPromptSubmit
                    SubagentStart SubagentStop Stop].freeze
  # The hook-armed waiter, claude only: `asyncRewake` lets it outlive the event
  # and wake the session with exit 2. The timeout must be set, since an unset one
  # is 600 s, and must stay above SupervisorWait::LIFETIME_S.
  WAITER_EVENTS = { 'SessionStart' => nil, 'UserPromptSubmit' => nil, 'SubagentStart' => nil,
                    'PostToolUse' => 'Agent|Task|Workflow', 'Stop' => nil }.freeze
  WAITER_TIMEOUT_S = 86_400
  COPILOT = { 'SessionStart' => 'sessionStart', 'UserPromptSubmit' => 'userPromptSubmitted',
              'PreToolUse' => 'preToolUse', 'PostToolUse' => 'postToolUse',
              'SubagentStart' => 'subagentStart', 'Stop' => 'agentStop' }.freeze

  def initialize(path:, host:, ruby:, bin:, backup: true)
    @path, @host, @ruby, @bin = path, host, ruby, bin
    @backup = backup
  end

  def wire
    data = File.file?(@path) ? JSON.parse(File.read(@path)) : {}
    raise ArgumentError, "invalid hook config: #{@path}" unless data.is_a?(Hash)

    hooks = data['hooks'] ||= {}
    raise ArgumentError, "invalid hooks in #{@path}" unless hooks.is_a?(Hash)

    EVENTS.each do |event|
      next if @host == 'claude' && event == 'Stop'

      key = @host == 'copilot' ? COPILOT.fetch(event) : event
      entries = hooks[key] ||= []
      raise ArgumentError, "invalid #{key} hooks" unless entries.is_a?(Array)

      command = Shellwords.join([ @ruby, File.join(@bin, 'cf_host_hook.rb'), @host, event ])
      if @host == 'copilot'
        entries.reject! { |entry| entry.is_a?(Hash) && managed_command?(entry['bash']) }
        entries << { 'type' => 'command', 'bash' => command, 'timeoutSec' => 5 }
      else
        entries.each do |group|
          next unless group.is_a?(Hash) && group['hooks'].is_a?(Array)

          group['hooks'].reject! { |hook| hook.is_a?(Hash) && managed_command?(hook['command']) }
        end
        entries.reject! { |group| group.is_a?(Hash) && group['hooks'] == [] }
        entries << { 'hooks' => [ { 'type' => 'command', 'command' => command, 'timeout' => 5 } ] }
      end
    end
    wire_pulse(hooks) if @host == 'claude'
    data['version'] = 1 if @host == 'copilot'
    FileUtils.mkdir_p(File.dirname(@path))
    FileUtils.cp(@path, "#{@path}.bak") if @backup && File.file?(@path)
    File.write("#{@path}.tmp", "#{JSON.pretty_generate(data)}\n")
    File.rename("#{@path}.tmp", @path)
  end

  def unwire
    return unless File.file?(@path)

    data = JSON.parse(File.read(@path))
    data.fetch('hooks', {}).each_value do |entries|
      next unless entries.is_a?(Array)

      if @host == 'copilot'
        entries.reject! { |entry| entry.is_a?(Hash) && managed_command?(entry['bash']) }
      else
        entries.each do |group|
          next unless group.is_a?(Hash) && group['hooks'].is_a?(Array)

          group['hooks'].reject! { |hook| hook.is_a?(Hash) && managed_command?(hook['command']) }
        end
        entries.reject! { |group| group.is_a?(Hash) && group['hooks'] == [] }
      end
    end
    # An existing .bak is the user's pre-install copy; never overwrite it.
    FileUtils.cp(@path, "#{@path}.bak") unless File.exist?("#{@path}.bak")
    File.write("#{@path}.tmp", JSON.pretty_generate(data) + "\n")
    File.rename("#{@path}.tmp", @path)
  end

  private

  def wire_pulse(hooks)
    stamp = { 'type' => 'command', 'command' => pulse_command('pulse_stamp.rb'), 'timeout' => 5 }
    waiter = { 'type' => 'command', 'command' => pulse_command('supervisor_wait.rb'), 'timeout' => WAITER_TIMEOUT_S, 'asyncRewake' => true }
    (PULSE_EVENTS | WAITER_EVENTS.keys).each do |event|
      entries = hooks[event] ||= []
      raise ArgumentError, "invalid #{event} hooks" unless entries.is_a?(Array)

      entries.each do |group|
        next unless group.is_a?(Hash) && group['hooks'].is_a?(Array)

        group['hooks'].reject! { |hook| hook.is_a?(Hash) && pulse_command?(hook['command']) }
      end
      entries.reject! { |group| group.is_a?(Hash) && group['hooks'] == [] }
      entries << { 'hooks' => [ stamp ] } if PULSE_EVENTS.include?(event)
      entries << { 'matcher' => WAITER_EVENTS[event], 'hooks' => [ waiter ] }.compact if WAITER_EVENTS.key?(event)
    end
  end

  def pulse_command(script) = Shellwords.join([ @ruby, File.join(@bin, script) ])

  def pulse_command?(command)
    @host == 'claude' && %w[pulse_stamp.rb supervisor_wait.rb].any? { |script| Shellwords.split(command.to_s)[1] == File.join(@bin, script) }
  rescue ArgumentError
    false
  end

  def managed_command?(command)
    words = Shellwords.split(command.to_s)
    return true if pulse_command?(command)

    words[1] == File.join(@bin, 'cf_host_hook.rb') && words[2] == @host
  rescue ArgumentError
    false
  end
end
