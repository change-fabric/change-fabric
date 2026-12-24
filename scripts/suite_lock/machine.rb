# frozen_string_literal: true

# What this machine can take: its size, and its health right now.
module SuiteLock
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
end
