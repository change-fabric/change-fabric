#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'optparse'
require 'etc'
require_relative 'resource_gate'
require_relative 'goal_links'
require_relative 'suite_lock/line'
require_relative 'suite_lock/machine'
require_relative 'suite_lock/stopping'
require_relative 'suite_lock/store'
require_relative 'suite_lock/waiter'

# One queue per machine for heavy work: cf:change runs, full test suites and
# container runs, from every project and worktree. How many run at once follows
# from the machine (Capacity) and its health right now (Health), so a large Mac
# runs several side by side and a small one runs them in turn.
#
#   ruby scripts/suite_lock.rb [--max-wait SECONDS] -- COMMAND...   (a full suite)
#   ruby scripts/suite_lock.rb --name NAME --mem-mb N --cpus N [--restartable] -- COMMAND...
#
# `machine_queue.rb` shows the order and pins the goals that go first.
#
# Exit status is the command's, or 75 when the wait exceeded the maximum.
# Callers check the suite-pass cache BEFORE queueing, so a cached pass never
# waits. Never wrap a targeted single-file run.
#
# Each job is one file in `jobs/`, locked with File#flock by the process that
# runs it for as long as it waits and runs. The kernel drops the lock when that
# process dies, so a crash never wedges the queue. Every read and decision
# happens under one short lock (`jobs.lock`).
#
# The lock is not inherited: Ruby opens files close-on-exec, so a server the job
# leaves behind (cf:change boots one with nohup) cannot hold its slot. The job
# file names the job's main process instead; when the queueing process is
# killed and that one lives on, the job still counts, up to ORPHAN_SECONDS.
#
# Order: projects take turns (the one that started a job longest ago goes
# first), then arrival order inside a project. A job that does not fit lets
# smaller ones pass until it has waited HOLD_LINE_SECONDS; then nothing passes.
#
# Jobs of the pinned goals (QueueGoal) come before all others, the highest goal
# first, and nothing lower starts while one waits. When one does not fit, lower
# jobs that make room for it are stopped and queued again (see `restartable`),
# only when that is enough to let it start, and each job at most MAX_CANCELS
# times, whatever goals it was stopped for.
#
# Locks are always taken in the order queue, then ChangeBootLock's port.
# CI runs one job per machine, so with CI set there is no queue.
#
# A full suite also takes `suite.lock`, which toolkit versions before this
# queue use on its own: suites of both kinds still run one at a time.
#
# Budget: the wait is outside the stage 1 suite timeout (1800s). MAX_WAIT 7200s
# plus that suite plus lint stays under the review gate hook's 9600s budget
# (install.rb).
module SuiteLock
  DEFAULT_DIR = File.join(Dir.home, '.claude', 'cf', 'state')
  MAX_WAIT = 7200
  POLL = 1.0
  REPORT_EVERY = 60
  HELD_ENV = 'CF_SUITE_LOCK_HELD'
  SLOT_ENV = 'CF_QUEUE_SLOT'
  EXIT_WAIT_EXCEEDED = 75
  HOLD_LINE_SECONDS = 600
  # An unhealthy machine holds back even the only job for this long, not longer.
  UNHEALTHY_WAIT = 60
  ORPHAN_SECONDS = 3600
  # A waiter that has not polled for this long (stopped with Ctrl-Z, or hung)
  # keeps its place but no longer holds up the ones behind it.
  STALE_WAITER = 30
  # How long to try for the short lock before giving up on the queue.
  STORE_WAIT = 10
  # How long a stopped command's processes get before they are killed.
  STOP_GRACE = 10
  # A job stopped this often for a goal then runs to the end.
  MAX_CANCELS = 2
  # How long one docker call of a cleanup may take.
  DOCKER_WAIT = 20
  # The one unnamed command known to be safe to start again.
  SUITE_COMMAND = %w[bundle exec rake test].freeze
  # Words in a command that must never be cut short, whatever its flags say.
  NEVER_RESTART = /deploy|release|migrat|terraform|tofu|backup|restore|psql|mysql|pg_dump/

  # What a job of each kind is counted as: peak memory and cores of its whole
  # process tree and containers, rounded up from measured runs.
  # 'tests' is any other project's suite at the push gate, not measured.
  WEIGHTS = {
    'tests' => { mem_mb: 2048, cpus: 3 },
    'suite' => { mem_mb: 3072, cpus: 3 },
    'cf:change' => { mem_mb: 2560, cpus: 3 },
    'docker' => { mem_mb: 2048, cpus: 2 }
  }.freeze

  CLOCK = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }

  class WaitExceeded < StandardError; end

  module_function

  def dir = ENV.fetch('CF_SUITE_LOCK_DIR', DEFAULT_DIR)

  def lock_path = File.join(dir, 'suite.lock')

  def holder_path = File.join(dir, 'suite.lock.holder')

  def jobs_dir = File.join(dir, 'jobs')

  def turns_path = File.join(dir, 'jobs.turns.json')

  def max_wait = Float(ENV['CF_SUITE_LOCK_MAX_WAIT'].to_s, exception: false) || MAX_WAIT

  # Each poll reads the machine's memory, so a long wait polls less often.
  def poll(waited = 0) = Float(ENV.fetch('CF_SUITE_LOCK_POLL', POLL)) * (waited > 60 ? 5 : 1)

  # Runs the block as a full suite.
  def with_lock(max_wait: self.max_wait, out: $stderr, root: Dir.pwd, &)
    with_slot('suite', max_wait: max_wait, out: out, root: root, &)
  end

  # Runs the block in a slot of the machine's queue. Work started inside a slot
  # is part of it and never queues, so nested runs cannot deadlock. A queue that
  # cannot work runs the job with a warning; only a wait past `max_wait` stops it.
  def with_slot(kind, max_wait: self.max_wait, out: $stderr, root: Dir.pwd, weight: WEIGHTS.fetch(kind), health: nil, capacity: nil, on_requeue: nil, &)
    return yield if ci? || inside_slot?

    cancels = 0
    begin
      in_slot(Waiter.new(kind, weight, root, out, health: health, capacity: capacity, cancels: cancels), max_wait, out, on_requeue, &)
    rescue Preempted => e
      cancels += 1
      # It had its turn, so giving up on the wait now would look like a failure.
      max_wait = Float::INFINITY
      out.puts("[queue] #{kind} was stopped so the pinned goal #{e.goal} can run. This is not a failure: it is queued again and starts over" \
               "#{', and then runs to the end' if cancels >= MAX_CANCELS}")
      retry
    end
  end

  def in_slot(waiter, max_wait, out, on_requeue)
    held = begin
      waiter.wait(max_wait)
    rescue WaitExceeded
      raise
    rescue StandardError => e
      out.puts("[queue] the machine queue is not working (#{e.class}: #{e.message}); running without it")
      nil
    end
    return yield unless held

    begin
      held.export { yield }
    rescue Preempted
      # Before the slot is free, so the goal's job starts on a clean machine.
      on_requeue&.call
      raise
    ensure
      held.release
    end
  end

  # Says in the job file that the job holds its slot but waits for `what`. The
  # block gets a callable that takes the note away once the wait is over.
  def waiting_for(what)
    note(what)
    yield -> { note(nil) }
  ensure
    note(nil)
  end

  def note(text)
    Store.locked { Store.update(@own_slot, 'waiting_for' => text) } if @own_slot
  rescue StandardError
    nil
  end

  # A suite of a toolkit from before this queue: it holds suite.lock and has
  # no job file, but it takes the same room.
  def outside_suite
    return unless File.exist?(lock_path) && Store.held?(lock_path)

    pid, root = Store.read_text(holder_path).match(/pid (\d+) worktree (\S+)/)&.captures
    since = File.exist?(holder_path) ? File.mtime(holder_path) : Time.now
    Job.new(path: lock_path, data: { 'state' => 'running', 'kind' => 'suite', 'pid' => pid || '?', 'root' => root || 'an older toolkit',
                                     'project' => root || 'unknown', 'started_at' => since.to_f,
                                     'mem_mb' => WEIGHTS['suite'][:mem_mb], 'cpus' => WEIGHTS['suite'][:cpus] })
  rescue SystemCallError
    nil
  end

  def ci? = !ENV['CI'].to_s.empty? && ENV['CI'] != 'false'

  # The slot in the environment counts while its job file exists. A shell that
  # outlived its job queues like any other. An older toolkit's suite sets only
  # HELD_ENV, and waiting for that suite from inside it would never end.
  def inside_slot?
    slot = ENV[SLOT_ENV].to_s
    return ENV[HELD_ENV] == '1' if slot.empty?

    File.exist?(File.join(jobs_dir, File.basename(slot)))
  end

  # Names the process doing the job's work, for a job whose queueing process
  # only waits on it. See ORPHAN_SECONDS. Only the process that holds the slot
  # may say so: a nested run's command is not the job.
  def worker(pid)
    return unless @own_slot

    started = Store.started(pid)
    Store.locked { Store.update(@own_slot, 'worker' => pid, 'worker_started' => started) if File.file?(@own_slot) }
  rescue StandardError
    nil
  end

  def own_slot=(path)
    @own_slot = path
  end

  USAGE = <<~TEXT
    usage: suite_lock.rb [--max-wait SECONDS] -- COMMAND...
           suite_lock.rb --name NAME --mem-mb N --cpus N [--restartable] -- COMMAND...
    Without --name the command counts as a full test suite. --restartable is for a
    command that cleans up after itself when it is stopped: a container it starts with
    plain `docker run` would go on. A job with --max-wait is never stopped.
    e.g. suite_lock.rb --name "ios tests" --mem-mb 6000 --cpus 4 --restartable -- xcodebuild test -scheme App
  TEXT

  def run(argv)
    options, argv = parse_options(argv)
    return warn(USAGE) || 2 if argv.empty?

    weight = options[:name] ? { mem_mb: options.fetch(:mem_mb), cpus: options.fetch(:cpus) } : WEIGHTS['suite']
    again = may_restart?(options, argv)
    with_slot(options[:name] || 'suite', max_wait: options[:max_wait] || max_wait, weight: weight) do
      again ? restartable { command(argv) } : command(argv)
    end
  rescue OptionParser::ParseError, KeyError => e
    warn("[queue] #{e.message}\n#{USAGE}")
    2
  rescue WaitExceeded => e
    warn("[queue] #{e.message}")
    EXIT_WAIT_EXCEEDED
  end

  def parse_options(argv)
    options = {}
    rest = OptionParser.new do |parser|
      parser.require_exact = true
      parser.on('--max-wait SECONDS', Float)
      parser.on('--name NAME')
      parser.on('--mem-mb N', Float)
      parser.on('--cpus N', Float)
      parser.on('--restartable')
    end.order(argv, into: options)
    options = options.transform_keys { |key| key.to_s.tr('-', '_').to_sym }
    raise OptionParser::InvalidArgument, '--name suite is taken by the full test suite' if options[:name] == 'suite'
    raise OptionParser::MissingArgument, '--name is needed with a size' if options[:name].nil? && (options[:mem_mb] || options[:cpus])

    [ options, rest ]
  end

  # Only what is known or declared to be safe to start again. A caller with
  # its own time limit (the commit hook) has no time to run twice.
  def may_restart?(options, argv)
    return false if options[:max_wait] || ENV['CF_SUITE_LOCK_MAX_WAIT']
    return argv == SUITE_COMMAND unless options[:restartable]
    return true unless argv.join(' ').match?(NEVER_RESTART)

    warn('[queue] --restartable is ignored: this command looks like one that must not be cut short')
    false
  end

  # Runs a command as the slot's work and returns its exit status.
  def command(argv, **options)
    pid = Process.spawn(*argv, **options)
    worker(pid)
    Process.wait2(pid).last.exitstatus || 1
  rescue SignalException => e
    stop(pid, e.signo) if pid
    raise
  rescue SystemCallError => e
    warn("[queue] #{e.message}")
    127
  end
end

exit(SuiteLock.run(ARGV)) if $PROGRAM_NAME == __FILE__
