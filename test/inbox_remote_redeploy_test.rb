# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "tmpdir"
require "fileutils"
require "open3"

# inbox_remote/infra/redeploy.sh reads its own plan before it applies one. The
# script runs in a throwaway clone, with stand-ins for aws and terraform on the
# PATH: the plan is a file the test writes, and an apply leaves a mark.
class InboxRemoteRedeployTest < Minitest::Test
  SCRIPT = File.expand_path("../inbox_remote/infra/redeploy.sh", __dir__)

  def setup
    @dir = File.realpath(Dir.mktmpdir)
    @origin = File.join(@dir, "origin.git")
    @work = File.join(@dir, "work")
    git(@dir, "init", "-q", "--bare", "-b", "main", @origin)
    git(@dir, "clone", "-q", @origin, @work)
    infra = File.join(@work, "inbox_remote", "infra")
    FileUtils.mkdir_p(infra)
    FileUtils.cp(SCRIPT, File.join(infra, "redeploy.sh"))
    tool(File.join(infra, "build.sh"), "exit 0")
    tool(File.join(@dir, "bin", "aws"), "echo 123456789012")
    tool(File.join(@dir, "bin", "terraform"), %[case "$1" in show) cat "#{@dir}/plan.json" ;; apply) touch "#{@dir}/applied" ;; esac])
    @main = commit("main")
    git(@work, "push", "-q", "origin", "HEAD:main")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def git(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", *args)
    assert status.success?, out
    out.strip
  end

  def commit(name)
    File.write(File.join(@work, name), name)
    git(@work, "add", "-A")
    git(@work, "commit", "-qm", name)
    git(@work, "rev-parse", "HEAD")
  end

  def tool(path, body)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "#!/usr/bin/env bash\n#{body}\n")
    File.chmod(0o755, path)
  end

  def function(before, after, actions: %w[update])
    side = ->(value) { { environment: [ { variables: { INBOX_SCOPED_READS: value }.compact } ] } }
    { address: "aws_lambda_function.inbox", type: "aws_lambda_function", change: { actions: actions, before: before && side.(before), after: side.(after) } }
  end

  # [applied, output]
  def redeploy(*changes, env: {})
    File.write(File.join(@dir, "plan.json"), JSON.generate(resource_changes: changes))
    FileUtils.rm_f(File.join(@dir, "applied"))
    given = { "PATH" => "#{@dir}/bin:#{ENV.fetch('PATH')}", "CF_AWS_PROFILE" => "p", "CF_EXPECTED_ACCOUNT" => "123456789012", "CF_INBOX_PREFIX" => "demo",
              "CF_INBOX_PARTIES" => "alice,bob", "CF_INBOX_VAR_FILE" => nil, "CF_INBOX_BACKEND_CONFIG" => nil, "CF_INBOX_ALLOW_OPEN_READS" => nil }
    out, status = Open3.capture2e(given.merge(env), "bash", File.join(@work, "inbox_remote/infra/redeploy.sh"), @main)
    applied = File.exist?(File.join(@dir, "applied"))
    assert_equal status.success?, applied, out
    [ applied, out ]
  end

  def test_a_plan_that_turns_scoped_reads_off_is_refused
    [ "false", nil ].each do |after|
      applied, out = redeploy(function("true", after))
      refute applied
      assert_match(/turns scoped reads off/, out)
    end
  end

  def test_turning_scoped_reads_off_on_purpose_needs_the_named_setting
    assert redeploy(function("true", "false"), env: { "CF_INBOX_ALLOW_OPEN_READS" => "1" }).first
    refute redeploy(function("true", "false"), env: { "CF_INBOX_ALLOW_OPEN_READS" => "0" }).first
  end

  def test_every_other_scoped_reads_plan_applies
    assert redeploy.first
    assert redeploy(function(nil, "false", actions: %w[create])).first
    [ %w[true true], %w[false true], %w[false false], [ nil, "false" ] ].each { |before, after| assert redeploy(function(before, after)).first, "#{before} to #{after}" }
  end

  def test_a_plan_that_destroys_the_function_is_still_refused
    applied, out = redeploy(function("true", "true", actions: %w[delete create]))
    refute applied
    assert_match(/would replace or destroy: aws_lambda_function.inbox/, out)
  end
end
