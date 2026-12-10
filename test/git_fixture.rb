# frozen_string_literal: true

require "open3"
require_relative "home_fixture"

# Git-environment isolation for tests that build throwaway repos in temp dirs.
#
# Git locates a repository from environment variables before it looks at the
# working directory, so GIT_DIR (and friends) beat both `git -C <tmpdir>` and
# Dir.chdir. Git also sets those variables when it invokes a hook, and the
# hook's children inherit them: run `bundle exec rake test` from
# .githooks/pre-commit and every fixture that means to write to its own temp
# repo writes to the real one instead. That is how a fixture's
# `git config --local remote.origin.url` and `git config user.name` once
# overwrote this repo's actual origin and identity.
#
# Two defenses live here, because they cover different call sites:
#
#   scrub_env! clears the variables from this process, which is the only thing
#   that helps when the git call is made by the code under test rather than by
#   the fixture (BranchClassify, SkillInject's repo-root lookup, HistoryScrub's
#   preflight all shell out to git themselves).
#
#   CLEAN_ENV overrides them per subprocess, so a fixture's own git calls are
#   isolated even if something re-sets the variables mid-run.
module GitFixture
  # Every variable git consults to locate a repository, index, or object store.
  LOCATION_VARS = %w[
    GIT_DIR
    GIT_WORK_TREE
    GIT_INDEX_FILE
    GIT_OBJECT_DIRECTORY
    GIT_ALTERNATE_OBJECT_DIRECTORIES
    GIT_COMMON_DIR
    GIT_NAMESPACE
    GIT_CEILING_DIRECTORIES
    GIT_DISCOVERY_ACROSS_FILESYSTEM
  ].freeze

  # Passed to every fixture git subprocess: unset the location vars (nil means
  # "remove from the child's environment"), and read neither the developer's
  # global gitconfig nor the machine's system one, so a fixture repo never
  # picks up an unrelated failure from whoever happens to run the suite.
  CLEAN_ENV = LOCATION_VARS.to_h { |name| [ name, nil ] }
                           .merge("GIT_CONFIG_GLOBAL" => File::NULL,
                                  "GIT_CONFIG_SYSTEM" => File::NULL)
                           .freeze

  # Since git 2.47 a commit, merge or fetch starts `git maintenance run
  # --auto --detach`, which outlives the git call that spawned it and takes
  # .git/objects/maintenance.lock. A test that removes its temp repo right
  # after a commit can then list the lock and find it gone when it unlinks it
  # (Errno::ENOENT from FileUtils). Turned off for every git this process or
  # its children run, fixture or code under test.
  QUIET_MAINTENANCE = { "maintenance.auto" => "false", "gc.auto" => "0" }.freeze

  module_function

  # Appends QUIET_MAINTENANCE to GIT_CONFIG_COUNT, keeping any entries the
  # caller already set.
  def quiet_maintenance!(env = ENV)
    count = env.fetch("GIT_CONFIG_COUNT", "0").to_i
    QUIET_MAINTENANCE.each_with_index do |(key, value), offset|
      env["GIT_CONFIG_KEY_#{count + offset}"] = key
      env["GIT_CONFIG_VALUE_#{count + offset}"] = value
    end
    env["GIT_CONFIG_COUNT"] = (count + QUIET_MAINTENANCE.size).to_s
  end

  # Removes inherited location vars from this test process, once, at load.
  def scrub_env!
    LOCATION_VARS.each { |name| ENV.delete(name) }
  end

  # Runs git inside an existing fixture repo. Returns combined output; raises
  # on failure, so a broken fixture surfaces as an error rather than as a
  # confusing assertion further down.
  def git(dir, *args)
    run("-C", dir.to_s, *args, label: "git #{args.join(' ')} in #{dir}")
  end

  # Creates a fixture repo at dir. Separate from #git because `git init` takes
  # its target as an argument rather than through -C.
  def git_init(dir, *args)
    run("init", "-q", *args, dir.to_s, label: "git init #{dir}")
  end

  def run(*argv, label:)
    out, status = Open3.capture2e(CLEAN_ENV, "git", *argv)
    raise "#{label} failed: #{out}" unless status.success?

    out
  end
end

# A child Ruby process of an isolated test (RUBYOPT=-rgit_fixture from
# scripts/test_run.rb) keeps the environment its test built: a test that hands
# a hook GIT_DIR on purpose must not have it scrubbed, and the parent already
# set the rest.
unless HomeFixture::CHILD
  GitFixture.scrub_env!
  GitFixture.quiet_maintenance!

  # Hooks run by tests inherit the real HOME; point the guard event log at a
  # throwaway file so a test run never appends to ~/.claude/cf/state.
  require "tmpdir"
  ENV["CF_GUARD_EVENTS_PATH"] ||= File.join(Dir.mktmpdir("cf-guard-events"), "guard_events.jsonl")

  # After each test class, fails the run if the class left ENV, cwd,
  # $LOAD_PATH, the temp roots or its run's containers changed.
  require_relative "isolation_check"
end
