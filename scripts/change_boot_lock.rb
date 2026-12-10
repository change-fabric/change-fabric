# frozen_string_literal: true

require 'uri'

# One machine-wide lock per host port a boot serves on. boot.up binds a fixed
# port named in the project's config, so two gates on one machine that boot at
# once collide: the second boot fails to bind, its health check passes against
# the first gate's server, and its lanes then hit a server that the first gate
# tears down mid-run (ERR_CONNECTION_REFUSED, a false FAIL). Holding this lock
# from boot.up through boot.down makes the second gate wait, bounded, for the
# first to finish instead.
module ChangeBootLock
  DEFAULT_WAIT_SECONDS = 1800
  POLL_SECONDS = 1
  # Machine-wide on purpose: Dir.tmpdir differs per agent session, so a lock
  # there would not stop two sessions from booting on the same port.
  LOCK_DIR = "/tmp"

  class Timeout < StandardError; end

  module_function

  # The port the boot serves on: the health URL's (a host poll), else the
  # target URL's. nil when neither names one, and then nothing is locked.
  def port(boot)
    [ boot.health_url, boot.target_url ].each do |url|
      next if url.to_s.empty?

      found = URI.parse(url).port
      return found if found
    rescue URI::InvalidURIError
      next
    end
    nil
  end

  def path(port, dir: LOCK_DIR) = File.join(dir, "cf-change-boot-port-#{port}.lock")

  def wait_seconds
    Integer(ENV.fetch('CF_CHANGE_BOOT_LOCK_WAIT', DEFAULT_WAIT_SECONDS))
  rescue ArgumentError
    DEFAULT_WAIT_SECONDS
  end

  # Yields while holding the exclusive lock for `port`; nil port yields at once.
  # Raises Timeout after `wait` seconds without the lock.
  def hold(port, wait: wait_seconds, dir: LOCK_DIR, log: nil)
    return yield if port.nil?

    File.open(path(port, dir: dir), File::RDWR | File::CREAT, 0o644) do |file|
      acquire(file, port, wait, log)
      yield
    ensure
      file.flock(File::LOCK_UN)
    end
  end

  def acquire(file, port, wait, log)
    return if file.flock(File::LOCK_EX | File::LOCK_NB)

    log&.call("[change] port #{port} is held by another gate on this machine; waiting up to #{wait}s")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
    until file.flock(File::LOCK_EX | File::LOCK_NB)
      raise Timeout, "port #{port} still held by another gate after #{wait}s" if
        Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep POLL_SECONDS
    end
  end
end
