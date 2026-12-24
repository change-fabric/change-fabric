# frozen_string_literal: true

# The queue as one process sees it: who runs, who is next, and why. It only
# decides from what it is given, so every rule can be tested without a process.
module SuiteLock
  # One job file as read under the queue lock.
  Job = Struct.new(:path, :data, keyword_init: true) do
    def running? = data['state'] == 'running'
    def project = data['project'].to_s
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
    def goal_of(job) = GoalLinks.of(@goals, session: job.data['session'], repo: job.project, links: @links).goal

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
      return [] if @waiting.any? { |job| !job.data.key?('session') && !job.stale?(@now) }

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
end
