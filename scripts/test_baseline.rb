#!/usr/bin/env ruby
# frozen_string_literal: true

require 'etc'
require 'fileutils'
require 'English'
require 'json'
require 'rbconfig'
require 'open3'
require 'socket'
require 'tmpdir'
require_relative 'suite_lock'

# One baseline timing run: `rake test` behind the suite lock with CF_RUN_REPORT
# set, recorded with its provenance (head, tree, Ruby, minitest, OS, CPUs,
# Docker server) and the per-file report into
# ~/.claude/cf/state/baseline/<host>-<sha>-<n>.json. Read only by humans and
# BASELINE.md; nothing gates on it.
#
# Two waits are recorded apart: gate_wait_s is the resource gate check
# (scripts/resource_gate.rb, RAM and disk floors) before the run, with its exit
# status; lock_wait_s is the wait for the machine-wide suite lock. The run
# goes ahead whatever the gate says: a baseline observes, it does not gate.
#
#   ruby scripts/test_baseline.rb      exit status is the suite's
module TestBaseline
  module_function

  def dir = ENV.fetch('CF_BASELINE_DIR', File.join(Dir.home, '.claude', 'cf', 'state', 'baseline'))

  # A provenance read that doesn't answer in `timeout` seconds (a hung Docker
  # daemon, say) is killed and recorded as nil rather than stalling the run.
  def capture(*cmd, chdir:, timeout: 10)
    Open3.popen2(*cmd, chdir: chdir, err: File::NULL, pgroup: true) do |stdin, stdout, waiter|
      stdin.close
      reader = Thread.new { stdout.read }
      unless waiter.join(timeout)
        Process.kill('KILL', -waiter.pid)
        return nil
      end
      waiter.value.success? ? reader.value.strip : nil
    end
  rescue SystemCallError
    nil
  end

  def provenance(root)
    { 'head' => capture('git', 'rev-parse', 'HEAD', chdir: root), 'tree' => capture('git', 'rev-parse', 'HEAD^{tree}', chdir: root),
      'dirty' => !capture('git', 'status', '--porcelain', chdir: root).to_s.empty?,
      'ruby' => RUBY_DESCRIPTION, 'minitest' => capture('bundle', 'exec', 'ruby', '-e', 'require "minitest"; print Minitest::VERSION', chdir: root),
      'os' => capture('uname', '-sr', chdir: root), 'arch' => capture('uname', '-m', chdir: root), 'cpus' => Etc.nprocessors,
      'docker_server' => capture('docker', 'version', '--format', '{{.Server.Version}}', chdir: root) }
  end

  # The first unused <host>-<sha>-<n>.json, so repeated runs at one head never overwrite.
  def path_for(dir, host, sha)
    n = 1
    n += 1 while File.exist?(File.join(dir, "#{host}-#{sha[0, 12]}-#{n}.json"))
    File.join(dir, "#{host}-#{sha[0, 12]}-#{n}.json")
  end

  def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # [seconds, exit status] of the resource gate check.
  def gate(root)
    started = clock
    ok = system(RbConfig.ruby, File.join(root, 'scripts/resource_gate.rb'), 'check', '--json', '--project', root,
                chdir: root, out: File::NULL, err: File::NULL)
    [ (clock - started).round(3), ok.nil? ? nil : $CHILD_STATUS.exitstatus ]
  end

  def run(root, gate: method(:gate), lock: SuiteLock.method(:with_lock), suite: nil)
    record = provenance(root)
    record['gate_wait_s'], record['gate_exit'] = gate.call(root)
    Dir.mktmpdir do |tmp|
      report = File.join(tmp, 'run.jsonl')
      suite ||= ->(env) { SuiteLock.command([ env, 'bundle', 'exec', 'rake', 'test' ], chdir: root).zero? }
      asked = clock
      status = lock.call(root: root) do
        record['lock_wait_s'] = (clock - asked).round(3)
        started = clock
        ok = suite.call({ 'CF_RUN_REPORT' => report })
        record['wall_s'] = (clock - started).round(3)
        ok
      end
      record['passed'] = status ? true : false
      record['files'] = File.file?(report) ? File.readlines(report).map { |line| JSON.parse(line) } : []
    end
    FileUtils.mkdir_p(dir)
    path = path_for(dir, Socket.gethostname.split('.').first, record['head'].to_s)
    File.write(path, "#{JSON.pretty_generate(record)}\n")
    puts "[test-baseline] #{record['passed'] ? 'pass' : 'FAIL'} in #{record['wall_s']}s " \
         "(gate wait #{record['gate_wait_s']}s, lock wait #{record['lock_wait_s']}s): #{path}"
    path
  end
end

if $PROGRAM_NAME == __FILE__
  path = TestBaseline.run(File.expand_path('..', __dir__))
  exit(JSON.parse(File.read(path))['passed'] ? 0 : 1)
end
