#!/usr/bin/env ruby
# frozen_string_literal: true

require 'cgi'
require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'time'
require_relative 'cf_ruby_path'
require_relative 'supervisor_alerts'
require_relative 'supervisor_notify'

# Installs the supervisor scan as a launchd job, only when a person asks:
#   supervisor_launchd.rb install | uninstall | status [--setup [--profile NAME]]
#
# The job starts every 5 minutes, runs once and exits. It has no KeepAlive and
# no RunAtLoad, so it is a scheduled job, not a host daemon. macOS only: any
# other host gets one line and exit 3.
class SupervisorLaunchd
  LABEL = 'org.changefabric.supervisor'
  INTERVAL_S = 300
  # launchd's own PATH has no Homebrew or /usr/local, where the AWS CLI lives.
  JOB_PATH = '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin'
  USAGE = 'usage: supervisor_launchd.rb install | uninstall | status [--setup [--profile NAME]]'

  STALE_S = 900
  OTHER_HOST = 3
  MACOS_ONLY = 'the scheduled scanner is macOS only for now; nothing was changed, and the session waiter still works'

  def initialize(home: Dir.home, ruby: nil, runner: nil, publisher: nil, uid: Process.uid, # rubocop:disable Metrics/ParameterLists
                 platform: RbConfig::CONFIG['host_os'], clock: -> { Time.now })
    @home = home
    @ruby = ruby
    @runner = runner || ->(*argv) { Open3.capture2e(*argv).last.success? }
    @publisher = publisher
    @domain = "gui/#{uid}"
    @macos = platform.include?('darwin')
    @clock = clock
  end

  def plist_path = File.join(@home, 'Library', 'LaunchAgents', "#{LABEL}.plist")
  def script = File.join(@home, '.claude', 'cf', 'bin', 'supervisor_scan.rb')

  def plist
    log = File.join(@home, '.claude', 'cf', 'supervisor', 'launchd.log')
    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
        <key>Label</key>
        <string>#{LABEL}</string>
        <key>ProgramArguments</key>
        <array>
          <string>#{CGI.escapeHTML(@ruby || CfRubyPath.current)}</string>
          <string>#{CGI.escapeHTML(script)}</string>
        </array>
        <key>StartInterval</key>
        <integer>#{INTERVAL_S}</integer>
        <key>EnvironmentVariables</key>
        <dict>
          <key>LANG</key>
          <string>en_US.UTF-8</string>
          <key>PATH</key>
          <string>#{JOB_PATH}</string>
        </dict>
        <key>StandardErrorPath</key>
        <string>#{CGI.escapeHTML(log)}</string>
      </dict>
      </plist>
    XML
  end

  def install(out)
    unless File.file?(script)
      out.puts "not installed: #{script} is missing; run install.rb first"
      return 1
    end
    text = plist
    FileUtils.mkdir_p([ File.dirname(plist_path), File.join(@home, '.claude', 'cf', 'supervisor') ])
    File.write(plist_path, text)
    @runner.call('launchctl', 'bootout', "#{@domain}/#{LABEL}")
    return report(out, 0, "installed: #{LABEL} runs every #{INTERVAL_S / 60} minutes") if @runner.call('launchctl', 'bootstrap', @domain, plist_path)

    FileUtils.rm_f(plist_path)
    report(out, 1, 'not installed: launchctl bootstrap failed')
  end

  def uninstall(out)
    @runner.call('launchctl', 'bootout', "#{@domain}/#{LABEL}") if loaded?
    return report(out, 1, "not uninstalled: launchctl still lists #{LABEL}") if loaded?

    FileUtils.rm_f(plist_path)
    report(out, 0, "uninstalled: #{LABEL}")
  end

  # installed, not installed, or an orphan: one half of the job without the other.
  def state
    file = File.file?(plist_path)
    return loaded? ? 'orphaned (loaded, plist missing)' : 'not installed' unless file
    return 'orphaned (scan script missing)' unless File.file?(script)

    loaded? ? 'installed' : 'orphaned (plist present, not loaded)'
  end

  # The job, then what the scan log and the alert store say of its last runs.
  def status(out)
    found = state
    out.puts "job: #{found}"
    problems = [ ("job #{found}" unless found == 'installed'), scans(out), email(out) ].compact
    report(out, problems.empty? ? 0 : 1, problems.empty? ? 'healthy' : "unhealthy: #{problems.join('; ')}")
  end

  # Over SSH `security` searches only the System keychain, so a good key looks missing.
  KEY_PROBLEM = 'not readable from here, or not ACCESS_KEY_ID:SECRET_ACCESS_KEY. It is read from the login keychain, which SSH and ' \
                'background sessions cannot search: check again in Terminal on the Mac itself'

  # Every check runs, so one report names every missing piece.
  def setup(out, profile: nil)
    publisher = @publisher || SupervisorNotify.publisher(path: JOB_PATH)
    subscription = publisher.subscription_state(profile: profile)
    config = publisher.config_problem
    checks = {
      'launchd job' => (state unless state == 'installed'),
      'SNS config' => (config && "#{config} in #{SupervisorNotify.config_path}"),
      'Keychain key' => (KEY_PROBLEM unless publisher.credentials?),
      'aws CLI' => ("not on the job's PATH (#{JOB_PATH})" unless publisher.cli?),
      'SNS subscription' => (subscription unless subscription == 'confirmed')
    }
    checks.each { |name, problem| out.puts "#{problem ? 'MISSING' : 'ok'} #{name}#{": #{problem}" if problem}" }
    missing = checks.compact.keys
    report(out, missing.empty? ? 0 : 1, missing.empty? ? 'setup complete' : "setup incomplete: #{missing.join(', ')}")
  end

  def run(argv, out: $stdout)
    case argv
    in [ 'install' | 'uninstall' | 'status' ] | [ 'status', '--setup' ] | [ 'status', '--setup', '--profile', String ] unless @macos
      report(out, OTHER_HOST, MACOS_ONLY)
    in [ 'install' ] then install(out)
    in [ 'uninstall' ] then uninstall(out)
    in [ 'status' ] then status(out)
    in [ 'status', '--setup' ] then setup(out)
    in [ 'status', '--setup', '--profile', String => profile ] then setup(out, profile: profile)
    else report(out, 2, USAGE)
    end
  end

  private

  # Prints the last scan of each kind; returns the problem, if there is one.
  def scans(out)
    good, bad = scan_rows.partition { |row| row['ok'] }.map(&:last)
    age = good && @clock.call - Time.parse(good['at'])
    out.puts "last successful scan: #{good ? "#{good['at']} (#{(age / 60).floor} minutes ago)" : 'never'}"
    goals(out, good, age) if good
    out.puts "last failed scan: #{bad ? "#{bad['at']} (#{bad['error'] || 'sessions not listed'})" : 'none'}"
    # abs: a time in the future says nothing about now.
    "no successful scan in the last #{STALE_S / 60} minutes" unless age && age.abs <= STALE_S
  end

  # Information only: a goal nobody works on is no problem of the job's.
  def goals(out, row, age)
    seen = row['goals'] or return out.puts('goals: none pinned')
    return out.puts("goals: not known (#{seen['error']})") if seen['error']

    out.puts "goals, #{(age / 60).floor} minutes ago, with #{row['sessions']} sessions live:"
    seen['ranked'].each.with_index(1) do |goal, rank|
      out.puts "  #{rank}. #{goal['name']}: #{goal['on'].empty? ? 'nobody works on it' : "#{goal['on'].size} on it"}"
      goal['on'].each { |session| out.puts "       #{session.values_at('project', 'session').join(' ')}: #{session['why']}" }
    end
    out.puts "  in no git repo, or git did not answer: #{seen['no_repo']}" if seen['no_repo']
    out.puts "  not readable: #{seen['unread'].join(' and ')}" if seen['unread']
  rescue NoMethodError, TypeError
    out.puts 'goals: not known (the log row has another shape)'
  end

  # Oldest first, the rotated file included. A line that is torn is skipped.
  def scan_rows
    [ "#{SupervisorAlerts.scan_log}.1", SupervisorAlerts.scan_log ].select { |file| File.file?(file) }.flat_map do |file|
      File.readlines(file, encoding: 'UTF-8').filter_map do |line|
        row = JSON.parse(line)
        row if row.is_a?(Hash) && [ true, false ].include?(row['ok']) && Time.parse(row['at'])
      rescue JSON::ParserError, ArgumentError, TypeError
        nil
      end
    end
  end

  # Only a failed mail is a problem. One that waits for the rate limit or the
  # next scan is not, nor is SNS that was never set up.
  def email(out)
    waiting = SupervisorAlerts.waiting_mail.map { |entry| entry['mail'] }
    failed = waiting.select { |mail| mail['failed_at'] }
    out.puts "email: #{[ unconfigured(waiting), waiting_line(waiting), (failed_line(failed) if failed.any?) ].compact.join('; ')}"
    "#{failed.size} failed email#{'s' if failed.size > 1} pending" if failed.any?
  rescue StandardError
    out.puts 'email: state unreadable'
    'alert store unreadable'
  end

  def waiting_line(waiting)
    return 'none waiting' if waiting.empty?

    subject = waiting.one? ? '1 alert waits for its email' : "#{waiting.size} alerts wait for their email"
    "#{subject} since #{waiting.map { |mail| mail['wanted_at'] }.min}"
  end

  def failed_line(failed)
    "#{failed.size} failed, last #{failed.max_by { |mail| mail['attempted_at'].to_s }['result']}"
  end

  # The settings as they are now, or what the last attempt lacked.
  def unconfigured(waiting)
    problem = (@publisher || SupervisorNotify.publisher).config_problem
    problem ||= waiting.map { |mail| mail['result'].to_s[/\Aunconfigured \((.*)\)\z/, 1] }.compact.last
    "not configured (#{problem})" if problem
  end

  def loaded? = @runner.call('launchctl', 'print', "#{@domain}/#{LABEL}")

  def report(out, code, text)
    out.puts text
    code
  end
end

exit(SupervisorLaunchd.new.run(ARGV)) if __FILE__ == $PROGRAM_NAME
