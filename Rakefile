# frozen_string_literal: true

require 'rake/testtask'

Rake::TestTask.new(:test) do |t|
  # TEST_SHARD=2/4 runs one CI shard's files (scripts/test_shards.rb picks
  # them); unset, every file runs, as it always has.
  if (shard = ENV.fetch('TEST_SHARD', '')).empty?
    t.pattern = 'test/*_test.rb'
  else
    require_relative 'scripts/test_shards'
    t.pattern = nil
    t.test_files = TestShards.for_spec(shard)
  end
  t.warning = true
  # Loaded before any test file, so a suite run started from a git hook (which
  # exports GIT_DIR) cannot let a temp-dir fixture write into the real repo,
  # even in a test file that forgot to require test_helpers. run_report writes
  # a JSON line per test file when CF_RUN_REPORT names a path.
  t.ruby_opts = %w[-Itest -rgit_fixture -rhang_watchdog -rrun_report]
end

# A green full run records a pass for the tree the suite STARTED on (captured
# here, at load, before any test runs), so the pre-commit hook and the stage 1
# push gate reuse it. Staging a change mid-run makes the checkout differ from
# that tree, so scripts/suite_pass_cache.rb refuses to record. Skipped in CI.
unless ENV.key?('CI')
  require_relative 'scripts/suite_pass_cache'
  tested_tree = SuitePassCache.index_tree(__dir__)
  Rake::Task[:test].enhance { SuitePassCache.record(__dir__, tested_tree) if tested_tree }
end

namespace :test do
  desc 'Full suite behind the machine-wide suite lock (scripts/suite_lock.rb)'
  task :locked do
    sh 'ruby', 'scripts/suite_lock.rb', '--', 'bundle', 'exec', 'rake', 'test'
  end
end

namespace :hooks do
  desc 'Point git at the repo-tracked hooks (runs the CHANGE.md schema drift check pre-commit)'
  task :install do
    sh 'git config core.hooksPath .githooks'
    puts 'git hooks enabled: core.hooksPath -> .githooks'
  end
end

task default: :test
