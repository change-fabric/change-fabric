#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'goal_sync'
require_relative 'live_sessions'
require_relative 'suite_lock'

# Shows this machine's queue (SuiteLock) and pins the goals it serves first.
module MachineQueue
  USAGE = <<~TEXT
    machine_queue.rb                          show who is running, who is next, and why
    machine_queue.rb goal                     show the pinned goals, highest first
    machine_queue.rb goal set NAME REPO...    pin only this goal; REPO is a path in each repo it covers
    machine_queue.rb goal add NAME REPO...    pin it below the others, or change its repos
    machine_queue.rb goal order NAME...       put these first, in this order
    machine_queue.rb goal clear [NAME]        unpin all, or one; without a goal projects take turns
    machine_queue.rb goal sync on --profile NAME   share them with this person's other Macs
    machine_queue.rb goal sync now|off             check at once, or stop sharing

    A pinned goal can stop the jobs of lower goals and other projects. An agent
    changes the goals only when the user asked for it. Each pin records who set
    it, from where and when.

    To queue any heavy command, not only containers, say what it needs:
      suite_lock.rb --name "ios tests" --mem-mb 6000 --cpus 4 --restartable -- \\
        xcodebuild test -scheme App -destination "platform=iOS Simulator,name=iPhone 17"
    --restartable lets a pinned goal's job stop it and start it again later. Leave
    it out for anything that must not be cut short.
  TEXT

  module_function

  def main(argv, out: $stdout, err: $stderr)
    case argv
    in [] | [ 'status' ] then status(out)
    in [ 'goal' ] | [ 'goal', 'show' ] then out.puts(goal_lines(QueueGoal.all), GoalSync.lines)
    in [ 'goal', 'clear' ] then edit(out) { QueueGoal.clear }
    in [ 'goal', 'clear', name ] then edit(out) { QueueGoal.remove(name) }
    in [ 'goal', 'set', name, *paths ] then edit(out) { QueueGoal.set(name, paths) }
    in [ 'goal', 'add', name, *paths ] then edit(out) { QueueGoal.add(name, paths) }
    in [ 'goal', 'order', _, *_ ] then edit(out) { QueueGoal.order(argv.drop(2)) }
    in [ 'goal', 'sync', 'on', '--profile', profile ] then sync_on(out, profile)
    in [ 'goal', 'sync', 'off' ]
      GoalSync.turn_off
      out.puts('Goal sync is off; the goals here stay as they are.')
    in [ 'goal', 'sync', 'now' ] then return sync_now(out)
    in [ '--help' | '-h' | 'help' ] then out.puts(USAGE)
    else
      err.puts(USAGE)
      return 2
    end
    0
  rescue QueueGoal::Invalid => e
    err.puts("[queue] #{e.message}")
    2
  end

  def edit(out, &)
    goals, late = GoalSync.edit(&)
    out.puts(goal_lines(goals), late || GoalSync.lines)
  end

  # Turning it on can replace a list on either Mac, so both are shown.
  def sync_on(out, profile)
    mine, theirs, won = GoalSync.turn_on(profile)
    if mine
      out.puts('This Mac had:', goal_lines(mine), "#{theirs.party} has:", goal_lines(theirs.goals))
      out.puts(won ? "The list from #{theirs.party} is newer, so it replaced this Mac's:" : "This Mac's list is newer, so it replaces the one from #{theirs.party}:")
    end
    out.puts(goal_lines(QueueGoal.all), GoalSync.lines)
    out.puts("This Mac's goals from before sync are kept in #{GoalSync.before_path}") if File.exist?(GoalSync.before_path)
  end

  def sync_now(out)
    raise QueueGoal::Invalid, 'goal sync is off; turn it on with: goal sync on --profile NAME' unless GoalSync.state

    reached = GoalSync.check
    out.puts(goal_lines(QueueGoal.all), GoalSync.lines)
    reached ? 0 : 1
  end

  # A goal from another Mac can be about repos that have nothing to do here.
  def idle_lines(line)
    jobs = line.running + line.order
    line.goals.select { |goal| goal.ids.empty? && jobs.none? { |job| goal.covers?(job.project, job.remote) } }
        .map { |goal| "Goal #{goal.name}: none of the waiting or running jobs belong to it" }
  end

  def goal_lines(goals)
    return [ 'No pinned goal: projects take turns.' ] if goals.empty?

    goals.map.with_index(1) { |goal, rank| "Pinned goal #{rank}: #{goal.name} (#{goal.paths.join(', ')}), #{goal.origin}" }
  end

  def session_lines(sessions)
    standing = LiveSessions::Standings.new
    note = [ ("Note: #{standing.problem}" if standing.problem) ].compact
    return note << 'Sessions: could not be listed' unless sessions

    on, off = sessions.partition { |session| standing.link(session.id, session.repo).goal }
    note + on.sort_by { |session| standing.goals.index(standing.link(session.id, session.repo).goal) }
             .map { |session| "  #{session}; #{standing.of(session.id, session.repo)}" } << "  #{off.size} other session#{'s' if off.size != 1} on no goal"
  end

  def status(out, health: SuiteLock::Health.new)
    capacity = SuiteLock::Capacity.read
    # Asked before the queue's lock is taken: claude can be slow.
    sessions = QueueGoal.all.any? ? LiveSessions.read : []
    line = SuiteLock::Store.locked { SuiteLock::Line.read(capacity) }
    out.puts(goal_lines(line.goals), idle_lines(line), GoalSync.lines)
    out.puts(session_lines(sessions)) if line.goals.any?
    out.puts("In use: #{line.running.sum(&:mem_mb).round} of #{capacity[:mem_mb].round} MB, #{line.running.sum(&:cpus).round} of #{capacity[:cpus]} cores")
    problem = line.order.any? && health.problem
    out.puts("Machine: #{problem}; that holds waiting jobs back for now") if problem
    out.puts(line.running.empty? ? 'Running: nothing' : 'Running:')
    line.running.each { |job| out.puts("  #{job}, #{job.mem_mb.round} MB, #{job.cpus.round} cores; #{line.standing(job)}") }
    out.puts(line.order.empty? ? 'Waiting: nothing' : 'Waiting, in order:')
    line.order.each.with_index(1) do |job, place|
      out.puts("  #{place}. #{job.label} (pid #{job.data['pid']}, #{job.data['root']}), since #{job.queued_clock}; #{line.place(job)}")
    end
  end
end

exit(MachineQueue.main(ARGV)) if $PROGRAM_NAME == __FILE__
