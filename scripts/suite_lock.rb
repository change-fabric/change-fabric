#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'optparse'
require 'etc'
require_relative 'resource_gate'
require_relative 'goal_links'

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

  # How much heavy work fits at once.
  module Capacity
    MEM_SHARE = 0.5
    SPARE_CPUS = 2

    module_function

    # The Docker VM is a share of the host's memory, not more of it.
    def read(env: ENV, reader: ResourceGate::MemReader.new, docker: method(:docker_mb), cpus: Etc.nprocessors)
      mem = Integer(env['CF_QUEUE_MEM_MB'].to_s, exception: false) ||
            ([ reader.read[:total_mb], docker.call ].compact.min * MEM_SHARE).floor
      { mem_mb: mem, cpus: Integer(env['CF_QUEUE_CPUS'].to_s, exception: false) || [ cpus - SPARE_CPUS, 1 ].max }
    end

    def docker_mb
      bytes = ResourceGate::Runner.new(timeout: 5).call('docker_info', 'docker', 'info', '--format', '{{.MemTotal}}')[/^\d+$/].to_i
      bytes.positive? ? bytes / (1024 * 1024) : nil
    rescue ResourceGate::MeasurementError
      nil
    end
  end

  # Whether the machine can take another job now. Swap in use is not a test:
  # macOS leaves idle pages there under no pressure at all. Pages being swapped
  # out right now are.
  class Health
    MIN_FREE = 0.15
    # macOS can report its warning level all day on a busy machine that is coping
    # (seen for minutes at 40% free), so the warning asks for more room rather
    # than stopping work by itself.
    MIN_FREE_WARNED = 0.25
    MAX_SWAPOUT_MB_PER_S = 8.0
    # Two readings closer than this say nothing about a rate.
    MIN_WINDOW = 0.5

    def initialize(reader: ResourceGate::MemReader.new, swapped: -> { Health.swapped_mb }, clock: SuiteLock::CLOCK, pause: method(:sleep))
      @reader, @swapped, @clock, @pause = reader, swapped, clock, pause
      sample
    end

    # The reason to hold back, or nil.
    def problem
      memory = @reader.read
      warned = memory[:pressure_normal] == false
      if memory[:available_mb] < memory[:total_mb] * (warned ? MIN_FREE_WARNED : MIN_FREE)
        return "only #{memory[:available_mb]} MB of memory is free#{' and the system reports memory pressure' if warned}"
      end

      rate = swap_rate
      "memory is being swapped out at #{rate.round} MB/s" if rate > MAX_SWAPOUT_MB_PER_S
    end

    def self.swapped_mb
      if ResourceGate.platform == 'darwin'
        out = ResourceGate::Runner.new.call('swap', 'vm_stat')
        out[/Swapouts:\s+(\d+)/, 1].to_i * out[/page size of (\d+)/, 1].to_i / 1048576.0
      else
        File.read('/proc/vmstat')[/^pswpout (\d+)/, 1].to_i * Etc.sysconf(Etc::SC_PAGESIZE) / 1048576.0
      end
    end

    private

    def sample = @last = [ @swapped.call, @clock.call ]

    def swap_rate
      before, at = @last
      short = MIN_WINDOW - (@clock.call - at)
      @pause.call(short) if short.positive?
      sample
      seconds = @last[1] - at
      seconds.positive? ? (@last[0] - before) / seconds : 0.0
    end
  end

  # One job file as read under the queue lock.
  Job = Struct.new(:path, :data, keyword_init: true) do
    def running? = data['state'] == 'running'
    def project = data['project'].to_s
    def remote = data['remote']
    def kind = data['kind'].to_s
    def mem_mb = data['mem_mb'].to_f
    def cpus = data['cpus'].to_f
    def seq = File.basename(path).to_i
    def cancels = data['cancels'].to_i
    def stopping? = !data['cancel'].nil?
    def queued_clock = Time.at(data['queued_at'].to_f).strftime('%H:%M:%S')

    # A job whose queueing process is gone cannot be told to stop.
    def stoppable? = data['restartable'] == true && !stopping? && cancels < MAX_CANCELS && !data['orphaned_at']

    def waited(now) = now - data['queued_at'].to_f
    def stale?(now) = now - (data['seen_at'] || data['queued_at']).to_f > STALE_WAITER

    def label = "#{kind} for #{File.basename(project.delete_suffix('/.git'))}"

    def to_s
      "#{label} (pid #{data['pid']}, #{data['root']}), since #{Time.at(data['started_at'].to_f).strftime('%H:%M:%S')}"
    end
  end

  # Raised in a job that is stopped so a goal's job can run. A SignalException,
  # so whatever stops a job's processes on a signal does it for this too.
  class Preempted < SignalException
    attr_reader :goal

    def initialize(goal = 'a goal')
      @goal = goal
      super('TERM')
    end
  end

  # The queue at one moment: who goes next, who has to wait for what, and who
  # is stopped for the goal. Read under the store's lock; changes nothing.
  class Line
    attr_reader :running, :goals

    def self.read(capacity, now: Time.now.to_f)
      running, waiting = Store.jobs(now: now).partition(&:running?)
      running += [ SuiteLock.outside_suite ].compact if running.none? { |job| job.kind == 'suite' }
      new(running, waiting, last: Store.turns['last'] || {}, goals: QueueGoal.all, links: GoalLinks.load, capacity: capacity, now: now)
    end

    def initialize(running, waiting, last:, goals:, capacity:, now:, links: {})
      @running, @waiting, @last, @goals, @links, @capacity, @now = running, waiting, last, goals, links, capacity, now
    end

    # The user's correction for the job's session counts here as it does in the
    # list of sessions. Without one a job goes by the repo it runs in, which can
    # be another than its session's.
    def goal_of(job) = GoalLinks.of(@goals, session: job.data['session'], repo: job.project, remote: job.remote, links: @links).goal

    # 0 for the highest goal; a job of no goal comes after all of them.
    def rank(job) = @goals.index(goal_of(job)) || @goals.size

    def order = @order ||= @waiting.sort_by { |job| [ rank(job), @last[job.project].to_f, job.seq ] }

    def fits?(job, running = @running) = !over_budget?(job, running) && !(job.kind == 'suite' && running.any? { |other| other.kind == 'suite' })

    # A job larger than the whole budget still runs, alone.
    def over_budget?(job, running = @running)
      running.any? && (running.sum(&:mem_mb) + job.mem_mb > @capacity[:mem_mb] || running.sum(&:cpus) + job.cpus > @capacity[:cpus])
    end

    # The waiting job `mine` may not pass, or nil.
    def ahead(mine)
      order.take_while { |job| job.path != mine.path }.reject { |job| job.stale?(@now) }.find do |job|
        fits?(job) || rank(job) < rank(mine) || (over_budget?(job) && job.waited(@now) >= HOLD_LINE_SECONDS)
      end
    end

    # Why `mine` cannot start now, or nil when it can.
    def why(mine)
      other = ahead(mine)
      return [ "it is the turn of #{other.label}#{" (#{goal_label(other)})" if goal_of(other)}, waiting since #{other.queued_clock}", running_line ].compact.join('; ') if other

      running_line unless fits?(mine)
    end

    # The jobs to stop so that `mine` can start: the lowest goal's first, then
    # the newest, none that does not help, and none at all when stopping every
    # one would not be enough.
    def victims(mine)
      return [] unless goal_of(mine) && ahead(mine).nil?
      # A toolkit that ranks jobs by other rules would take the room for its own.
      return [] if @waiting.any? { |job| !job.data.key?('remote') && !job.stale?(@now) }

      staying = @running.reject(&:stopping?)
      return [] if fits?(mine, staying)

      chosen = []
      staying.select { |job| job.stoppable? && rank(job) > rank(mine) }.sort_by { |job| [ -rank(job), -job.data['started_at'].to_f ] }.each do |job|
        chosen << job
        break if fits?(mine, staying - chosen)
      end
      return [] unless fits?(mine, staying - chosen)

      chosen.reverse.each { |job| chosen -= [ job ] if fits?(mine, staying - (chosen - [ job ])) }
      chosen
    end

    def running_line = @running.empty? ? nil : "running: #{@running.join(', ')}"

    def goal_label(job) = goal_of(job) && "pinned goal #{goal_of(job).name}"

    # What the pinned goals mean for a running job.
    def standing(job)
      return "ran no work yet: waiting for #{job.data['waiting_for']}" if job.data['waiting_for']
      return "stopping for #{job.data['cancel']}" if job.stopping?

      [ goal_label(job), fate(job) ].compact.join('; ')
    end

    def fate(job)
      return "stopped #{job.cancels} times already, so it runs to the end" if job.cancels >= MAX_CANCELS
      return 'runs to the end' unless job.stoppable? && rank(job).positive?

      goal_of(job) ? 'a higher goal may stop it' : 'a pinned goal may stop it'
    end

    def place(job)
      [ goal_label(job), ("stopped #{job.cancels}x for a goal" if job.cancels.positive?), why(job) || 'next to start' ].compact.join('; ')
    end
  end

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

  # The job files, read and written only inside `locked`.
  module Store
    module_function

    def locked
      FileUtils.mkdir_p(SuiteLock.jobs_dir)
      File.open(File.join(SuiteLock.dir, 'jobs.lock'), File::RDWR | File::CREAT, 0o644) do |file|
        deadline = CLOCK.call + STORE_WAIT
        until file.flock(File::LOCK_EX | File::LOCK_NB)
          raise "#{file.path} has been held for #{STORE_WAIT}s" if CLOCK.call > deadline

          sleep 0.02
        end
        yield
      end
    end

    # Creates and locks a job file. The returned handle holds the lock.
    def add(data)
      last = Dir.children(SuiteLock.jobs_dir).map(&:to_i).max.to_i
      seq = [ last, turns['seq'].to_i ].max + 1
      save_turns(turns.merge('seq' => seq))
      path = File.join(SuiteLock.jobs_dir, format('%012d-%d', seq, Process.pid))
      file = File.open(path, File::RDWR | File::CREAT, 0o644)
      file.flock(File::LOCK_EX)
      File.write(path, JSON.generate(data))
      [ path, file ]
    end

    def update(path, changes) = File.write(path, JSON.generate(parse(path).merge(changes)))

    # Every live job, oldest first. A job whose process and worker are gone is
    # removed. An unreadable file that is still locked counts as a small job.
    def jobs(now: Time.now.to_f)
      Dir.children(SuiteLock.jobs_dir).sort.filter_map do |name|
        path = File.join(SuiteLock.jobs_dir, name)
        data = parse(path)
        if held?(path)
          data = { 'state' => 'running', 'kind' => 'unknown job' }.merge(WEIGHTS['docker'].transform_keys(&:to_s)) if data.empty?
        elsif !orphan?(path, data, now)
          FileUtils.rm_f(path)
          next
        end
        Job.new(path: path, data: data)
      end
    end

    def turns = parse(SuiteLock.turns_path)

    def save_turns(data) = File.write(SuiteLock.turns_path, JSON.generate(data))

    def parse(path)
      data = JSON.parse(File.read(path))
      data.is_a?(Hash) ? data : {}
    rescue JSON::ParserError, SystemCallError
      {}
    end

    def read_text(path)
      File.read(path).strip
    rescue SystemCallError
      ''
    end

    def held?(path)
      File.open(path, File::RDWR) { |file| !file.flock(File::LOCK_EX | File::LOCK_NB) }
    rescue Errno::ENOENT
      false
    end

    # A running job whose queueing process was killed while its worker lives.
    def orphan?(path, data, now)
      worker = data['worker'].to_i
      return false unless data['state'] == 'running' && worker.positive? && data['worker_started'] && data['worker_started'] == started(worker)

      update(path, 'orphaned_at' => now) unless data['orphaned_at']
      now - (data['orphaned_at'] || now).to_f < ORPHAN_SECONDS
    end

    # When a pid started, so a reused pid is not taken for the same process.
    def started(pid)
      out, = Open3.capture2({ 'TZ' => 'UTC', 'LC_ALL' => 'C' }, 'ps', '-o', 'lstart=', '-p', pid.to_s, err: File::NULL)
      out.strip.empty? ? nil : out.strip
    rescue SystemCallError
      nil
    end
  end

  # One process's place in the queue, from joining until it is released.
  class Waiter
    def initialize(kind, weight, root, out, health: nil, capacity: nil, cancels: 0)
      @kind, @weight, @root, @out, @cancels = kind, weight, root, out, cancels
      @health, @capacity = health, capacity
    end

    def wait(max_wait)
      @capacity ||= Capacity.read
      join
      ready = false
      waited = 0.0
      polled = CLOCK.call
      reported = nil
      until try_start(waited)
        # Time this process was asleep or stopped is not time spent waiting.
        waited += [ CLOCK.call - polled, STALE_WAITER ].min
        polled = CLOCK.call
        raise WaitExceeded, "waited #{waited.round}s for the machine queue; #{@why}; gave up after #{max_wait.round}s" if waited >= max_wait

        if reported.nil? || waited - reported >= REPORT_EVERY
          @out.puts("[queue] waiting to start #{@kind}: #{@why} (#{waited.round}s so far)")
          reported = waited
        end
        sleep(SuiteLock.poll(waited))
      end
      ready = true
      self
    ensure
      release unless ready
    end

    # The job's own children find the slot in their environment.
    def export
      saved = ENV.to_h.slice(SLOT_ENV, HELD_ENV)
      ENV[SLOT_ENV] = File.basename(@path)
      ENV[HELD_ENV] = '1' if @kind == 'suite'
      SuiteLock.own_slot = @path
      yield
    ensure
      SuiteLock.own_slot = nil
      [ SLOT_ENV, HELD_ENV ].each { |key| ENV[key] = saved[key] }
    end

    def release
      # The note goes first, while suite.lock still keeps another holder's out.
      [ -> { File.write(SuiteLock.holder_path, '') if @suite }, -> { @suite&.close },
        -> { FileUtils.rm_f(@path) if @path }, -> { @file&.close } ].each do |step|
        step.call
      rescue SystemCallError, IOError
        nil
      end
    end

    private

    def join
      @project = project
      data = { 'state' => 'waiting', 'kind' => @kind, 'pid' => Process.pid, 'root' => @root, 'project' => @project,
               'remote' => QueueGoal.origin_id(@project),
               'mem_mb' => @weight[:mem_mb], 'cpus' => @weight[:cpus], 'cancels' => @cancels, 'ranked' => true,
               'session' => ENV.fetch('CLAUDE_CODE_SESSION_ID', nil), 'queued_at' => Time.now.to_f }
      Store.locked { @path, @file = Store.add(data) }
    end

    # A repo's worktrees share its git dir, so they share one turn.
    def project = QueueGoal.repo_id(@root) || @root

    def try_start(waited)
      sick = unhealthy
      Store.locked do
        now = Time.now.to_f
        Store.update(@path, 'seen_at' => now)
        line = Line.read(@capacity, now: now)
        mine = line.order.find { |job| job.path == @path } or raise "the job file #{@path} is gone"
        if (@why = line.why(mine))
          make_room(line, mine) unless sick
          next false
        end
        if sick && (line.running.any? || waited < UNHEALTHY_WAIT)
          @why = [ sick, line.running_line ].compact.join('; ')
          next false
        end
        next false if @kind == 'suite' && !take_suite_lock

        @out.puts("[queue] #{sick}, but nothing else is running; starting #{@kind} anyway") if sick
        start(now)
      end
    end

    def make_room(line, mine)
      line.victims(mine).each do |job|
        Store.update(job.path, 'cancel' => line.goal_of(mine).name)
        @out.puts("[queue] stopping #{job} to make room for #{mine.label} (#{line.goal_label(mine)}); it starts over later")
      end
    end

    def start(now)
      Store.update(@path, 'state' => 'running', 'started_at' => now)
      turns = Store.turns
      Store.save_turns(turns.merge('last' => (turns['last'] || {}).merge(@project => now).max_by(200) { |_, at| at }.to_h))
      true
    end

    def take_suite_lock
      file = File.open(SuiteLock.lock_path, File::RDWR | File::CREAT, 0o644)
      if file.flock(File::LOCK_EX | File::LOCK_NB)
        File.write(SuiteLock.holder_path, "pid #{Process.pid} worktree #{@root} since #{Time.now.utc.strftime('%FT%TZ')}\n")
        return @suite = file
      end

      file.close
      @why = "an older toolkit's suite just took suite.lock"
      false
    end

    # A reading that fails must not stop work: warn once and carry on.
    def unhealthy
      (@health ||= Health.new).problem
    rescue StandardError => e
      @out.puts("[queue] could not read memory (#{e.message}); not checking it") unless @warned
      @warned = true
      nil
    end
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

  # Removes the containers these processes started, which outlive them.
  def remove_containers(pids)
    rows = docker('ps', '-a', '--filter', 'label=cf.owner_pid', '--format', '{{.ID}} {{.Label "cf.owner_pid"}}')
    ids = rows.lines.map(&:split).select { |_id, pid| pids.include?(pid.to_i) }.map(&:first)
    docker('rm', '-f', *ids) unless ids.empty?
  rescue SystemCallError
    nil
  end

  def docker(*args)
    reader, writer = IO.pipe
    pid = Process.spawn('docker', *args, out: writer, err: File::NULL, pgroup: true)
    writer.close
    done = Process.detach(pid)
    signal('KILL', -pid) unless done.join(DOCKER_WAIT)
    reader.read
  ensure
    [ reader, writer ].each { |io| io&.close }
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

exit(SuiteLock.run(ARGV)) if $PROGRAM_NAME == __FILE__
