# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "open3"
require "yaml"
require_relative "git_fixture"
require_relative "../scripts/suite_pass_cache"
require_relative "../scripts/review_stage1"

class SuitePassCacheTest < Minitest::Test
  def setup
    GitFixture.scrub_env! if GitFixture.respond_to?(:scrub_env!)
    @repo = Dir.mktmpdir("spc-repo")
    @store = Dir.mktmpdir("spc-store")
    @saved = ENV.fetch("CF_SUITE_PASS_DIR", nil)
    ENV["CF_SUITE_PASS_DIR"] = @store
    # CI shards this very suite with TEST_SHARD; clear the filters so these
    # tests see a full run, and restore them after.
    @filters = SuitePassCache::FILTER_VARS.to_h { |name| [ name, ENV.delete(name) ] }
    git("init", "-q")
    git("config", "user.email", "t@example.com")
    git("config", "user.name", "t")
    File.write(File.join(@repo, "Gemfile"), "source 'https://rubygems.org'\n")
    File.write(File.join(@repo, "Rakefile"), "require 'rake/testtask'\nRake::TestTask.new\n")
    git("add", "-A")
    git("commit", "-qm", "init")
  end

  def teardown
    ENV["CF_SUITE_PASS_DIR"] = @saved
    @filters.each { |name, value| ENV[name] = value }
    FileUtils.rm_rf([ @repo, @store ])
  end

  def git(*args)
    out, status = Open3.capture2e("git", "-C", @repo, *args)
    raise out unless status.success?

    out.strip
  end

  def head_tree = git("rev-parse", "HEAD^{tree}")

  def test_records_and_hits_a_clean_tree
    refute SuitePassCache.hit?(@repo, head_tree)
    assert SuitePassCache.record(@repo, head_tree)
    assert SuitePassCache.hit?(@repo, head_tree)
  end

def test_the_tree_captured_before_a_run_records_for_the_hook_to_hit
  File.write(File.join(@repo, "new.rb"), "1\n")
  git("add", "-A")
  tested = SuitePassCache.index_tree(@repo)
  assert_equal git("write-tree"), tested
  assert SuitePassCache.record(@repo, tested)
  assert SuitePassCache.hit?(@repo, git("write-tree"))
end

def test_a_change_staged_during_the_run_cannot_borrow_the_pass
  tested = SuitePassCache.index_tree(@repo)
  File.write(File.join(@repo, "late.rb"), "1\n")
  git("add", "-A")
  refute SuitePassCache.record(@repo, tested)
  refute SuitePassCache.hit?(@repo, git("write-tree"))
end

  def test_rake_test_enhancement_records_after_a_green_run
    FileUtils.mkdir_p(File.join(@repo, "test"))
    FileUtils.mkdir_p(File.join(@repo, "scripts"))
    File.write(File.join(@repo, "test", "ok_test.rb"), "require 'minitest/autorun'\nclass OkTest < Minitest::Test; def test_ok = assert(true); end\n")
    %w[git_fixture.rb home_fixture.rb hang_watchdog.rb run_report.rb test_caps.rb].each { |f| FileUtils.cp(File.expand_path(f, __dir__), File.join(@repo, "test", f)) }
    File.write(File.join(@repo, "test", "manifest.yml"), { "ok_test.rb" => { "system" => "shared", "resources" => [ "pure" ], "lane" => "parallel", "weight_s" => 1, "covers" => [] } }.to_yaml)
    %w[suite_pass_cache.rb test_run.rb test_manifest.rb changed_tests.rb test_shards.rb].each do |f|
      FileUtils.cp(File.expand_path("../scripts/#{f}", __dir__), File.join(@repo, "scripts", f))
    end
    FileUtils.cp(File.expand_path("skip_allowlist.yml", __dir__), File.join(@repo, "test", "skip_allowlist.yml"))
    FileUtils.cp(File.expand_path("../Rakefile", __dir__), File.join(@repo, "Rakefile"))
    git("add", "-A")
    env = { "CF_SUITE_PASS_DIR" => @store }
    env["CI"] = nil
    out, status = Open3.capture2e(env, "rake", "test", chdir: @repo)
    assert status.success?, out
    assert SuitePassCache.hit?(@repo, git("write-tree"))
  end

  def test_a_dirty_working_tree_never_records
    File.write(File.join(@repo, "Gemfile"), "# edited\n")
    refute SuitePassCache.record(@repo, head_tree)
    refute SuitePassCache.hit?(@repo, head_tree)
  end

  def test_an_untracked_file_never_records
    File.write(File.join(@repo, "extra.rb"), "1\n")
    refute SuitePassCache.record(@repo, head_tree)
  end

  def test_a_hit_ignores_the_dirty_working_tree
    SuitePassCache.record(@repo, head_tree)
    File.write(File.join(@repo, "Gemfile"), "# edited\n")
    assert SuitePassCache.hit?(@repo, head_tree)
  end

  def test_staged_tree_keys_differ_from_head
    SuitePassCache.record(@repo, head_tree)
    File.write(File.join(@repo, "a.rb"), "1\n")
    git("add", "a.rb")
    refute SuitePassCache.hit?(@repo, git("write-tree"))
  end

  def test_rejects_a_non_tree_argument
    refute SuitePassCache.hit?(@repo, "HEAD")
    refute SuitePassCache.record(@repo, "")
  end

  # Stage 1 runs the rake suite once, records it, then skips it for the same tree.
  def test_stage1_skips_the_rake_suite_for_a_passed_tree
    calls = []
    runner = lambda do |command, _root, _timeout, _env = nil|
      calls << command
      ChangeProcess::Result.new(status: :pass, output: "", exit_code: 0, timed_out: false)
    end
    run = -> { ReviewStage1.run(@repo, runner: runner, cache: SuitePassCache, files: []) }
    run.call
    assert_equal 1, calls.count("bundle exec rake test")
    report = run.call
    assert_equal 1, calls.count("bundle exec rake test")
    row = report.results.find { |r| r.id == "tests" }
    assert_equal "passed", row.status
  end

  def test_stage1_without_a_cache_always_runs
    calls = []
    runner = lambda do |command, _root, _timeout, _env = nil|
      calls << command
      ChangeProcess::Result.new(status: :pass, output: "", exit_code: 0, timed_out: false)
    end
    SuitePassCache.record(@repo, head_tree)
    ReviewStage1.run(@repo, runner: runner, files: [])
    assert_equal 1, calls.count("bundle exec rake test")
  end

  def test_a_sharded_run_neither_records_nor_hits
    SuitePassCache.record(@repo, head_tree)
    ENV["TEST_SHARD"] = "1/4"
    refute SuitePassCache.hit?(@repo, head_tree)
    FileUtils.rm_rf(Dir.glob(File.join(@store, "*")))
    refute SuitePassCache.record(@repo, head_tree)
  end

  def test_a_lane_entry_named_rake_never_uses_the_cache
    run = ReviewStage1::Run.new(@repo, cache: SuitePassCache)
    lane = { name: "rake", run: "bundle exec rake test", env: {} }
    manifest = { name: "rake", run: "bundle exec rake test" }
    refute run.send(:manifest_rake?, lane)
    refute run.send(:manifest_rake?, { name: "rake", run: "make check" })
    assert run.send(:manifest_rake?, manifest)
  end
end
