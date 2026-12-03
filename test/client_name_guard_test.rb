# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"

require_relative "../scripts/client_name_guard"
require_relative "support/autopilot_stub"

class ClientNameGuardTest < Minitest::Test
  include AutopilotStub
  def setup
    @prev = ENV.delete("CF_ALLOW_SENSITIVE_TERM")
  end

  def teardown
    ENV["CF_ALLOW_SENSITIVE_TERM"] = @prev if @prev
  end

  def with_terms_file(contents)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "sensitive_terms.txt")
      File.write(path, contents)
      yield path
    end
  end

  CF_REMOTE = -> { "origin\thttps://github.com/change-fabric/change-fabric.git (fetch)\n" }
  CLIENT_REMOTE = -> { "origin\thttps://github.com/some-client/their-app.git (fetch)\n" }

  def guard(terms_path, tool_name, tool_input, remote_v: CF_REMOTE)
    io = StringIO.new
    ClientNameGuard.new({ "tool_name" => tool_name, "tool_input" => tool_input },
                        terms_path: terms_path, remote_v: remote_v).emit(io)
    return nil if io.string.empty?

    JSON.parse(io.string)["hookSpecificOutput"]
  end

  def decision(terms_path, tool_name, tool_input, remote_v: CF_REMOTE)
    guard(terms_path, tool_name, tool_input, remote_v: remote_v)&.dig("permissionDecision")
  end

  def test_uses_the_project_list_of_the_event_cwd
    Dir.mktmpdir do |home|
      old = ENV.to_h.slice("HOME", "CF_SENSITIVE_TERMS_FILE")
      ENV["HOME"] = home
      ENV.delete("CF_SENSITIVE_TERMS_FILE")
      proj = File.realpath(Dir.mktmpdir("proj", home))
      FileUtils.mkdir_p(File.join(home, ".claude", "cf", "sensitive_terms.d"))
      File.write(SensitiveTerms.project_path(proj), "acme corp\n")
      other = File.realpath(Dir.mktmpdir("other", home))
      run = lambda do |cwd|
        io = StringIO.new
        ClientNameGuard.new({ "tool_name" => "Write", "cwd" => cwd, "tool_input" => { "content" => "the Acme Corp bug" } },
                            remote_v: CF_REMOTE).emit(io)
        io.string
      end
      assert_includes run.call(proj), "deny"
      assert_empty run.call(other)
    ensure
      ENV.update(old)
      ENV.delete("CF_SENSITIVE_TERMS_FILE") unless old.key?("CF_SENSITIVE_TERMS_FILE")
    end
  end

  def test_unreadable_terms_file_stays_fail_silent
    Dir.mktmpdir do |dir|
      assert_nil guard(dir, "Write", { "content" => "Fixed the Acme Corp login bug." })
    end
  end

  def test_denies_flagged_term_in_write_content
    with_terms_file("acme corp\n") do |path|
      assert_equal "deny", decision(path, "Write", { "content" => "Fixed the Acme Corp login bug." })
    end
  end

  def test_denies_flagged_term_in_git_commit
    with_terms_file("acme corp\n") do |path|
      assert_equal "deny", decision(path, "Bash", { "command" => "git commit -m 'fix acme corp bug'" })
    end
  end

  def test_denies_flagged_domain_in_edit
    with_terms_file("acmestaging.org\n") do |path|
      assert_equal "deny", decision(path, "Edit", { "old_string" => "x", "new_string" => "https://portal.acmestaging.org/login" })
    end
  end

  def test_ignores_comments_and_blank_lines
    with_terms_file("# a comment\n\nacme corp\n") do |path|
      assert_equal "deny", decision(path, "Write", { "content" => "acme corp" })
    end
  end

  def test_allows_clean_input
    with_terms_file("acme corp\n") do |path|
      assert_nil decision(path, "Write", { "content" => "plain generic text" })
    end
  end

  def test_allows_edit_old_string_removal
    with_terms_file("acme corp\n") do |path|
      assert_nil decision(path, "Edit", { "old_string" => "acme corp", "new_string" => "a prior client" })
    end
  end

  def test_no_op_when_terms_file_missing
    Dir.mktmpdir do |dir|
      path = File.join(dir, "does-not-exist.txt")
      assert_nil decision(path, "Write", { "content" => "anything at all" })
    end
  end

  def test_no_op_when_terms_file_empty
    with_terms_file("") do |path|
      assert_nil decision(path, "Write", { "content" => "anything at all" })
    end
  end

  def test_escape_hatch_allows_when_env_set
    with_terms_file("acme corp\n") do |path|
      ENV["CF_ALLOW_SENSITIVE_TERM"] = "1"
      assert_nil decision(path, "Write", { "content" => "acme corp" })
    end
  end

  def test_fails_silent_on_malformed_input
    with_terms_file("acme corp\n") do |path|
      assert_nil decision(path, "Write", { "content" => 123 })
      assert_nil decision(path, "MultiEdit", { "edits" => "not-an-array" })
    end
  end

  def test_denies_in_mcp_comment
    with_terms_file("acme corp\n") do |path|
      body = { "issueIdOrKey" => "ABC-1", "commentBody" => "seen on acme corp's staging env" }
      assert_equal "deny", decision(path, "mcp__claude_ai_Atlassian__addCommentToJiraIssue", body)
    end
  end

  def test_allows_read_verb_mcp_tool
    with_terms_file("acme corp\n") do |path|
      assert_nil decision(path, "mcp__claude_ai_Atlassian__getJiraIssue", { "jql" => "summary ~ 'acme corp'" })
    end
  end

  def test_allows_flagged_term_outside_the_cf_toolkit_repo
    with_terms_file("acme corp\n") do |path|
      assert_nil decision(path, "Write", { "content" => "Fixed the Acme Corp login bug." }, remote_v: CLIENT_REMOTE)
    end
  end

  def test_denies_flagged_term_inside_the_cf_toolkit_repo
    with_terms_file("acme corp\n") do |path|
      assert_equal "deny", decision(path, "Write", { "content" => "Fixed the Acme Corp login bug." }, remote_v: CF_REMOTE)
    end
  end

  def test_never_shells_out_when_there_is_no_match
    called = false
    probe = lambda do
      called = true
      CF_REMOTE.call
    end
    with_terms_file("acme corp\n") do |path|
      assert_nil decision(path, "Write", { "content" => "plain generic text" }, remote_v: probe)
    end
    refute called, "the repo remote should only be checked once a term actually matches"
  end

  def test_an_autopilot_naming_sensitive_term_allows_and_logs_no_term
    with_terms_file("acme corp\n") do |path|
      with_autopilot do |calls|
        assert_nil decision(path, "Write", { "content" => "Acme Corp" })
        assert_equal "sensitive_term", calls.first.first
        refute_match(/acme/i, calls.first.last.to_s)
      end
      assert_equal "deny", decision(path, "Write", { "content" => "Acme Corp" })
    end
  end
end
