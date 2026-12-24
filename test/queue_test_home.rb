# frozen_string_literal: true

require "fileutils"
require "stringio"
require "tmpdir"
require_relative "../scripts/suite_lock"
require_relative "../scripts/machine_queue"

# A machine queue and goal list of the test's own, in a temporary folder.
module QueueTestHome
  ENV_KEYS = [ "PATH", "CF_SUITE_LOCK_DIR", "CF_SUITE_LOCK_POLL", "CF_QUEUE_MEM_MB", "CF_QUEUE_CPUS", "CI", "CF_SUITE_LOCK_MAX_WAIT",
               SuiteLock::HELD_ENV, SuiteLock::SLOT_ENV ].freeze

  def setup
    @dir = Dir.mktmpdir("suite-lock")
    @saved = ENV.to_h.slice(*ENV_KEYS)
    ENV["CF_SUITE_LOCK_DIR"] = @dir
    ENV["CF_SUITE_LOCK_POLL"] = "0.05"
    [ "CI", SuiteLock::HELD_ENV, SuiteLock::SLOT_ENV ].each { |key| ENV.delete(key) }
    ENV["CF_QUEUE_MEM_MB"] = "8000"
    ENV["CF_QUEUE_CPUS"] = "6"
    @holders = []
    # The queue's display asks for the live sessions; never the real ones here.
    FileUtils.mkdir_p(File.join(@dir, "bin"))
    File.write(File.join(@dir, "bin", "claude"), "#!/bin/sh\nexit 1\n", perm: 0o755)
    ENV["PATH"] = "#{File.join(@dir, 'bin')}:#{ENV.fetch('PATH')}"
  end

  def teardown
    (@repos || []).each { |r| FileUtils.rm_rf(r) }
    @holders.each do |io|
      Process.kill("TERM", io.pid)
      io.close
    rescue SystemCallError
      nil
    end
    ENV_KEYS.each { |k| ENV.delete(k) }
    @saved.each { |k, v| ENV[k] = v }
    FileUtils.rm_rf(@dir)
  end

  def repo(name)
    path = File.join(@dir, name)
    assert system("git", "init", "-q", path)
    path
  end

  def pin(*repos) = QueueGoal.set("ship it", repos)

  def queue_cli(*args)
    out, err = StringIO.new, StringIO.new
    [ MachineQueue.main(args, out: out, err: err), out.string + err.string ]
  end
end
