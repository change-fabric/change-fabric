#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require_relative 'hook_event'
require_relative 'change_autopilot'
require_relative 'guarded_command'

# PreToolUse hook: denies a Bash command that stands up a project service as a
# host or system-level daemon. That means Homebrew or a bare daemon binary, the
# action the cf:docker doctrine forbids. The doctrine ships as a file-gated skill, so it
# only surfaced when a Dockerfile/compose/Brewfile was edited; the violation that
# prompted this (a Homebrew Caddy running where a Docker Caddy already won) was a
# `brew` command in a session that touched none of those files, so no skill fired.
# A guard keyed on the COMMAND, not the files, closes that gap: it intercepts at
# the one moment the doctrine is actually broken, regardless of what is open.
#
# Like the other guards here this is a loud guardrail, not a sandbox. It matches
# only the known service daemons (the same set the skill's CI grep names), so
# `brew install jq` or `brew services list` pass untouched, and it is bypassable
# (CF_ALLOW_HOSTDAEMON=1) for the rare genuinely-not-project-work case.
class DockerDoctrineGuard
  EVENT = 'PreToolUse'

  # Service names whose host daemon belongs in a container instead. Kept in sync
  # with the brew-services grep in skills/docker/SKILL.md; that doc is the rubric,
  # this is its enforcement at the point of action.
  SERVICES = %w[
    postgres postgresql redis mysql mariadb mongo mongodb
    caddy nginx httpd apache apache2 rabbitmq memcached elasticsearch
  ].freeze

  # A command RUNS a service daemon (not merely mentions one) only when the
  # program sits at a command position: the start of the line or just after a
  # shell separator, optionally behind sudo. Anchoring keeps the guard off mere
  # mentions (a commit message, `grep redis-server`, a `docker run caddy:2`
  # argument) and on real invocations. Group 1 is the offending command for the
  # deny reason.
  ANCHOR = '(?:\A|[\n;&|])[^\S\n]*(?:sudo\s+)?'

  # Each pattern is a way to run a project service as a host daemon: `brew
  # install`/`services` for a named service; a bare server binary; `caddy
  # run`/`start`. Stopping at &|; keeps the brew match inside one command so a
  # downstream `| grep caddy` does not pull a service name into the match.
  PATTERNS = [
    /#{ANCHOR}(brew\s+(?:install|services)\b[^&|;]*\b(?:#{Regexp.union(SERVICES).source})\b)/i,
    /#{ANCHOR}((?:initdb|pg_ctl|redis-server|mysqld|mongod|memcached)\b)/,
    /#{ANCHOR}(caddy\s+(?:run|start)\b)/i
  ].freeze

  # A launchd or systemd user unit is a host daemon when it keeps a service
  # running. A one-shot scheduler entry (a timer or calendar job that starts,
  # runs and exits, like the triage tick) is not. So the scheduler commands are
  # denied only when they name a project service or the command text declares a
  # long-running unit (KeepAlive, Restart=always or on-failure, a RunAtLoad
  # that is true). A plist given to `launchctl load` or `bootstrap` is read too,
  # and must be exactly a scheduled job: see refused_load.
  SCHEDULER = /#{ANCHOR}((?:(?:[^\s;&|]*\/)?launchctl|systemctl\s+--user)\s+(?:load|bootstrap|submit|enable|start|restart|kickstart)\b[^&|;]*)/i
  LONG_RUNNING = /KeepAlive|Restart\s*=\s*(?:always|on-failure|on-success|on-abnormal|on-abort|on-watchdog)|<key>RunAtLoad<\/key>\s*<true\s*\/>/i
  SERVICE_NAME = /\b(?:#{Regexp.union(SERVICES).source})\b/i

  # Every key an allowed plist may have, with at least one schedule. KeepAlive
  # and the other launch triggers are absent, so any of them denies the plist;
  # RunAtLoad may only be false.
  SCHEDULES = { 'StartInterval' => %w[integer], 'StartCalendarInterval' => %w[dict array] }.freeze
  JOB_KEYS = %w[Label ProgramArguments EnvironmentVariables StandardErrorPath StandardOutPath ExitTimeOut RunAtLoad
                WorkingDirectory ProcessType Nice LowPriorityIO LowPriorityBackgroundIO Umask].freeze
  SERVER = /\A(?:#{Regexp.union(SERVICES).source}|postmaster|pg_ctl|initdb|redis-server|mysqld(?:_safe)?|mariadbd|mongod|rabbitmq-server|uvicorn|gunicorn|puma|http-server)(?:@[\d.]+)?\z/i
  SERVER_MODULE = /\s-m\s*(?:http\.server|SimpleHTTPServer|uvicorn|gunicorn)\b|\Aphp\S*\s(?:.*\s)?-S\b|\s-run\b.*\bhttpd\b/

  # Words that may stand before the program a command really runs.
  WRAPPERS = %w[sudo env command exec nohup nice time caffeinate xargs then do else if while until !].freeze
  VALUE_FLAGS = %w[-u -g -C -P].freeze
  SHELLS = %w[sh bash zsh dash ksh].freeze
  # Programs that leave plists alone, so one already on disk can still be read.
  READERS = (%w[launchctl ls cat test echo printf sleep id true : mkdir grep head tail set export for fi done] + [ '[', '[[' ]).freeze
  HEREDOC = /(?<!<)<<(?!<)-?[ \t]*(?:(['"])(\w+)\1|(\\)?(\w+))/
  LOADS = %w[load bootstrap submit].freeze
  LOAD = /launchctl['"]?\s+['"]?(?:#{LOADS.join('|')})\b/
  # Past this a load is denied unread, so the hook stays fast.
  MAX_CHARS = 200_000
  MAX_DEPTH = 2

  # The offending command in `cmd`, or nil. Public so cf:change can refuse a
  # boot step or command lane entry that would start a host daemon, at config
  # load, with the same pattern list this hook enforces at the Bash tool.
  def self.match(cmd, cwd: Dir.pwd)
    cmd = cmd.to_s.scrub
    PATTERNS.filter_map { |pattern| cmd.match(pattern)&.captures&.first }.first&.strip || scheduler_daemon(cmd) || refused_load(cmd, cwd)
  end

  # The first scheduler command that stands up a long-running unit or a named
  # project service, nil when every one is a one-shot scheduler entry.
  def self.scheduler_daemon(cmd)
    cmd.scan(SCHEDULER).flatten.map(&:strip).find do |found|
      found.match?(SERVICE_NAME) || cmd.match?(LONG_RUNNING)
    end
  end

  # The first `launchctl load` or `bootstrap` that names no plist, or one that is
  # not a scheduled job or cannot be read, and any `submit`, which has none. A
  # file on disk counts only while every command before it is a reader; a plist
  # this command wrote itself with a cat or tee heredoc is judged by that text.
  # What cannot be checked is refused. `written` and `untouched` carry into the
  # string of a `sh -c` or eval.
  def self.refused_load(cmd, cwd, written = {}, untouched: true, depth: 0)
    cmd = cmd.gsub(/(launchctl['"]?[ \t]*)(?:\\\n[ \t]*)+/, '\1 ')
    return unless cmd.match?(LOAD)
    return 'launchctl load in a command too long to check' if cmd.length > MAX_CHARS || depth > MAX_DEPTH

    text, bodies = heredocs(cmd)
    GuardedCommand.segments(GuardedCommand.raw_tokens(text.gsub(/\$\([^()]*\)|`[^`]*`/, '$_'))).each do |segment|
      words = program(segment)
      exec = words.index { |word| word.match?(/\A-(?:exec|ok)/) } if words.first == 'find'
      words = program(words.drop(exec + 1)) if exec
      name = File.basename(words.first.to_s)
      if name == 'launchctl' && LOADS.include?(words[1])
        paths = plist_paths(words).map { |path| resolve(path, cwd) }
        return words.join(' ') unless words[1] != 'submit' && paths.any? &&
                                      paths.all? { |path| path && scheduled_job?(written[path] || (untouched && read_plist(path)) || '') }
      elsif (script = shell_string(name, words))
        found = refused_load(script, cwd, written, untouched: untouched, depth: depth + 1)
        return found if found

        untouched = false
        written.clear
      elsif %w[cd pushd popd].include?(name)
        cwd = nil
      elsif (path = heredoc_target(words, cwd))
        written[path] = bodies[words.join(' ')[/<<(\d+)/, 1].to_i]
      elsif !reader?(words)
        untouched = false
        written.clear
      end
    end
    nil
  rescue StandardError
    'launchctl load'
  end

  # `cmd` with each closed heredoc's text moved to a list, `<<0` standing for the
  # first. One fed to a shell stays, as the commands it is.
  def self.heredocs(cmd)
    lines = cmd.lines(chomp: true)
    ends = lines.each_index.group_by { |i| lines[i].strip }
    bodies = []
    text = []
    dropped = nil
    i = 0
    while i < lines.size
      line = lines[i]
      mark = line.match(HEREDOC)
      close = mark && ends[mark[2] || mark[4]]&.bsearch { |at| at > i }
      if close && fed_to_shell?(mark.pre_match, mark.post_match)
        text << mark.pre_match.sub(/[^;&|]*\z/, '') + mark.post_match.sub(%r{\|\s*(?:\S*/)?(?:#{SHELLS.join('|')})\b[^;&|]*}, '')
        dropped = close
      elsif close
        body = lines[(i + 1)...close].join("\n")
        bodies << (mark[1] || mark[3] || !body.match?(/[$`]/) ? body : '')
        text << "#{mark.pre_match} <<#{bodies.size - 1} #{mark.post_match}"
        i = close
      elsif i != dropped
        text << line
      end
      i += 1
    end
    [ text.join("\n"), bodies ]
  end

  def self.fed_to_shell?(before, after)
    [ before[/[^;&|]*\z/], *after.split('|').drop(1) ].any? { |part| SHELLS.include?(File.basename(program(part.split).first.to_s)) }
  end

  # The commands a `sh -c` or eval runs, or nil.
  def self.shell_string(name, words)
    return words.drop(1).join(' ') if name == 'eval'
    return unless SHELLS.include?(name) && (flag = words.index { |word| word.match?(/\A-[a-z]*c\z/) })

    words[flag + 1].to_s
  end

  # `words` from the program it runs on: no wrappers, their flags or assignments.
  def self.program(words)
    words = words.dup
    words[0] = words[0].to_s.sub(/\A[({]+/, '')
    wrapped = false
    while (word = words.first)
      wrapper = WRAPPERS.include?(File.basename(word))
      break unless wrapper || word.empty? || word.match?(/\A\w+=/) || (wrapped && word.match?(/\A(?:-|\d+\z)/))

      wrapped ||= wrapper
      words.shift(VALUE_FLAGS.include?(word) ? 2 : 1)
    end
    words
  end

  # launchctl's arguments up to a redirect, without flags or bootstrap's domain.
  def self.plist_paths(words)
    args = words.drop(2).take_while { |word| !word.match?(/\A\d*[<>]/) }
    args = args.each_with_index.reject { |word, i| word.start_with?('-') || (i.positive? && %w[-S -D].include?(args[i - 1])) }.map(&:first)
    words[1] == 'bootstrap' ? args.drop(1) : args
  end

  # The absolute path, or nil when only the shell could say what it is.
  def self.resolve(path, cwd)
    path = path.sub(/\A\$(?:HOME\b|\{HOME\})/, '~')
    return if path.match?(/[$*?\[\]{}]/) || (cwd.nil? && !path.match?(%r{\A[/~]}))

    File.expand_path(path, cwd || '/')
  rescue ArgumentError # no such ~user, or a null byte
    nil
  end

  def self.heredoc_target(words, cwd)
    return unless %w[cat tee].include?(words.first) && words.any?(/\A<<\d+\z/)

    path = words.first == 'tee' ? words[1] : words.join(' ')[/(?<!>)>\s*([^\s>]+)/, 1]
    resolve(path, cwd) if path && !path.start_with?('-')
  end

  def self.reader?(words)
    return true if words.empty?
    return false if words.join(' ').gsub(%r{\d*&?>+\s*(?:&\d|/dev/null)}, '').include?('>')

    READERS.include?(File.basename(words.first)) || (words.first == 'plutil' && %w[-lint -p].include?(words[1]))
  end

  def self.read_plist(path)
    return unless File.file?(path)
    return File.read(path) unless File.binread(path, 6) == 'bplist'

    require 'open3'
    out, status = Open3.capture2('plutil', '-convert', 'xml1', '-o', '-', '--', path, err: File::NULL)
    out if status.success?
  rescue SystemCallError
    nil
  end

  # A launchd job that starts only on a schedule, runs and exits, and that runs
  # no known server. Anything that does not parse is not one.
  def self.scheduled_job?(text)
    require 'rexml/document' # only here: this hook runs on every Bash call
    items = REXML::Document.new(text).root.elements['dict'].elements.to_a
    pairs = items.each_slice(2).to_h { |key, value| [ key.text, value ] }
    program = pairs.fetch('ProgramArguments').elements.to_a('string').map { |arg| arg.text.to_s }
    env = pairs['EnvironmentVariables']&.elements.to_a.each_slice(2).to_h { |key, value| [ key.text, value.text.to_s ] }
    schedules, rest = pairs.partition { |key, _| SCHEDULES.key?(key) }.map(&:to_h)
    return false if schedules.empty? || (rest.keys - JOB_KEYS).any? || program.empty? || pairs.size * 2 != items.size

    schedules.all? { |key, value| SCHEDULES[key].include?(value.name) } && [ nil, 'false' ].include?(rest['RunAtLoad']&.name) &&
      !server?(program, env)
  rescue StandardError, LoadError
    false
  end

  # True when `words` run a server, directly or in a `sh -c` string. A program
  # named by a variable the plist does not set could be one.
  def self.server?(words, env)
    words = program(words)
    name = File.basename(words.first.to_s)
    line = [ name, *words.drop(1) ].join(' ')
    return true if name.match?(SERVER) || name.include?('$') || line.match?(SERVER_MODULE) || PATTERNS.any? { |pattern| line.match?(pattern) }
    return false unless SHELLS.include?(name)

    script = shell_string(name, words)
    return server?(words.drop(1).drop_while { |word| word.start_with?('-') }, env) unless script

    script = script.gsub(/\$(?:(\w+)|\{(\w+)\})/) { |found| env.fetch($1 || $2, found) }
    GuardedCommand.segments(GuardedCommand.raw_tokens(script.gsub(/\$\(|[()`]/, ';'))).any? { |segment| server?(segment, env) }
  end

  def initialize(event) = @event = event

  def emit(io = $stdout)
    return if ENV['CF_ALLOW_HOSTDAEMON'] == '1'
    return unless @event['tool_name'] == 'Bash'

    offender = offending_snippet(command)
    return unless offender
    # An autopilot naming host_daemon acts like CF_ALLOW_HOSTDAEMON=1.
    return if autopilot_waives?(offender)

    io.puts(JSON.generate(deny(offender)))
  rescue StandardError
    nil
  end

  private

  def command
    input = @event['tool_input']
    input.is_a?(Hash) ? input['command'].to_s : ''
  end

  def autopilot_waives?(offender)
    !ChangeAutopilot.waive!('host_daemon', guard: 'docker_doctrine_guard', detail: offender, command: command, session: @event['session_id']).nil?
  end

  # The offending command (capture group 1, without the leading separator) of the
  # first matching pattern, so the deny reason names exactly what to containerize.
  def offending_snippet(cmd) = self.class.match(cmd, cwd: @event['cwd'] || Dir.pwd)

  def deny(offender)
    launchd = 'A launchd job must be a readable plist, named by a plain path, that only starts on a schedule. ' if offender.include?('launchctl')
    {
      hookSpecificOutput: {
        hookEventName: EVENT,
        permissionDecision: 'deny',
        permissionDecisionReason:
          "[cf:docker] '#{offender.strip}' runs a project service as a host or system daemon. " \
          'Run it in a dedicated Docker container (a Compose service or docker run), not Homebrew or a host daemon. ' \
          "#{launchd}" \
          'Set CF_ALLOW_HOSTDAEMON=1 only if this is genuinely not project work.'
      }
    }
  end
end

if __FILE__ == $PROGRAM_NAME
  event = HookEvent.read
  HookEvent.instrument('docker_doctrine_guard', event) { DockerDoctrineGuard.new(event).emit }
end
