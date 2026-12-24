# frozen_string_literal: true

require 'open3'
require_relative '../triage/command'

# Stopping a job for a higher goal, and stopping a command with all it started.
module SuiteLock
  # Raised in a job that is stopped so a goal's job can run. A SignalException,
  # so whatever stops a job's processes on a signal does it for this too.
  class Preempted < SignalException
    attr_reader :goal

    def initialize(goal = 'a goal')
      @goal = goal
      super('TERM')
    end
  end

  module_function

  # Runs a part of the job that may be stopped and started again from the
  # beginning. Everything outside this block runs to its end. When the block
  # finishes before a request to stop reaches it, its result is kept.
  def restartable
    return yield unless @own_slot

    Thread.handle_interrupt(Preempted => :never) do
      mark_restartable(true)
      watcher = watch_for_cancel(@own_slot, Thread.current)
      before = Thread.list
      stopped = false
      workers = []
      begin
        result = Thread.handle_interrupt(Preempted => :immediate) { yield }
      rescue Preempted
        # The block's own workers would go on into the next attempt.
        stopped = true
        workers = (Thread.list - before).each(&:kill)
        raise
      ensure
        watcher.kill.join
        finish_stop(watcher[:children].to_a, workers) if stopped
        mark_restartable(false, stopped: stopped)
      end
      drop_late_cancel
      result
    end
  end

  # A stopped job stays marked as stopping until it has given up its slot;
  # otherwise the goal's next look would stop a second job for the same room.
  def mark_restartable(value, stopped: false)
    changes = { 'restartable' => value }
    changes['cancel'] = nil unless stopped
    Store.locked { Store.update(@own_slot, changes) }
  rescue StandardError
    nil
  end

  def watch_for_cancel(slot, job)
    Thread.new do
      sleep(poll) until (goal = Store.parse(slot)['cancel'])
      children = Thread.current[:children] = process_tree(Process.pid) - [ Process.pid ]
      job.raise(Preempted.new(goal))
      # Open3 waits for its command even when interrupted, so end it from here.
      children.each { |pid| signal('TERM', pid) }
      sleep(STOP_GRACE)
      children.each { |pid| signal('KILL', pid) }
    end
  end

  # What was running when the job was told to stop. A process whose parent has
  # already gone is only known from that list. A killed worker still runs its
  # `ensure`, which may wait for one of those processes, so it is waited for last.
  def finish_stop(children, workers = [])
    deadline = CLOCK.call + STOP_GRACE
    sleep 0.05 while children.any? { |pid| signal(0, pid) } && CLOCK.call < deadline
    children.each { |pid| signal('KILL', pid) }
    deadline = CLOCK.call + STOP_GRACE
    # Not joined: that would raise a worker's own error in place of Preempted.
    sleep 0.05 while workers.any?(&:alive?) && CLOCK.call < deadline
    remove_containers(children)
  end

  def drop_late_cancel
    Thread.handle_interrupt(Preempted => :immediate) { Thread.pass } if Thread.pending_interrupt?(Preempted)
  rescue Preempted
    nil
  end

  # Removes the containers these processes started, which outlive them.
  def remove_containers(pids)
    docker = ->(*args) { Triage::Command.run([ 'docker', *args ], DOCKER_WAIT).out }
    rows = docker.call('ps', '-a', '--filter', 'label=cf.owner_pid', '--format', '{{.ID}} {{.Label "cf.owner_pid"}}')
    ids = rows.lines.map(&:split).select { |_id, pid| pids.include?(pid.to_i) }.map(&:first)
    docker.call('rm', '-f', *ids) unless ids.empty?
  rescue SystemCallError
    nil
  end

  # Stops a command and everything it started, so the slot is not given away
  # while the work goes on. The command shares this process's group (whoever
  # kills the group means both), so its processes are found by parent.
  def stop(pid, signo)
    tree = process_tree(pid)
    tree.each { |member| signal(signo, member) }
    waiter = Process.detach(pid)
    deadline = CLOCK.call + STOP_GRACE
    sleep 0.05 while tree.any? { |member| signal(0, member) } && CLOCK.call < deadline
  ensure
    # Also when a second signal cuts the wait short.
    tree&.each { |member| signal('KILL', member) }
    waiter&.join(1)
  end

  def process_tree(pid)
    tree = [ pid ]
    children = Open3.capture2('ps', '-axo', 'pid=,ppid=').first.lines.map { |line| line.split.map(&:to_i) }.group_by(&:last)
    tree.each { |parent| tree.concat(children.fetch(parent, []).map(&:first)) }
  rescue SystemCallError
    [ pid ]
  end

  def signal(signo, pid)
    Process.kill(signo, pid)
    true
  rescue SystemCallError
    false
  end
end
