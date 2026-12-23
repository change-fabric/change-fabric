# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'

# The goal this machine works on first (see SuiteLock): a name and the repos
# it covers. One file per machine user, outside any Claude account's folder, so
# two accounts of the same person share it.
#
#   { "version": 1, "goals": [ { "name", "repos": [ { "path", "id" } ], "set_at", "set_by" } ] }
#
# `goals` is a list so more can be added later; today only the first is used. A
# file of another version is ignored: without a goal the queue takes turns.
module QueueGoal
  VERSION = 1
  DEFAULT_DIR = File.join(Dir.home, '.local', 'share', 'change-fabric', 'queue')

  Goal = Struct.new(:name, :repos, :set_at, :set_by, keyword_init: true) do
    def ids = repos.map { |repo| repo['id'] }
    def covers?(project) = ids.include?(project)
    def paths = repos.map { |repo| repo['path'] }

    # A pin can stop another project's work, so it always says where it came from.
    def origin
      who = set_by.to_h['session'] ? "agent session #{set_by['session']}" : 'a terminal'
      "pinned #{Time.at(set_at.to_i).strftime('%Y-%m-%d %H:%M')} from #{who} in #{set_by.to_h['folder'] || 'an unknown folder'}"
    end
  end

  class Invalid < StandardError; end

  module_function

  def path = File.join(ENV.fetch('CF_SUITE_LOCK_DIR', DEFAULT_DIR), 'goal.json')

  def current
    data = JSON.parse(File.read(path))
    goal = data['goals'].first if data['version'] == VERSION
    return unless goal

    Goal.new(name: String(goal.fetch('name')), repos: goal.fetch('repos').map { |repo| { 'path' => String(repo['path']), 'id' => String(repo.fetch('id')) } },
             set_at: goal['set_at'], set_by: goal['set_by'].is_a?(Hash) ? goal['set_by'] : nil)
  rescue SystemCallError, JSON::ParserError, KeyError, NoMethodError, TypeError
    nil
  end

  # Every path must be in a git repo, so that a typo cannot pin nothing.
  def set(name, paths)
    raise Invalid, 'a goal needs a name' if name.to_s.strip.empty?
    raise Invalid, 'a goal needs at least one repo path' if paths.empty?

    repos = paths.map { |given| { 'path' => File.expand_path(given), 'id' => repo_id(given) || raise(Invalid, "not in a git repo: #{given}") } }
    save('version' => VERSION, 'goals' => [ { 'name' => name.strip, 'repos' => repos.uniq { |repo| repo['id'] }, 'set_at' => Time.now.to_i,
                                                'set_by' => { 'session' => ENV.fetch('CLAUDE_CODE_SESSION_ID', nil), 'folder' => Dir.pwd } } ])
    current
  end

  def clear = FileUtils.rm_f(path)

  # A repo's git dir, which all its worktrees share, or nil outside a repo.
  def repo_id(root)
    out, status = Open3.capture2('git', '-C', root.to_s, 'rev-parse', '--path-format=absolute', '--git-common-dir', err: File::NULL)
    File.realpath(out.strip) if status.success?
  rescue SystemCallError
    nil
  end

  def save(data)
    FileUtils.mkdir_p(File.dirname(path))
    temp = "#{path}.#{Process.pid}"
    File.write(temp, "#{JSON.pretty_generate(data)}\n")
    File.rename(temp, path)
  end
end
