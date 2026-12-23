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
  # A project's own suite (`npm test`) can depend on more than its tree, so its
  # pass is reused for a day at most, and only by the same command, tools,
  # installed packages, ignored settings files and variables (see project_key).
  PROJECT_MAX_AGE = 24 * 3600
  PROJECT_VARS = %w[NODE_ENV NODE_OPTIONS CI DATABASE_URL].freeze
  INSTALL_RECORDS = %w[node_modules/.package-lock.json node_modules/.modules.yaml node_modules/.yarn-state.yml
                       node_modules/.yarn-integrity .pnp.cjs].freeze

  FILTER_VARS = %w[TEST_SHARD TEST TESTOPTS TESTOPT TEST_OPTS TEST_OPT N].freeze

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
  # recorded: a tree that is not exactly what is checked out, or tools that do
  # not say their version. Taken before the run and again to record it, so a
  # change made while the suite ran records nothing.
  def project_key(root, tree, command)
    return unless tree_id?(tree) && full_run? && clean?(root, tree)

    versions = [ 'node', command.split.first ].uniq.map { |tool| version(root, tool) or return }
    installed = INSTALL_RECORDS.map { |path| file_digest(File.join(root, path)) }
    vars = PROJECT_VARS.map { |name| ENV.fetch(name, nil) }
    Digest::SHA256.hexdigest([ 'project', tree, command, versions, installed, settings_files(root), vars ].inspect)
  end

  def project_hit?(key)
    path = File.join(dir, key)
    File.file?(path) && Time.now - File.mtime(path) < PROJECT_MAX_AGE
  end

  def record_project(key, root, tree, command)
    return false unless project_key(root, tree, command) == key

    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, key), "#{tree}\n")
    true
  end

  def version(root, tool)
    out, status = Open3.capture2e(tool, '--version', chdir: root)
    out.strip if status.success? && !out.strip.empty?
  rescue SystemCallError
    nil
  end

  # Settings files git ignores (.env and the like) change what a suite does
  # without changing the tree. Only a digest of them enters the key.
  def settings_files(root)
    ignored = git(root, 'ls-files', '--others', '--ignored', '--exclude-standard', '--directory').to_s.lines(chomp: true)
    ignored.select { |path| File.basename(path).match?(/\A\.env|\.local(\.|\z)/) }.sort.map { |path| [ path, file_digest(File.join(root, path)) ] }
  end

  def file_digest(path) = File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil

  # The index tree (`git write-tree`), or nil. The Rakefile captures it BEFORE
  # the suite runs and later passes it to `record`, so a change staged while
  # the suite ran cannot borrow the pass: record's clean? check compares the
  # working tree to this original tree, not to the later index.
  def index_tree(root) = git(root, 'write-tree')

  def clean?(root, tree)
    tracked = system('git', '-C', root, 'diff', '--quiet', tree, '--', out: File::NULL, err: File::NULL)
    tracked && git(root, 'ls-files', '--others', '--exclude-standard').to_s.empty?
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
