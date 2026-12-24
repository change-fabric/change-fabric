# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'

# The job files on disk.
module SuiteLock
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
end
