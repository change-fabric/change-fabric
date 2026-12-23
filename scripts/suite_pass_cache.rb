#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'open3'

# A pass marker per git tree, so a tree whose full suite already ran green is
# not run again by the pre-commit hook or the stage 1 push gate.
#
# The key is the tree hash plus the Ruby build and the tree's Gemfile.lock
# blob: the pre-commit hook passes the staged tree (`git write-tree`), the push
# gate the pushed commit's tree. The working directory never enters the key,
# so an unstaged edit cannot borrow a pass. A marker is written only after a
# full green run whose working tree held exactly that tree (see clean?).
#
#   ruby scripts/suite_pass_cache.rb hit TREE      exit 0 on a pass, 1 otherwise
#   ruby scripts/suite_pass_cache.rb record TREE   writes the marker if clean
module SuitePassCache
  DEFAULT_DIR = File.join(Dir.home, '.claude', 'cf', 'state', 'suite-pass')
  # Variables that narrow a rake test run to part of the suite. While any is
  # set, a run is partial: it neither records a marker nor reuses one.
  FILTER_VARS = %w[TEST_SHARD TEST TESTOPTS TESTOPT TEST_OPTS TEST_OPT N].freeze

  # A project's own suite (`npm test`) can depend on more than its tree, so its
  # pass is reused for a day at most, and only while nothing below has changed
  # (see project_key). What cannot be checked is never reused.
  PROJECT_MAX_AGE = 24 * 3600
  # Every variable counts except these, which say where and in which session a
  # command runs: the shell's own, the terminal's, the agent's and the queue's.
  IGNORED_VARS = /\A(?:PWD|OLDPWD|SHLVL|_|TERM\w*|TMPDIR|CLAUDE\w*|CF_QUEUE_\w+|CF_SUITE_\w+)\z/
  INSTALL_RECORDS = %w[.package-lock.json .modules.yaml .yarn-state.yml .yarn-integrity].freeze
  LOCKFILES = %w[package-lock.json npm-shrinkwrap.json pnpm-lock.yaml yarn.lock bun.lock bun.lockb].freeze
  # Ignored folders and files a test run writes and does not read back as input.
  RUN_OUTPUT = /\A(?:coverage|\.nyc_output|test-results|playwright-report|\.turbo|\.cache|\.vite|\.vitest|\.eslintcache|\.DS_Store|.*\.log|.*\.tsbuildinfo)\z/

  module_function

  def dir = ENV.fetch('CF_SUITE_PASS_DIR', DEFAULT_DIR)

  def key(root, tree)
    lock = git(root, 'rev-parse', "#{tree}:Gemfile.lock") || 'none'
    Digest::SHA256.hexdigest([ tree, RUBY_DESCRIPTION, lock ].join("\n"))
  end

  def hit?(root, tree)
    return false unless tree_id?(tree) && full_run?

    File.file?(File.join(dir, key(root, tree)))
  end

  # Records a pass for `tree` only when the working directory the suite just
  # ran in matched it exactly: no tracked change against the tree and no
  # untracked file. Returns true when a marker was written.
  def record(root, tree)
    return false unless tree_id?(tree) && full_run? && clean?(root, tree)

    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, key(root, tree)), "#{tree}\n")
    true
  end

  # The key of a project suite's pass, or nil when no pass may be reused or
  # recorded: a tree that is not exactly what is checked out, a submodule, tools
  # that do not say their version, or packages with no record of the install.
  def project_key(root, tree, command)
    return unless tree_id?(tree) && full_run? && clean?(root, tree)
    return if reaches_outside?(root)

    versions = [ 'node', command.split.first ].uniq.map { |tool| version(root, tool) or return }
    ignored = ignored_state(root) or return
    vars = ENV.to_h.reject { |name, _value| name.match?(IGNORED_VARS) }.sort
    Digest::SHA256.hexdigest([ 'project', tree, command, versions, ignored, vars ].inspect)
  rescue SystemCallError
    nil
  end

  # A submodule, or a tracked link to a folder elsewhere: git sees neither's
  # files.
  def reaches_outside?(root)
    git(root, '-c', 'core.quotePath=false', 'ls-files', '--stage').to_s.each_line(chomp: true).any? do |line|
      mode, path = line.split(' ', 2).first, line.split("\t", 2).last
      next mode == '160000' unless mode == '120000'

      full = File.join(root, path)
      File.directory?(full) && !File.realpath(full).start_with?("#{File.realpath(root)}/")
    end
  end

  def project_hit?(key)
    File.file?(File.join(dir, key)) && (0...PROJECT_MAX_AGE).cover?(Time.now - File.mtime(File.join(dir, key)))
  end

  # `key` is from before the run: a change made while it ran records nothing.
  def record_project(key, root, tree, command)
    return false unless project_key(root, tree, command) == key

    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, key), "#{tree}\n")
    true
  rescue SystemCallError
    false
  end

  def version(root, tool)
    out, status = Open3.capture2e(tool, '--version', chdir: root)
    out.strip if status.success? && !out.strip.empty?
  end

  # Files git ignores (local settings, built packages) change what a suite does
  # without changing the tree. Each counts by path, size and time; an installed
  # package folder counts by its install record. nil when no folder has one.
  def ignored_state(root)
    state = []
    installs = []
    listing = git(root, '-c', 'core.quotePath=false', 'ls-files', '-z', '--others', '--ignored', '--exclude-standard', '--directory') or return
    pending = listing.split("\0").map { |path| path.chomp('/') }
    while (path = pending.shift)
      name = File.basename(path)
      next if name.match?(RUN_OUTPUT)

      full = File.join(root, path)
      stat = File.lstat(full)
      if name == 'node_modules'
        records = INSTALL_RECORDS.map { |record| file_digest(File.join(full, record)) }
        # A workspace's folder has no record of its own; a separate install does.
        return if records.none? && LOCKFILES.any? { |lock| File.file?(File.join(File.dirname(full), lock)) }

        installs << [ path, records ]
      elsif stat.symlink? && File.directory?(full)
        return
      elsif stat.directory?
        pending.concat(Dir.children(full).map { |child| File.join(path, child) })
      else
        stat = File.stat(full) if stat.symlink? && File.exist?(full)
        state << [ path, stat.size, stat.mtime.to_r ]
      end
    end
    return if installs.any? && installs.none? { |_path, records| records.any? }

    [ state.sort_by(&:first), installs.sort_by(&:first) ]
  end

  def file_digest(path) = File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil

  # The index tree (`git write-tree`), or nil. The Rakefile captures it BEFORE
  # the suite runs and later passes it to `record`, so a change staged while
  # the suite ran cannot borrow the pass: record's clean? check compares the
  # working tree to this original tree, not to the later index.
  def index_tree(root) = git(root, 'write-tree')

  def clean?(root, tree)
    tracked = system('git', '-C', root, 'diff', '--quiet', tree, '--', out: File::NULL, err: File::NULL)
    # A file marked assume-unchanged or left out of a sparse checkout differs
    # without showing in any diff.
    tracked && git(root, 'ls-files', '--others', '--exclude-standard').to_s.empty? &&
      !git(root, 'ls-files', '-v').to_s.match?(/^[a-zS] /)
  end

  def full_run? = FILTER_VARS.none? { |name| !ENV.fetch(name, '').empty? }

  def tree_id?(tree) = tree.to_s.match?(/\A\h{40,64}\z/)

  def git(root, *args)
    out, status = Open3.capture2e('git', '-C', root, *args)
    status.success? ? out.strip : nil
  rescue SystemCallError
    nil
  end
end

if $PROGRAM_NAME == __FILE__
  action, tree = ARGV
  root = Dir.pwd
  case action
  when 'hit' then exit(SuitePassCache.hit?(root, tree) ? 0 : 1)
  when 'record' then exit(SuitePassCache.record(root, tree) ? 0 : 1)
  else
    warn 'usage: suite_pass_cache.rb hit|record TREE'
    exit 2
  end
end
