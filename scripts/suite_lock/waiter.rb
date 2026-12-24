# frozen_string_literal: true

require 'fileutils'

module SuiteLock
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
end
