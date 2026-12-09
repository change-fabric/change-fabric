# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "tmpdir"
require "yaml"
require "json"
require_relative "../scripts/ci_local"

class CiLocalTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  WORKFLOW = YAML.safe_load_file(File.join(ROOT, ".github/workflows/ci.yml"))

  # The parity guard: a ci.yml job or step with no local equivalent fails here.
  def test_every_ci_job_and_step_is_mapped
    WORKFLOW.fetch("jobs").each do |job, spec|
      mapped = CiLocal::JOBS[job]
      refute_nil mapped, "ci.yml job #{job.inspect} has no entry in CiLocal::JOBS"
      spec.fetch("steps").each do |step|
        label = CiLocal.step_label(step)
        assert mapped[:steps].key?(label), "ci.yml job #{job} step #{label.inspect} has no local equivalent in CiLocal::JOBS"
      end
    end
  end

  def test_no_mapped_job_or_step_is_missing_from_ci
    assert_empty CiLocal::JOBS.keys - WORKFLOW.fetch("jobs").keys, "CiLocal::JOBS names jobs ci.yml no longer has"
    WORKFLOW.fetch("jobs").each do |job, spec|
      labels = spec.fetch("steps").map { |s| CiLocal.step_label(s) }
      assert_empty CiLocal::JOBS.fetch(job)[:steps].keys - labels, "stale steps mapped for #{job}"
    end
  end

  def test_pass_at_reads_only_a_passing_receipt_for_that_sha
    Dir.mktmpdir do |dir|
      sha = "a" * 40
      File.write(File.join(dir, "#{sha}.json"), JSON.generate("sha" => sha, "pass" => true))
      assert CiLocal.pass_at?(sha, state_dir: dir)
    end
  end

  def test_pass_at_refuses_a_failing_receipt
    Dir.mktmpdir do |dir|
      sha = "a" * 40
      File.write(File.join(dir, "#{sha}.json"), JSON.generate("sha" => sha, "pass" => false))
      refute CiLocal.pass_at?(sha, state_dir: dir)
    end
  end

  def test_pass_at_refuses_a_receipt_naming_another_sha
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "#{'a' * 40}.json"), JSON.generate("sha" => "b" * 40, "pass" => true))
      refute CiLocal.pass_at?("a" * 40, state_dir: dir)
    end
  end

  def test_pass_at_treats_a_missing_or_unreadable_receipt_as_no_pass
    Dir.mktmpdir do |dir|
      refute CiLocal.pass_at?("a" * 40, state_dir: dir)
      File.write(File.join(dir, "#{'b' * 40}.json"), "{not json")
      refute CiLocal.pass_at?("b" * 40, state_dir: dir)
    end
  end

  def test_path_filters
    refute CiLocal.applies?("platform", %w[scripts/a.rb README.md])
    assert CiLocal.applies?("platform", %w[platform/api/src/x.ts])
    assert CiLocal.applies?("platform-web", %w[.github/workflows/ci.yml])
    refute CiLocal.applies?("platform-web", %w[platform/api/src/x.ts])
    assert CiLocal.applies?("platform", [], all: true)
    assert CiLocal.applies?("checks", [])
  end

  def fixture_repo(dir)
    git = [ "git", "-C", dir, "-c", "user.email=t@example.com", "-c", "user.name=t" ]
    system(*git, "init", "-q")
    File.write(File.join(dir, "f"), "x")
    system(*git, "add", "f")
    system(*git, "commit", "-q", "-m", "init")
  end

  def with_run(changed:, failing: [])
    Dir.mktmpdir("ci-local") do |state|
      Dir.mktmpdir("ci-local-repo") do |repo|
        fixture_repo(repo)
        ran = []
        sh = lambda do |cmd, _dir, _label, **|
          ran << cmd
          failing.none? { |f| cmd.include?(f) }
        end
        out = StringIO.new
        status = CiLocal.run(root: repo, state_dir: state, out: out, sh: sh, changed: changed)
        sha = CiLocal.git(repo, "rev-parse", "HEAD")
        yield status, out.string, ran, JSON.parse(File.read(File.join(state, "#{sha}.json")))
      end
    end
  end

  def test_pass_skips_unchanged_platform_and_writes_receipt
    ENV["CF_SUITE_PASS_DIR"] = Dir.mktmpdir("spc")
    with_run(changed: %w[README.md]) do |status, out, ran, receipt|
      assert_equal 0, status
      assert_match(/^SKIP platform\s/, out)
      assert_match(/^PASS checks\s/, out)
      assert_match(/^PASS ci\s/, out)
      assert_equal "SKIP", receipt.dig("jobs", "platform-web", "status")
      assert receipt["pass"]
      assert_equal 40, receipt["sha"].size
      refute ran.any? { |c| c.include?("drizzle-kit") }
    end
  ensure
    FileUtils.rm_rf(ENV.delete("CF_SUITE_PASS_DIR"))
  end

  def test_a_failing_step_fails_its_job_and_the_run
    ENV["CF_SUITE_PASS_DIR"] = Dir.mktmpdir("spc")
    with_run(changed: %w[platform/api/src/x.ts], failing: [ "drizzle-kit" ]) do |status, out, ran, receipt|
      assert_equal 1, status
      assert_match(/^FAIL platform\s.*migrations match the schema/, out)
      assert_equal "FAIL", receipt.dig("jobs", "platform", "steps", "migrations match the schema")
      assert_equal "PASS", receipt.dig("jobs", "platform", "steps", "typecheck")
      assert ran.any? { |c| c.include?("npm run build") }, "later steps still run after a failure"
      refute receipt["pass"]
    end
  ensure
    FileUtils.rm_rf(ENV.delete("CF_SUITE_PASS_DIR"))
  end

  def test_failed_checks_fail_the_ci_job
    ENV["CF_SUITE_PASS_DIR"] = Dir.mktmpdir("spc")
    with_run(changed: [], failing: [ "rubocop" ]) do |status, out, _ran, _receipt|
      assert_equal 1, status
      assert_match(/^FAIL ci\s/, out)
    end
  ensure
    FileUtils.rm_rf(ENV.delete("CF_SUITE_PASS_DIR"))
  end

  def test_preflight_refuses_inherited_suite_filters
    ENV["TEST_SHARD"] = "1/4"
    assert_match(/unset TEST_SHARD/, CiLocal.preflight(ROOT))
  ensure
    ENV.delete("TEST_SHARD")
  end

  def test_preflight_fails_when_the_fetch_fails
    saved = SuitePassCache::FILTER_VARS.to_h { |name| [ name, ENV.delete(name) ] } # CI shards export TEST_SHARD
    Dir.mktmpdir("ci-local-repo") do |dir|
      system("git", "-C", dir, "init", "-q", out: File::NULL)
      system("git", "-C", dir, "remote", "add", "origin", File.join(dir, "missing.git"))
      assert_match(/git fetch origin main failed/, CiLocal.preflight(dir))
    end
  ensure
    saved&.each { |name, value| ENV[name] = value if value }
  end

  def test_a_checkout_edited_mid_run_gets_no_pass
    ENV["CF_SUITE_PASS_DIR"] = Dir.mktmpdir("spc")
    Dir.mktmpdir("ci-local-repo") do |repo|
      fixture_repo(repo)
      edit = lambda do |*, **|
        File.write(File.join(repo, "f"), "edited mid-run")
        true
      end
      Dir.mktmpdir("ci-local-state") do |state|
        out = StringIO.new
        status = CiLocal.run(root: repo, state_dir: state, out: out, sh: edit, changed: [])
        assert_equal 1, status
        assert_match(/checkout changed/, out.string)
        refute JSON.parse(File.read(Dir[File.join(state, "*.json")].first))["pass"]
      end
    end
  ensure
    FileUtils.rm_rf(ENV.delete("CF_SUITE_PASS_DIR"))
  end
end
