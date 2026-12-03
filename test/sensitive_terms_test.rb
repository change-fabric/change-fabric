# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "fileutils"

require_relative "../scripts/sensitive_terms"
require_relative "../scripts/ctx_paths"

class SensitiveTermsTest < Minitest::Test
  TERMS = [ "acmecorp", "acme corp" ].freeze

  def matched(text) = SensitiveTerms.matched([ text ], TERMS)

  def test_term_inside_a_hash_is_not_a_match
    assert_empty matched("integrity sha512-9fQ2xacmecorpZk7Lw==")
    assert_empty matched("deadbeef0acmecorp1")
  end

  def test_term_as_a_hostname_prefix_still_matches
    assert_equal [ "acmecorp" ], matched("see acmecorpstaging.org for details")
    assert_equal [ "acmecorp" ], matched("deploy to acmecorp-staging now")
    assert_equal [ "acmecorp" ], matched("https://cms.acmecorp.org/admin")
  end

  def test_multi_word_term_still_matches
    assert_equal [ "acme corp" ], matched("Fixed the Acme Corp login bug.")
  end

  def test_match_is_case_insensitive_at_start_of_text
    assert_equal [ "acmecorp" ], matched("ACMECORP rollout")
  end

  def test_term_after_a_literal_escape_still_matches
    assert_equal [ "acmecorp" ], matched('{"note":"Review notes:\\nacmecorp staging"}')
    assert_equal [ "acmecorp" ], matched('printf "a\\tacmecorp"')
  end

  def test_strings_decodes_nested_structures
    history = [ { round: 1, response: { "note" => "Review notes:\nacmecorp staging" } } ]
    assert_equal [ "acmecorp" ], SensitiveTerms.matched(SensitiveTerms.strings(history), TERMS)
  end

  def test_load_ignores_comments_and_blanks
    Dir.mktmpdir do |dir|
      path = File.join(dir, "terms.txt")
      File.write(path, "# comment\n\nacmecorp\n")
      assert_equal [ "acmecorp" ], SensitiveTerms.load(path)
    end
  end

  # The guard path end to end over a real tracked tree: a synthetic term list
  # scanned against `git ls-files` content flags the leaking file only.
  def test_scan_of_git_ls_files_content_flags_only_the_leak
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "clean.txt"), "hash sha1-0acmecorp9 is fine\n")
      File.write(File.join(dir, "leak.md"), "Staging lives at acmecorp-staging.example.org\n")
      git = ->(*args) { Open3.capture2e("git", "-C", dir, *args) }
      git.call("init", "-q")
      git.call("add", ".")
      files = git.call("ls-files").first.split("\n")

      hits = files.select do |file|
        SensitiveTerms.matched([ file, File.read(File.join(dir, file)) ], [ "acmecorp" ]).any?
      end

      assert_equal [ "leak.md" ], hits
    end
  end

  # Per-project lists. A fake HOME holds the global and per-project files; the
  # projects are plain temp directories (or git repos) under it.
  def with_home
    Dir.mktmpdir do |tmp|
      home = File.realpath(tmp)
      old = ENV.to_h.slice("HOME", "CF_SENSITIVE_TERMS_FILE")
      ENV["HOME"] = home
      ENV.delete("CF_SENSITIVE_TERMS_FILE")
      FileUtils.mkdir_p(File.join(home, ".claude", "cf", "sensitive_terms.d"))
      yield home
    ensure
      ENV.update(old)
      ENV.delete("CF_SENSITIVE_TERMS_FILE") unless old.key?("CF_SENSITIVE_TERMS_FILE")
    end
  end

  def write_global(home, text) = File.write(File.join(home, ".claude", "cf", "sensitive_terms.txt"), text)

  def write_project(project, text) = File.write(SensitiveTerms.project_path(project), text)

  def test_no_files_means_no_terms
    with_home do |home|
      assert_empty SensitiveTerms.load(project: home)
    end
  end

  def test_global_only
    with_home do |home|
      write_global(home, "# all projects\nglobalco\n")
      assert_equal [ "globalco" ], SensitiveTerms.load(project: home)
    end
  end

  def test_project_only
    with_home do |home|
      proj = File.join(home, "proj")
      FileUtils.mkdir_p(proj)
      write_project(proj, "projco\n")
      assert_equal [ "projco" ], SensitiveTerms.load(project: proj)
    end
  end

  def test_union_of_global_and_project_without_duplicates
    with_home do |home|
      proj = File.join(home, "proj")
      FileUtils.mkdir_p(proj)
      write_global(home, "globalco\nsharedco\n")
      write_project(proj, "sharedco\nprojco\n")
      assert_equal %w[globalco sharedco projco], SensitiveTerms.load(project: proj)
    end
  end

  def test_another_projects_terms_do_not_apply
    with_home do |home|
      a = File.join(home, "a")
      b = File.join(home, "b")
      FileUtils.mkdir_p([ a, b ])
      write_project(a, "aco\n")
      assert_empty SensitiveTerms.load(project: b)
    end
  end

  def test_override_env_replaces_both_files
    with_home do |home|
      proj = File.join(home, "proj")
      FileUtils.mkdir_p(proj)
      write_global(home, "globalco\n")
      write_project(proj, "projco\n")
      override = File.join(home, "override.txt")
      File.write(override, "overrideco\n")
      ENV["CF_SENSITIVE_TERMS_FILE"] = override
      assert_equal [ "overrideco" ], SensitiveTerms.load(project: proj)
    end
  end

  def test_explicit_path_reads_only_that_file
    with_home do |home|
      write_global(home, "globalco\n")
      file = File.join(home, "one.txt")
      File.write(file, "oneco\n")
      assert_equal [ "oneco" ], SensitiveTerms.load(file)
    end
  end

  def test_key_is_the_dashed_absolute_path_like_ctx
    with_home do |home|
      proj = File.join(home, "proj")
      FileUtils.mkdir_p(proj)
      expected = File.join(home, ".claude", "cf", "sensitive_terms.d", "#{CtxPaths.dashed(proj)}.txt")
      assert_equal expected, SensitiveTerms.project_path(proj)
    end
  end

  def test_project_resolves_to_explicit_dir_then_git_toplevel_then_cwd
    with_home do |home|
      repo = File.join(home, "repo")
      sub = File.join(repo, "lib", "deep")
      plain = File.join(home, "plain")
      FileUtils.mkdir_p([ sub, plain ])
      system("git", "-C", repo, "init", "-q", exception: true)

      assert_equal repo, SensitiveTerms.project_root(nil, cwd: sub)
      assert_equal plain, SensitiveTerms.project_root(nil, cwd: plain)
      assert_equal plain, SensitiveTerms.project_root(plain, cwd: sub)

      write_project(repo, "repoco\n")
      assert_equal [ "repoco" ], SensitiveTerms.load(cwd: sub)
      assert_empty SensitiveTerms.load(cwd: plain)
    end
  end

  def test_linked_worktree_resolves_to_the_main_checkout
    with_home do |home|
      repo = File.join(home, "repo")
      FileUtils.mkdir_p(repo)
      git = ->(*args) { system("git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.org", *args, exception: true, out: File::NULL) }
      git.call("init", "-q")
      git.call("commit", "-q", "--allow-empty", "-m", "init")
      wt = File.join(home, "wt")
      git.call("worktree", "add", "-q", wt, "-b", "side")
      assert_equal repo, SensitiveTerms.project_root(nil, cwd: wt)
    end
  end
end
