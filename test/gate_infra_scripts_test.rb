# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "fileutils"
require "json"
require "digest"

# scripts/gate_infra_plan.sh and scripts/gate_infra_apply.sh against stub aws
# and terraform binaries in a throwaway git checkout.
class GateInfraScriptsTest < Minitest::Test
  SCRIPTS = %w[gate_infra_plan.sh gate_infra_apply.sh].freeze
  SOURCE = File.expand_path("../scripts", __dir__)

  AWS_STUB = <<~SH
    #!/usr/bin/env bash
    echo "aws $*" >> "$STUB_LOG"
    echo "${STUB_ACCOUNT:-554340864373}"
  SH

  TF_STUB = <<~SH
    #!/usr/bin/env bash
    echo "terraform $*" >> "$STUB_LOG"
    for arg in "$@"; do
      case "$arg" in -out=*) echo "plan-bytes-$STUB_PLAN_SEED" > "${arg#-out=}" ;; esac
    done
    if [[ " $* " == *" show -json "* ]]; then cat "$STUB_PLAN_JSON"; fi
    if [[ " $* " == *" show -no-color "* ]]; then echo "Plan: text"; fi
    exit 0
  SH

  def setup
    @dir = Dir.mktmpdir("gate-infra")
    @repo = File.join(@dir, "repo")
    FileUtils.mkdir_p([ File.join(@repo, "scripts"), File.join(@repo, "gate/infra"), File.join(@dir, "bin") ])
    SCRIPTS.each { |s| FileUtils.cp(File.join(SOURCE, s), File.join(@repo, "scripts", s)) }
    File.write(File.join(@repo, "gate/infra/main.tf"), "# stub\n")
    { "aws" => AWS_STUB, "terraform" => TF_STUB }.each do |name, body|
      path = File.join(@dir, "bin", name)
      File.write(path, body)
      File.chmod(0o755, path)
    end
    git("init", "-q")
    git("add", ".")
    git("-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "init")
    @plans = File.join(@dir, "plans")
    @log = File.join(@dir, "log")
    write_plan_json(%w[create])
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def git(*args)
    _out, status = Open3.capture2e("git", "-C", @repo, *args)
    assert status.success?
  end

  def write_plan_json(*actions)
    @plan_json = File.join(@dir, "plan.json")
    changes = actions.map { |a| { "change" => { "actions" => a } } }
    File.write(@plan_json, JSON.generate("resource_changes" => changes))
  end

  def env(extra = {})
    { "PATH" => "#{File.join(@dir, 'bin')}:#{ENV.fetch('PATH')}", "CF_REMOTE_PLAN_DIR" => @plans, "STUB_LOG" => @log,
      "STUB_PLAN_JSON" => @plan_json, "STUB_PLAN_SEED" => "1", "CF_GATE_ALERT_EMAIL" => "ops@example.com",
      "AWS_PROFILE" => "some-other-profile" }.merge(extra.transform_keys(&:to_s))
  end

  def run_script(name, *args, **extra)
    Open3.capture3(env(extra), "bash", File.join(@repo, "scripts", name), *args)
  end

  def log
    File.exist?(@log) ? File.read(@log) : ""
  end

  def commit
    Open3.capture2("git", "-C", @repo, "rev-parse", "HEAD").first.strip
  end

  def plan!
    out, err, status = run_script("gate_infra_plan.sh")
    assert status.success?, err
    out[/^sha256 (\h{64})$/, 1]
  end

  def test_plan_saves_a_plan_bound_to_the_commit_and_prints_counts
    write_plan_json(%w[create], %w[create], %w[update])
    out, err, status = run_script("gate_infra_plan.sh")
    assert status.success?, err
    plan = File.join(@plans, "#{commit}.tfplan")
    assert File.exist?(plan)
    assert_includes out, "add 2 change 1 destroy 0"
    assert_includes out, "sha256 #{Digest::SHA256.file(plan).hexdigest}"
    assert_equal Digest::SHA256.file(plan).hexdigest, File.read(File.join(@plans, "#{commit}.sha256")).strip
    assert_match(/aws sts get-caller-identity --profile change-fabric/, log)
    assert_match(/plan -input=false -no-color -out=#{Regexp.escape(plan)} -var alert_email=ops@example.com/, log)
  end

  def test_plan_refuses_another_account_before_terraform
    _out, err, status = run_script("gate_infra_plan.sh", STUB_ACCOUNT: "111111111111")
    assert_equal 3, status.exitstatus
    assert_includes err, "expected 554340864373"
    refute_includes log, "terraform"
  end

  def test_plan_refuses_without_alert_email
    _out, _err, status = run_script("gate_infra_plan.sh", CF_GATE_ALERT_EMAIL: "")
    assert_equal 2, status.exitstatus
    assert_equal "", log
  end

  def test_plan_refuses_uncommitted_infra
    File.write(File.join(@repo, "gate/infra/main.tf"), "# changed\n")
    _out, _err, status = run_script("gate_infra_plan.sh")
    assert_equal 4, status.exitstatus
    refute_includes log, "terraform"
  end

  def test_apply_runs_only_the_matching_saved_plan
    sha = plan!
    out, err, status = run_script("gate_infra_apply.sh", sha)
    assert status.success?, err
    assert_includes out, "applied #{commit}"
    assert_match(/terraform -chdir=\S+gate\/infra apply -input=false -no-color \S+#{commit}\.tfplan/, log)
    assert File.exist?(File.join(@plans, "applied", "#{commit}.tfplan"))
  end

  def test_apply_refuses_a_wrong_sha
    plan!
    _out, err, status = run_script("gate_infra_apply.sh", "0" * 64)
    assert_equal 5, status.exitstatus
    assert_includes err, "does not match"
    refute_includes log, " apply "
  end

  def test_apply_refuses_after_the_commit_moves
    sha = plan!
    git("-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "next")
    _out, err, status = run_script("gate_infra_apply.sh", sha)
    assert_equal 5, status.exitstatus
    assert_includes err, "no saved plan"
  end

  def test_apply_refuses_a_destroy_unless_allowed
    write_plan_json(%w[create], %w[delete])
    sha = plan!
    _out, err, status = run_script("gate_infra_apply.sh", sha)
    assert_equal 6, status.exitstatus
    assert_includes err, "destroys 1"
    refute_includes log, " apply "
    _out, err, status = run_script("gate_infra_apply.sh", sha, CF_GATE_ALLOW_DESTROY: "1")
    assert status.success?, err
  end

  def test_apply_refuses_another_account_and_needs_a_sha
    sha = plan!
    _out, _err, status = run_script("gate_infra_apply.sh", sha, STUB_ACCOUNT: "111111111111")
    assert_equal 3, status.exitstatus
    _out, _err, status = run_script("gate_infra_apply.sh")
    assert_equal 2, status.exitstatus
    refute_includes log, " apply "
  end
end
