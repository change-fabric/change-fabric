# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "securerandom"

# HOME isolation for every test process. The cf secret store, the approval
# store and every other ~/.claude path resolve from ENV["HOME"] at call time,
# so a test that forgets its own temp HOME would read and write the real
# one. A LocalStore once rewrote a live approval enrollment that way. Loaded
# before any test file (Rakefile ruby_opts, via git_fixture).
#
# Each test file gets a private root, $TMPDIR/cf-test-<run_id>-<worker>-<file>,
# whose home/ is HOME and whose tmp/ is TMPDIR while that file's tests run.
# The XDG base dirs are unset, so they resolve under that HOME (setting them
# would override the temp HOME a test passes to an installer subprocess).
# Code outside a test (load time, at_exit) sees the process root, the same
# shape with "process" as the file. Tests that set their own temp HOME still
# do, and restore to the root they found.
#
# run_id is <pid>-<8 hex>, made once per run: scripts/test_run.rb makes it and
# passes it down in CF_TEST_RUN_ID; a process started without it makes its
# own. The run report records it, and containers carry it as cf.owner.
# worker is CF_TEST_WORKER, else w<pid>, so two workers of one run never
# share a root.
#
# A child Ruby process of an isolated test (scripts/test_run.rb puts
# -rgit_fixture in RUBYOPT) inherits CF_TEST_ISOLATION_PID naming another
# process. It keeps the environment its test gave it, and only moves HOME
# off the real home if it arrived pointing there.
module HomeFixture
  RUN_ID_VAR = "CF_TEST_RUN_ID"
  OWNER_VAR = "CF_TEST_ISOLATION_PID"
  REAL_HOME_VAR = "CF_TEST_REAL_HOME"
  XDG_VARS = %w[XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME XDG_STATE_HOME].freeze

  REAL_HOME = ENV.fetch(REAL_HOME_VAR) { ENV.fetch("HOME", Dir.home) }
  CHILD = ENV.key?(OWNER_VAR) && ENV[OWNER_VAR] != Process.pid.to_s
  # Whether a test file was started as `ruby test/x_test.rb` rather than by
  # scripts/test_run.rb (which sets the run id first). Read before setup
  # sets the run id below.
  DIRECT = !CHILD && !ENV.key?(RUN_ID_VAR) && $PROGRAM_NAME.end_with?("_test.rb")
  BASE_TMPDIR = Dir.tmpdir

  @roots = []

  def self.new_run_id = "#{Process.pid}-#{SecureRandom.hex(4)}"

  def self.run_id = ENV.fetch(RUN_ID_VAR)

  def self.worker = ENV.fetch("CF_TEST_WORKER") { "w#{Process.pid}" }

  def self.root_for(file, run_id: self.run_id, worker: self.worker, base: BASE_TMPDIR)
    stem = File.basename(file.to_s, ".rb").delete_suffix("_test").gsub(/[^A-Za-z0-9_.-]/, "-")
    File.join(base, "cf-test-#{run_id}-#{worker}-#{stem}")
  end

  # Creates the root for `file` if needed and points HOME and TMPDIR into it.
  # Returns the values it replaced, for leave.
  def self.enter(file)
    root = root_for(file)
    home, tmp = File.join(root, "home"), File.join(root, "tmp")
    unless @roots.include?(root)
      FileUtils.mkdir_p([ home, tmp ])
      @roots << root
    end
    prior = ENV.to_h.slice("HOME", "TMPDIR")
    ENV["HOME"], ENV["TMPDIR"] = home, tmp
    prior
  end

  def self.leave(prior)
    %w[HOME TMPDIR].each { |key| prior.key?(key) ? ENV[key] = prior[key] : ENV.delete(key) }
  end

  def self.cleanup_at_exit
    pid = Process.pid
    at_exit { @roots.each { |root| FileUtils.rm_rf(root) } if Process.pid == pid }
  end

  # The file a test's class is defined in, as TestCaps finds it.
  def self.source_file(test)
    location = Object.const_source_location(test.class.name.to_s) if test.class.name
    location ||= test.method(test.name).source_location if test.respond_to?(test.name)
    location&.first
  end

  # Prepended to Minitest::Test: each test runs inside its file's root.
  module PerTest
    def before_setup
      file = HomeFixture.source_file(self)
      @cf_home_prior = HomeFixture.enter(file) if file
      super
    end

    def after_teardown
      super
    ensure
      HomeFixture.leave(@cf_home_prior) if @cf_home_prior
    end
  end

  if CHILD
    if ENV.fetch("HOME", "").empty? || File.expand_path(ENV.fetch("HOME")) == File.expand_path(REAL_HOME)
      enter(File.basename($PROGRAM_NAME))
      cleanup_at_exit
    end
  elsif !defined?(HOME)
    ENV[RUN_ID_VAR] ||= new_run_id
    ENV[OWNER_VAR] = Process.pid.to_s
    ENV[REAL_HOME_VAR] = REAL_HOME
    # Tools found through the real home keep working without reading it for
    # cf state. DOCKER_CONFIG stays at the real ~/.docker on purpose: its
    # config.json names the credential helper (osxkeychain, desktop) that
    # image pulls need, and a private copy would have none.
    ENV["RBENV_ROOT"] ||= File.join(REAL_HOME, ".rbenv")
    ENV["DOCKER_CONFIG"] ||= File.join(REAL_HOME, ".docker")
    XDG_VARS.each { |name| ENV.delete(name) }
    enter("process")
    HOME = ENV.fetch("HOME")
    cleanup_at_exit
    if DIRECT
      file = $PROGRAM_NAME.sub(%r{\A(?:\./)?}, "")
      warn "cf test: #{file} ran directly; isolation needs scripts/test_run.rb --files #{file}"
    end
    require "minitest"
    Minitest::Test.prepend(PerTest)
  end
end
