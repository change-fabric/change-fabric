# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'time'
require 'timeout'

# Whether the live cf install is behind the latest skills/v* tag. Warn-only:
# nothing here refuses anything. The installed version is the stamp install.rb
# writes into installation.json; the latest comes from one `git ls-remote` a
# day (5 s timeout), cached in ~/.claude/cf/state/version_check.json. A failed
# lookup is never cached, and reads `latest unknown, offline`.
module CfVersionCheck
  REMOTE = 'https://github.com/change-fabric/change-fabric'
  TTL = 24 * 3600
  TIMEOUT = 5
  TAG = %r{\Askills/v(\d+\.\d+\.\d+)\z}
  VERSION = /(\d+\.\d+\.\d+)/

  module_function

  def cache_path(home) = File.join(home, '.claude', 'cf', 'state', 'version_check.json')

  def manifest_path(home) = File.join(home, '.local', 'share', 'change-fabric', 'installation.json')

  # The install's tag (or describe output, or formula version), else its
  # short sha, else nil.
  def installed(home)
    data = JSON.parse(File.read(manifest_path(home)))
    data['source_version'] || data['source_sha']&.slice(0, 12)
  rescue SystemCallError, JSON::ParserError, TypeError
    nil
  end

  # `install: <tag or sha> (latest skills/vX.Y.Z)`, or the offline form.
  def line(home:, now: Time.now, ls_remote: method(:ls_remote))
    current = installed(home) || 'unknown'
    latest = latest(home: home, now: now, ls_remote: ls_remote)
    latest ? "install: #{current} (latest #{latest})" : "install: #{current} (latest unknown, offline)"
  end

  # The newest skills/v* tag: the cache when under a day old, else one lookup
  # that refreshes the cache. nil when neither has it.
  def latest(home:, now:, ls_remote:)
    cached = read_cache(home)
    return cached['latest'] if cached && now - Time.iso8601(cached['checked_at']) < TTL

    found = newest(ls_remote.call)
    write_cache(home, found, now) if found
    found
  rescue ArgumentError, TypeError
    nil
  end

  # The SessionStart line when the cache says this install is behind, else
  # nil. Reads files only; no network.
  def behind_notice(home)
    latest = read_cache(home)&.dig('latest')
    current = installed(home)
    return unless latest && current && behind?(current, latest)

    "[cf] cf install is #{current}, latest is #{latest}: brew upgrade change-fabric && change-fabric-install, " \
      'or git pull && ruby install.rb'
  end

  # A describe output like skills/v1.2.3-4-gabc counts as 1.2.3.
  def behind?(current, latest)
    have = current[VERSION, 1]
    want = latest[TAG, 1]
    have && want ? Gem::Version.new(have) < Gem::Version.new(want) : false
  end

  def newest(text)
    tags = text.to_s.lines.filter_map { |line| line.split("\t", 2)[1]&.strip&.delete_prefix('refs/tags/') }.grep(TAG)
    tags.max_by { |tag| Gem::Version.new(tag[TAG, 1]) }
  end

  def read_cache(home)
    data = JSON.parse(File.read(cache_path(home)))
    data.is_a?(Hash) ? data : nil
  rescue SystemCallError, JSON::ParserError
    nil
  end

  def write_cache(home, latest, now)
    path = cache_path(home)
    FileUtils.mkdir_p(File.dirname(path))
    File.write("#{path}.tmp", JSON.generate('latest' => latest, 'checked_at' => now.utc.iso8601))
    File.rename("#{path}.tmp", path)
  rescue SystemCallError
    nil
  end

  # `git ls-remote` output, or nil on failure or after TIMEOUT seconds.
  def ls_remote
    Open3.popen2e('git', 'ls-remote', '--tags', REMOTE, 'refs/tags/skills/v*', pgroup: true) do |input, out, wait|
      input.close
      Timeout.timeout(TIMEOUT) do
        text = out.read
        wait.value.success? ? text : nil
      end
    rescue Timeout::Error
      Process.kill('KILL', -wait.pid)
      nil
    end
  rescue SystemCallError
    nil
  end
end
