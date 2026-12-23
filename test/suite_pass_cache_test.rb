# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "open3"
require "yaml"
require "json"
require "fileutils"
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

  # --- another project's own suite ---

  def npm_project
    File.delete(File.join(@repo, "Gemfile"), File.join(@repo, "Rakefile"))
    File.write(File.join(@repo, "package.json"), JSON.generate("scripts" => { "test" => "vitest" }))
    File.write(File.join(@repo, ".gitignore"), "node_modules\n*.local\nconf/\ndist/\ncoverage/\n")
    FileUtils.mkdir_p(File.join(@repo, "node_modules"))
    File.write(File.join(@repo, "node_modules", ".package-lock.json"), "1")
    git("add", "-A")
    git("commit", "-qm", "npm")
    bin = File.join(@store, "bin")
    FileUtils.mkdir_p(bin)
    %w[node npm].each { |tool| File.write(File.join(bin, tool), "#!/bin/sh\necho ${#{tool.upcase}_FAKE:-1}\n", perm: 0o755) }
    path = ENV.fetch("PATH")
    ENV["PATH"] = "#{bin}:#{path}"
    yield
  ensure
    ENV["PATH"] = path if path
  end

  # Runs the push gate and says whether the suite really ran.
  def npm_test_ran?(status: 0, during: nil, lock: nil)
    ran = false
    done = Struct.new(:exit_code, :output, :timed_out) { def success? = exit_code.zero? }
    runner = lambda do |command, *|
      next done.new(0, "", false) unless command == "npm test"

      ran = true
      during&.call
      done.new(status, "", false)
    end
    ReviewStage1::Run.new(@repo, runner: runner, cache: SuitePassCache, lock: lock, files: []).call
    ran
  end

  def test_opening_the_pr_reuses_the_pass_of_the_push
    npm_project do
      assert npm_test_ran?
      refute npm_test_ran?
      git("commit", "-q", "--allow-empty", "-m", "same tree")
      refute npm_test_ran?
      File.write(File.join(@repo, "a.js"), "1")
      git("add", "-A")
      git("commit", "-qm", "another tree")
      assert npm_test_ran?
    end
  end

  def test_a_failed_suite_is_never_reused
    npm_project do
      assert npm_test_ran?(status: 1)
      assert npm_test_ran?
    end
  end

  def test_uncommitted_work_is_neither_recorded_nor_reused
    npm_project do
      extra = File.join(@repo, "extra.js")
      File.write(extra, "1")
      assert npm_test_ran?
      File.delete(extra)
      assert npm_test_ran?, "the run beside an untracked file recorded nothing"
      File.write(extra, "1")
      assert npm_test_ran?, "and one beside an untracked file reuses nothing"
    end
  end

  def test_a_change_during_the_run_records_nothing
    npm_project do
      settings = File.join(@repo, "settings.local")
      assert npm_test_ran?(during: -> { File.write(settings, "1") })
      File.delete(settings)
      assert npm_test_ran?
    end
  end

  def write(path, text = rand.to_s)
    FileUtils.mkdir_p(File.dirname(File.join(@repo, path)))
    File.write(File.join(@repo, path), text)
  end

  def commit(path, text = rand.to_s)
    write(path, text)
    git("add", "-A")
    git("commit", "-qm", path)
  end

  # Each change alone must force a real run.
  def test_what_ends_the_reuse_of_a_project_pass
    names = %w[NODE_FAKE NPM_FAKE NODE_ENV TZ SOME_FEATURE_FLAG]
    saved = ENV.to_h.slice(*names)
    npm_project do
      changes = {
        "node" => -> { ENV["NODE_FAKE"] = "2" }, "npm" => -> { ENV["NPM_FAKE"] = "2" }, "a lockfile" => -> { commit("package-lock.json") },
        "an ignored settings file" => -> { write("settings.local") }, "one inside an ignored folder" => -> { write("conf/deep/app.yml") },
        "a built package" => -> { write("dist/index.js") }, "a workspace's packages" => -> { write("web/node_modules/.package-lock.json") },
        "a day" => -> { Dir.glob(File.join(@store, "*")).each { |path| File.utime(Time.now, Time.now - SuitePassCache::PROJECT_MAX_AGE - 1, path) } },
        "a clock set back" => -> { Dir.glob(File.join(@store, "*")).each { |path| File.utime(Time.now, Time.now + 600, path) } }
      }
      SuitePassCache::INSTALL_RECORDS.each { |record| changes["installed packages, #{record}"] = -> { write("node_modules/#{record}") } }
      %w[NODE_ENV TZ SOME_FEATURE_FLAG].each { |name| changes["the variable #{name}"] = -> { ENV[name] = "changed" } }
      npm_test_ran?
      changes.each do |what, change|
        refute npm_test_ran?, "before: #{what}"
        change.call
        assert npm_test_ran?, what
      end
    end
  ensure
    names.each { |name| ENV[name] = saved[name] }
  end

  # Another push passed this very state while this one waited in the queue.
  def test_a_change_made_while_waiting_ends_the_reuse
    npm_project do
      [ [ false, -> { } ], [ true, -> { write("settings.local") } ] ].each do |runs, change|
        FileUtils.rm_f(Dir.glob(File.join(@store, "*")).select { |path| File.file?(path) })
        other = -> { npm_test_ran? }
        lock = Module.new do
          const_set(:WaitExceeded, Class.new(StandardError))
          define_singleton_method(:max_wait) { 100 }
          define_singleton_method(:with_slot) { |*, **, &block| other.call && change.call.then { sleep 0.6 } && block.call }
        end
        assert_equal runs, npm_test_ran?(lock: lock)
      end
    end
  end

  def test_what_a_run_writes_does_not_end_the_reuse
    npm_project do
      write("web/node_modules/.bin/tool")
      commit("lib/index.js")
      File.symlink("lib", File.join(@repo, "link"))
      commit("c.js")
      assert npm_test_ran?(during: -> { write("coverage/index.html") })
      refute npm_test_ran?
    end
  end

  def test_the_shells_and_the_sessions_own_variables_do_not_count
    names = %w[SHLVL OLDPWD TERM_SESSION_ID TMPDIR CLAUDE_CODE_SESSION_ID CF_QUEUE_SLOT]
    saved = ENV.to_h.slice(*names)
    npm_project do
      key = -> { SuitePassCache.project_key(@repo, head_tree, "npm test") }
      before = key.call
      names.each do |name|
        ENV[name] = name == "TMPDIR" ? @store : "changed"
        assert_equal before, key.call, name
      end
    end
  ensure
    names.each { |name| ENV[name] = saved[name] }
  end

  def test_a_marker_holds_no_variable
    ENV["SOME_FEATURE_FLAG"] = "very-private"
    npm_project { npm_test_ran? }
    markers = Dir.glob(File.join(@store, "*")).select { |path| File.file?(path) }
    assert_equal 1, markers.size
    refute_match(/SOME_FEATURE|very-private/, markers.first + File.read(markers.first))
  ensure
    ENV.delete("SOME_FEATURE_FLAG")
  end

  # Each of these hides a difference from git's own diff, or cannot be checked.
  def test_what_can_never_be_reused
    { "skip-worktree" => -> { git("update-index", "--skip-worktree", "a.js") }, "assume-unchanged" => -> { git("update-index", "--assume-unchanged", "a.js") },
      "a submodule" => -> { git("update-index", "--add", "--cacheinfo", "160000,#{git('rev-parse', 'HEAD')},sub") && git("commit", "-qm", "sub") && Dir.mkdir(File.join(@repo, "sub")) },
      "no install record" => -> { File.delete(File.join(@repo, "node_modules", ".package-lock.json")) },
      "a separate install without a record" => -> { write("web/node_modules/x/index.js") && commit("web/package-lock.json") },
      "an ignored link to a folder" => -> { File.symlink(@store, File.join(@repo, "shared.local")) },
      "a tracked link to a folder elsewhere" => -> { File.symlink(@store, File.join(@repo, "shared")) && commit("b.js") },
      "a test filter" => -> { ENV["TEST"] = "one" } }.each do |what, hide|
      teardown
      setup
      npm_project do
        commit("a.js")
        hide.call
        assert npm_test_ran?, what
        assert npm_test_ran?, what
      end
    end
  end

  def test_another_command_or_a_lane_entry_is_another_matter
    npm_project do
      tree = head_tree
      refute_equal SuitePassCache.project_key(@repo, tree, "npm test"), SuitePassCache.project_key(@repo, tree, "npm run test:unit")
      ran = 0
      done = Struct.new(:exit_code, :output, :timed_out) { def success? = true }
      run = ReviewStage1::Run.new(@repo, runner: ->(*) { (ran += 1) && done.new(0, "", false) }, cache: SuitePassCache, files: [])
      2.times { |i| run.send(:run_suite, { name: "t", run: "npm test", timeout: 5, env: { "I" => i.to_s } }) }
      assert_equal 2, ran
      assert_empty Dir.glob(File.join(@store, "*")).select { |path| File.file?(path) }
    end
  end

  def test_a_marker_folder_that_cannot_be_written_stops_nothing
    npm_project do
      ENV["CF_SUITE_PASS_DIR"] = File.join(@repo, "package.json")
      assert npm_test_ran?
      assert npm_test_ran?
    end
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
