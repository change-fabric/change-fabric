# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require_relative 'triage/command'

# The goals this machine works on first, highest first (see SuiteLock): each a
# name and the repos it covers. One file per machine user, outside any Claude account's folder, so
# two accounts of the same person share it.
#
#   { "version": 1, "stamp", "goals": [ { "name", "repos": [ { "path", "id", "remote" } ], "set_at", "set_by" } ] }
#
# `stamp` is when the list last changed, in milliseconds. A list from another
# Mac (GoalSync) also has `origin` and `received_at`, and its repos have only a
# `remote`: no `id`, so an older toolkit sees no goal rather than a wrong one.
#
# The queue ignores a file of another version and an entry it cannot read:
# without a goal it takes turns. An edit refuses both, so it never drops a goal
# unseen; `set` and `clear` replace them.
module QueueGoal
  VERSION = 1
  NAME_MAX = 60
  DEFAULT_DIR = File.join(Dir.home, '.local', 'share', 'change-fabric', 'queue')

  Goal = Struct.new(:name, :repos, :set_at, :set_by, keyword_init: true) do
    def ids = repos.filter_map { |repo| repo['id'] }
    def remotes = repos.filter_map { |repo| repo['remote'] }

    # `project` is a repo's git dir and `remote` its origin_id. Any clone of a
    # pinned repo counts. It never asks git: the processes in the queue must all
    # get the same answer, or two of them would wait for each other.
    def covers?(project, remote = nil) = ids.include?(project) || remotes.include?(remote)
    def paths = repos.map { |repo| repo['path'] || repo['remote'] }

    # A pin can stop another project's work, so it always says where it came from.
    def origin
      at = "pinned #{Time.at(set_at.to_i).strftime('%Y-%m-%d %H:%M')}"
      return at unless set_by

      who = set_by.to_h['session'] ? "agent session #{set_by['session']}" : 'a terminal'
      "#{at} from #{who} in #{set_by.to_h['folder'] || 'an unknown folder'}"
    end
  end

  class Invalid < StandardError; end
  Unanswered = Class.new(StandardError)

  module_function

  def path = File.join(ENV.fetch('CF_SUITE_LOCK_DIR', DEFAULT_DIR), 'goal.json')

  def all = entries.compact

  # One goal per entry, nil for one that cannot be read.
  def entries
    # UTF-8 whatever the locale says: a job can start without one.
    data = JSON.parse(File.read(path, encoding: 'UTF-8'))
    return [ nil ] unless data['version'] == VERSION

    data['goals'].map { |entry| read(entry) }
  rescue Errno::ENOENT
    []
  rescue SystemCallError, JSON::ParserError, EncodingError, NoMethodError, TypeError
    [ nil ]
  end

  def read(entry)
    Goal.new(name: String(entry.fetch('name')), repos: entry.fetch('repos').map { |repo| read_repo(repo) },
             set_at: entry['set_at'], set_by: entry['set_by'].is_a?(Hash) ? entry['set_by'] : nil)
  rescue KeyError, NoMethodError, TypeError
    nil
  end

  def read_repo(repo)
    repo = Hash(repo).slice('path', 'id', 'remote').compact.transform_values { |value| String(value) }
    repo.key?('id') || repo.key?('remote') ? repo : raise(KeyError, 'a repo needs an id or a remote')
  end

  # The list's `stamp`, `origin` and `received_at`. One written by an older
  # toolkit has no stamp; the time of the file stands in.
  def standing
    data = JSON.parse(File.read(path, encoding: 'UTF-8')).slice('stamp', 'origin', 'received_at')
    data['stamp'].is_a?(Integer) ? data : { 'stamp' => (File.mtime(path).to_f * 1000).to_i }
  rescue SystemCallError, JSON::ParserError, EncodingError, NoMethodError, TypeError
    { 'stamp' => 0 }
  end

  def now_ms = (Time.now.to_f * 1000).to_i

  # One edit at a time, or two at once would lose a goal.
  def edit
    FileUtils.mkdir_p(File.dirname(path))
    File.open("#{path}.lock", File::RDWR | File::CREAT, 0o644) do |lock|
      lock.flock(File::LOCK_EX)
      yield
    end
  end

  def change
    edit do
      goals = entries
      raise Invalid, "#{path} has something this version cannot read; `goal set` or `goal clear` replaces it" if goals.include?(nil)

      save(yield(goals))
    end
  end

  # Pins this goal alone.
  def set(name, paths)
    goal = build(name, paths)
    edit { save([ goal ]) }
  end

  # Pins it below the others, or in its place when the name is pinned already.
  def add(name, paths)
    goal = build(name, paths)
    change do |goals|
      at = goals.index { |other| other.name == goal.name } || goals.size
      goals[at] = goal
      goals
    end
  end

  # The named goals first, in this order; the rest keep theirs, below.
  def order(names)
    change do |goals|
      first = names.map { |name| find(goals, name) }.uniq
      first + (goals - first)
    end
  end

  def remove(name) = change { |goals| goals - [ find(goals, name) ] }

  def find(goals, name) = goals.find { |goal| goal.name == clean(name) } || raise(Invalid, "no pinned goal is named #{clean(name)}")

  def clean(name) = name.to_s.dup.force_encoding('UTF-8').scrub('?').strip

  # Every path must be in a git repo, so that a typo cannot pin nothing.
  def build(name, paths)
    raise Invalid, 'a goal needs a name' if clean(name).empty?
    # Another Mac cleans and cuts what it receives, and a name must stay the same.
    raise Invalid, "a goal's name has at most #{NAME_MAX} characters, all of them visible" if clean(name).length > NAME_MAX || clean(name).match?(/[\p{C}\p{Zl}\p{Zp}]/)
    raise Invalid, 'a goal needs at least one repo path' if paths.empty?

    repos = paths.map do |given|
      id = repo_id(given) || raise(Invalid, "not in a git repo: #{given}")
      { 'path' => File.expand_path(given), 'id' => id, 'remote' => origin_id(id) }.compact
    end
    Goal.new(name: clean(name), repos: repos.uniq { |repo| repo['id'] }, set_at: Time.now.to_i,
             set_by: { 'session' => ENV.fetch('CLAUDE_CODE_SESSION_ID', nil), 'folder' => Dir.pwd })
  end

  # An empty list with a stamp, not no file: another Mac's older list would
  # come back.
  def clear = edit { save([]) }

  # A repo's git dir, which all its worktrees share, or nil outside a repo.
  # With a `timeout` in seconds a git that hangs is killed and counts as nil.
  def repo_id(root, timeout: nil)
    argv = [ 'git', '-C', root.to_s, 'rev-parse', '--path-format=absolute', '--git-common-dir' ]
    if timeout
      result = Triage::Command.run(argv, timeout)
      return (real(result.out) if result.ok)
    end

    out, status = Open3.capture2(*argv, err: File::NULL)
    real(out) if status.success?
  rescue SystemCallError
    nil
  end

  # In UTF-8 like the goal file, or without a locale the two would never match.
  def real(path) = File.realpath(path.dup.force_encoding('UTF-8').strip).dup.force_encoding('UTF-8')

  # The remote_id of a git dir's origin, or nil. An answer is kept, a failure is
  # not: git can be slow once.
  def origin_id(git_dir)
    origin_id!(git_dir)
  rescue Unanswered
    nil
  end

  # Raises when git gave no answer in time, which is not the same as no remote.
  def origin_id!(git_dir)
    @origins ||= {}
    @origins[git_dir] ||= begin
      result = Triage::Command.run([ 'git', "--git-dir=#{git_dir}", 'remote', 'get-url', 'origin' ], 2)
      raise Unanswered, "git did not answer for #{git_dir}" if result.timed_out

      remote_id(result.out) if result.ok
    end
  end

  # A repo's name on every Mac: `host/path` of its URL, or nil for one that has
  # no host. It leaves this Mac (GoalSync), so a user, password or token never
  # gets in, and a URL of any other shape counts as none.
  def remote_id(url)
    text = url.to_s.dup.force_encoding('UTF-8').scrub('?').strip
    scheme, host, path = text.match(%r{\A([a-z+]+)://(?:[^/]*@)?([^/:@]+)(?::\d*)?/(.*)\z}mi)&.captures
    host, path = text.match(/\A(?:[^@]*@)?([^@:]+):(.*)\z/m)&.captures unless text.include?('://')
    path = path.to_s.sub(/[?#].*/m, '').sub(%r{\A/+}, '').sub(%r{(?:/|\.git)+\z}i, '')
    return unless host.to_s.match?(/\A[a-z0-9][a-z0-9._-]*\z/i) && path.match?(/\A[^\s@:\p{C}]+\z/)

    "#{scheme.nil? || scheme.match?(/ssh/i) ? ssh_host(host) : host}/#{path}".downcase
  end

  # The real host behind an ssh alias, such as `work` or `github.com-work`. A
  # name that ends like a domain is left alone: a config that only routes it
  # (ssh.github.com) would give one repo two names. Uses no network.
  def ssh_host(host)
    return host if host.match?(/\.(?:[a-z]+|\d+)\z/i)

    @ssh_hosts ||= {}
    @ssh_hosts[host] ||= Triage::Command.run([ 'ssh', '-G', '-o', 'CanonicalizeHostname=no', '--', host ], 2)
                                        .out.b[/^hostname ([A-Za-z0-9._-]+)$/, 1]&.encode('UTF-8')
    @ssh_hosts[host] || host
  end

  # Call it inside `edit`. A change made here is newer than the list it
  # replaces, whatever the clocks say; `received` is what GoalSync adds.
  def save(goals, stamp: [ now_ms, standing['stamp'] + 1 ].max, **received)
    data = { 'version' => VERSION, 'stamp' => stamp, **received.transform_keys(&:to_s), 'goals' => goals.map { |goal| goal.to_h.transform_keys(&:to_s) } }
    FileUtils.mkdir_p(File.dirname(path))
    temp = "#{path}.#{Process.pid}"
    File.write(temp, "#{JSON.pretty_generate(data)}\n")
    File.rename(temp, path)
    goals
  end
end
