#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'suite_lock'

# Shows this machine's queue (SuiteLock) and pins the goal it serves first.
module MachineQueue
  USAGE = <<~TEXT
    machine_queue.rb                          show who is running, who is next, and why
    machine_queue.rb goal                     show the pinned goal
    machine_queue.rb goal set NAME REPO...    pin a goal; REPO is a path in each repo it covers
    machine_queue.rb goal clear               unpin it; projects take turns again

    A pinned goal can stop other projects' jobs. An agent pins or clears one only
    when the user asked for it. The pin records who set it, from where and when.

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
    in [ 'goal' ] | [ 'goal', 'show' ] then out.puts(goal_line(QueueGoal.current))
    in [ 'goal', 'clear' ]
      QueueGoal.clear
      out.puts(goal_line(nil))
    in [ 'goal', 'set', name, *paths ] then out.puts(goal_line(QueueGoal.set(name, paths)))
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

  def goal_line(goal) = goal ? "Pinned goal: #{goal.name} (#{goal.paths.join(', ')}), #{goal.origin}" : 'No pinned goal: projects take turns.'

  def status(out, health: SuiteLock::Health.new)
    capacity = SuiteLock::Capacity.read
    line = SuiteLock::Store.locked { SuiteLock::Line.read(capacity) }
    out.puts(goal_line(line.goal))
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
