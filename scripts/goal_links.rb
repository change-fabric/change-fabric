# frozen_string_literal: true

require_relative 'queue_goal'

# Which pinned goal a Claude session works on, and why. Its repo decides, unless
# the user corrected it. No model is asked.
#
#   { "<session id>": { "goal": "<name>" or null, "off": [ "<name>" ], "at": 1766500000 } }
#
# A correction counts only for goals that are still pinned: `goal` puts the
# session on that one, `off` holds the goals that were pinned when it was taken
# off them all. A goal pinned later goes by the repo again.
module GoalLinks
  # Longer than any session stays open, so no live one loses its correction.
  KEEP_SECONDS = 365 * 86_400
  TIMES = (0..253_402_300_799)

  # `goal` is nil for a session on none.
  Link = Struct.new(:goal, :why, keyword_init: true)

  module_function

  def path = File.join(File.dirname(QueueGoal.path), 'links.json')

  # The corrections by session id, or nil when the file cannot be read in full.
  def load
    data = JSON.parse(File.read(path, encoding: 'UTF-8'))
    data if data.is_a?(Hash) && data.values.all? { |entry| valid?(entry) }
  rescue Errno::ENOENT
    {}
  rescue SystemCallError, JSON::ParserError, EncodingError
    nil
  end

  # For whoever changes them: what cannot be read must not be written over.
  def load! = load || raise(QueueGoal::Invalid, "#{path} cannot be read, and a change would lose its corrections; `reset --all` clears it")

  def valid?(entry)
    entry.is_a?(Hash) && entry['at'].is_a?(Integer) && TIMES.cover?(entry['at']) && (entry['goal'].nil? || entry['goal'].is_a?(String)) &&
      entry['off'].is_a?(Array) && entry['off'].all?(String)
  end

  def problem = "the corrections in #{path} could not be read, so sessions go by their repo"

  # `goals` in rank order; `repo` is a QueueGoal.repo_id or nil, `remote` its origin_id.
  def of(goals, session:, repo:, links:, remote: nil)
    said = links.to_h[session]
    at = said && Time.at(said['at']).strftime('%Y-%m-%d %H:%M')
    if said && (goal = goals.find { |pinned| pinned.name == said['goal'] })
      return Link.new(goal: goal, why: "linked by hand at #{at}")
    end

    mine = goals.select { |goal| goal.covers?(repo, remote) }
    kept = mine.reject { |goal| said && said['off'].include?(goal.name) }
    return Link.new(goal: kept.first, why: "same #{kept.first.ids.include?(repo) ? 'repo' : 'remote'} as the goal") if kept.any?
    return Link.new(why: "taken off by hand at #{at}") if mine.any?

    Link.new(why: repo ? 'its repo is in no goal' : 'not in a git repo')
  end

  # Puts the session on the named goal, or on the only one.
  def link(session, name = nil)
    change do |links, goals|
      raise QueueGoal::Invalid, "several goals are pinned; name one: #{goals.map { |goal| goal.name.inspect }.join(', ')}" if name.nil? && goals.size > 1

      links[session] = { 'goal' => (name ? QueueGoal.find(goals, name) : goals.first).name, 'off' => [], 'at' => Time.now.to_i }
    end
  end

  # Takes the session off every goal pinned now.
  def unlink(session)
    change { |links, goals| links[session] = { 'goal' => nil, 'off' => goals.map(&:name), 'at' => Time.now.to_i } }
  end

  # Forgets the correction for the session.
  def reset(session) = edit { |links| links.delete(session) }

  def reset_all = QueueGoal.edit { FileUtils.rm_f(path) }

  def change
    edit do |links|
      goals = QueueGoal.all
      raise QueueGoal::Invalid, 'no goal is pinned' if goals.empty?

      yield links, goals
    end
  end

  # Under the lock of the goals, so a goal cannot go while it is linked.
  def edit
    QueueGoal.edit do
      links = load!
      yield links
      links.select! { |_, entry| Time.now.to_i - entry['at'] < KEEP_SECONDS }
      temp = "#{path}.#{Process.pid}"
      File.write(temp, "#{JSON.pretty_generate(links)}\n")
      File.rename(temp, path)
      links
    end
  end
end
