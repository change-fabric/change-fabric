# frozen_string_literal: true

require "minitest"
require_relative "home_fixture"

# The pollution check. Loaded by git_fixture in every test process (not in a
# child of one). Around each test class it snapshots ENV, the cwd,
# $LOAD_PATH, the temp roots (Dir.tmpdir and HOME, and whether they still
# exist) and, for a file whose manifest entry declares docker, the containers
# labelled cf.owner=<run_id>. A class that leaves any of them changed gets
# one failing result named after its file, and the snapshot is put back so
# the next class starts clean.
#
# The shared system temp dir is not listed: every other process on the
# machine writes there, so its contents prove nothing about this file.
#
# docker is never called for a file without the docker cap (TestCaps decides;
# with no TestCaps loaded, nothing has it). A docker that does not answer
# within DOCKER_BOUND seconds skips the container comparison for the rest of
# the process, with one line on stderr, rather than stalling every class.
module IsolationCheck
  DOCKER_BOUND = 5

  @docker_dead = false

  class << self
    attr_accessor :docker_dead
  end

  module_function

  def snapshot(docker:)
    {
      "ENV" => ENV.to_h,
      "cwd" => Dir.pwd,
      "$LOAD_PATH" => $LOAD_PATH.dup,
      "temp roots" => [ Dir.tmpdir, ENV.fetch("HOME", nil) ].map { |dir| [ dir, dir && File.directory?(dir) ] },
      "containers" => (containers if docker)
    }
  end

  # Human lines for each part of `after` that differs from `before`.
  def changes(before, after)
    before.keys.filter_map do |key|
      next if before[key].nil? || after[key].nil? || before[key] == after[key]

      "#{key} changed: #{describe(key, before[key], after[key])}"
    end
  end

  def describe(key, before, after)
    return "#{before.inspect} -> #{after.inspect}" unless key == "ENV"

    names = (before.keys | after.keys).reject { |name| before[name] == after[name] }.sort
    names.map { |name| "#{name}=#{after.key?(name) ? after[name].inspect : '(unset)'} (was #{before.fetch(name, '(unset)').inspect})" }.join(", ")
  end

  def restore(before)
    ENV.replace(before["ENV"])
    Dir.chdir(before["cwd"]) if File.directory?(before["cwd"])
    $LOAD_PATH.replace(before["$LOAD_PATH"])
  end

  def docker_cap?(file)
    return false unless file && defined?(TestCaps)

    dir = File.dirname(File.expand_path(file))
    File.basename(dir) == "test" && TestCaps.caps_in(dir)[File.basename(file)].to_s.split(",").include?("docker")
  end

  # Sorted container ids carrying this run's owner label, or nil when docker
  # is absent or does not answer in time.
  def containers(run_id: HomeFixture.run_id, bound: DOCKER_BOUND)
    return if docker_dead

    out = bounded([ "docker", "ps", "-aq", "--filter", "label=cf.owner=#{run_id}" ], bound)
    if out.nil?
      self.docker_dead = true
      warn "isolation check: docker did not answer in #{bound}s; container checks are off for this process"
    end
    out&.split&.sort
  end

  # stdout of argv, or nil on a non-zero exit, a missing binary or the bound.
  def bounded(argv, seconds)
    reader, writer = IO.pipe
    pid = Process.spawn(*argv, out: writer, err: File::NULL, in: File::NULL, pgroup: true)
    writer.close
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until (status = Process.wait2(pid, Process::WNOHANG)&.last)
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        Process.kill("KILL", -pid)
        Process.wait2(pid)
        return
      end
      sleep 0.05
    end
    status.success? ? reader.read.to_s : nil
  rescue SystemCallError
    nil
  ensure
    reader&.close
  end

  def failure(klass, file, lines)
    result = Minitest::Result.new("isolation_check")
    result.klass = klass.name.to_s
    result.source_location = [ file.to_s, 1 ]
    result.failures << Minitest::Assertion.new("#{file} left the test process changed:\n  #{lines.join("\n  ")}")
    result
  end

  # Prepended to Minitest::Runnable's singleton class.
  module Suite
    def run_suite(reporter, options = {})
      return super unless self <= Minitest::Test

      file = (Object.const_source_location(name.to_s)&.first if name)
      before = IsolationCheck.snapshot(docker: IsolationCheck.docker_cap?(file))
      result = super
      after = IsolationCheck.snapshot(docker: !before["containers"].nil?)
      lines = IsolationCheck.changes(before, after)
      unless lines.empty?
        IsolationCheck.restore(before)
        reporter.record(IsolationCheck.failure(self, file, lines))
      end
      result
    end
  end
end

Minitest::Runnable.singleton_class.prepend(IsolationCheck::Suite)
