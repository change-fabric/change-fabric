# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../scripts/change_pr_facts"

class ChangePrFactsTest < Minitest::Test
  URL = "https://github.com/acme/widgets/pull/7"

  def test_repo_id_comes_from_the_pr_url
    assert_equal "repo:github.com/acme/widgets", ChangePrFacts.repo_id(URL)
    assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.repo_id("https://example.com/not-a-pr") }
  end

  def test_head_reads_sha_base_and_title_and_refuses_an_incomplete_answer
    ok = ->(*) { JSON.generate("headRefOid" => "a" * 40, "baseRefName" => "main", "title" => "T") }
    assert_equal({ sha: "a" * 40, base: "main", title: "T" }, ChangePrFacts.head(URL, runner: ok))
    assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.head(URL, runner: ->(*) { JSON.generate("headRefOid" => "", "baseRefName" => "main", "title" => "T") }) }
    assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.head(URL, runner: ->(*) { "oops" }) }
  end
end

require "tmpdir"
require_relative "support/pr_git_fixture"

# The head-bound file list: computed in a scratch repository the guard owns,
# for the exact head, never taken from the API and never through the caller's
# checkout or git configuration (git fixture repos, no network).
class ChangePrFactsLocalChangeTest < Minitest::Test
  include PrGitFixture

  def setup
    @dir = File.realpath(Dir.mktmpdir)
    @state = File.join(@dir, "state")
    @fx = build_pr_fixture(@dir)
    @env = ENV.to_h
    @home = ENV["HOME"]
    ENV["HOME"] = File.join(@dir, "home").tap { |h| FileUtils.mkdir_p(h) }
  end

  def teardown
    ENV["HOME"] = @home
    ENV.keys.grep(/\AGIT_/).each { |key| ENV.delete(key) }
    @env.each { |key, value| ENV[key] = value if key.start_with?("GIT_") }
    FileUtils.remove_entry(@dir)
  end

  def change(head: @fx[:head_sha], base: "main", **opts)
    ChangePrFacts.local_change(url: PrGitFixture::PR_URL, head_sha: head, base_branch: base, remote_url: @fx[:origin],
                               gh: fake_api(@fx), state_dir: @state, **opts)
  end

  def files(**opts) = change(**opts).files

  def commit_on_pr(files)
    git!(@fx[:origin], "checkout", "-q", "pr")
    write_files!(@fx[:origin], files)
    git!(@fx[:origin], "add", "-A")
    git!(@fx[:origin], "commit", "-q", "-m", "more")
    git!(@fx[:origin], "rev-parse", "HEAD").tap { git!(@fx[:origin], "checkout", "-q", "main") }
  end

  def test_lists_what_the_exact_head_changes_against_the_merge_base
    assert_equal [ "docs/a.md" ], files
    assert_equal 1, change.entries
  end

  def test_a_base_that_moved_on_does_not_list_its_own_changes
    write_files!(@fx[:origin], "other.md" => "o\n")
    git!(@fx[:origin], "add", "-A")
    git!(@fx[:origin], "commit", "-q", "-m", "later")
    assert_equal [ "docs/a.md" ], files
  end

  def test_a_guardrail_file_present_only_in_the_real_head_is_listed
    real = commit_on_pr("scripts/change_merge_guard.rb" => "# changed\n")
    assert_equal [ "docs/a.md", "scripts/change_merge_guard.rb" ], files(head: real)
    assert_equal [ "docs/a.md" ], files(head: @fx[:head_sha]), "an earlier head lists only its own changes"
  end

  def test_a_rename_lists_both_names_and_counts_once
    git!(@fx[:origin], "checkout", "-q", "pr")
    git!(@fx[:origin], "mv", "README.md", "docs/readme.md")
    git!(@fx[:origin], "commit", "-q", "-m", "mv")
    change = change(head: git!(@fx[:origin], "rev-parse", "HEAD"))
    assert_equal [ "README.md", "docs/a.md", "docs/readme.md" ], change.files
    assert_equal 2, change.entries
  end

  def test_an_unreachable_remote_fails_closed
    error = assert_raises(ChangePrFacts::Unreadable) { change(remote_url: File.join(@dir, "missing")) }
    assert_match(/fetch of main/, error.message)
  end

  def test_an_unfetchable_head_sha_and_a_missing_base_branch_fail_closed
    assert_raises(ChangePrFacts::Unreadable) { change(head: "e" * 40) }
    assert_raises(ChangePrFacts::Unreadable) { change(base: "nope") }
  end

  def test_a_head_that_is_not_a_full_sha_or_a_base_that_is_not_a_branch_name_is_refused
    assert_raises(ChangePrFacts::Unreadable) { change(head: "HEAD") }
    assert_raises(ChangePrFacts::Unreadable) { change(head: @fx[:head_sha][0, 12]) }
    [ "", "-x", "main:refs/heads/x", "a b", "a..b" ].each do |bad|
      assert_raises(ChangePrFacts::Unreadable, bad.inspect) { change(base: bad) }
    end
  end

  def test_a_fetched_base_tip_that_the_api_does_not_confirm_is_refused
    lying = ->(*) { "#{'9' * 40}\n" }
    error = assert_raises(ChangePrFacts::Unreadable) { change(gh: lying) }
    assert_match(/is not the API's/, error.message)
    assert_raises(ChangePrFacts::Unreadable) { change(gh: ->(*) { raise ChangePrFacts::Unreadable, "gh down" }) }
  end

  def test_a_merge_base_that_is_not_an_ancestor_of_the_base_tip_is_refused
    lying = lambda do |dir, *args, **kw|
      next [ "#{@fx[:head_sha]}\n", true ] if args.first == "merge-base" && args.size == 3

      out, ok = ChangePrFacts.run_git(dir, *args, **kw)
      [ out, args[1] == "--is-ancestor" ? false : ok ]
    end
    error = assert_raises(ChangePrFacts::Unreadable) { change(git: lying) }
    assert_match(/not an ancestor/, error.message)
  end

  # A server that honours the filter sends no blobs; CHANGE.md and a rename's
  # content are then fetched on demand, so the reads must still work.
  def serve_filtered_with_change_md
    git!(@fx[:origin], "config", "uploadpack.allowFilter", "true")
    git!(@fx[:origin], "config", "uploadpack.allowAnySHA1InWant", "true")
    write_files!(@fx[:origin], "CHANGE.md" => "---\nchange_policy: {}\n---\n")
    git!(@fx[:origin], "add", "-A")
    git!(@fx[:origin], "commit", "-q", "-m", "policy")
  end

  def open_session(git: ChangePrFacts.method(:run_git), remote_url: @fx[:origin], **opts, &block)
    ChangePrFacts::Session.open(url: PrGitFixture::PR_URL, base_branch: "main", head_sha: @fx[:head_sha], remote_url: remote_url,
                                gh: fake_api(@fx), git: git, state_dir: @state, **opts, &block)
  end

  def test_the_fetch_is_blobless
    seen = []
    spy = lambda do |dir, *args, **kw|
      seen << args
      ChangePrFacts.run_git(dir, *args, **kw)
    end
    change(git: spy)
    fetch = seen.find { |args| args.include?("fetch") }
    assert_includes fetch, "--filter=blob:none"
  end

  def test_the_policy_and_the_change_share_one_fetch_and_one_scratch_repository
    serve_filtered_with_change_md
    seen = []
    spy = lambda do |dir, *args, **kw|
      seen << [ dir, args ]
      ChangePrFacts.run_git(dir, *args, **kw)
    end
    # A file:// URL, not a path: git names the promisor remote after the URL and refuses a name that starts with a slash.
    open_session(git: spy, remote_url: "file://#{@fx[:origin]}") do |session|
      assert_match(/change_policy/, session.change_md)
      assert_equal [ "docs/a.md" ], session.change.files
    end
    assert_equal 1, seen.count { |_, args| args.include?("fetch") }
    assert_equal 1, seen.map(&:first).uniq.size
    assert_empty Dir.children(@state)
  end

  def test_a_failed_fetch_is_not_retried_by_the_second_read
    fetches = 0
    failing = lambda do |dir, *args, **kw|
      fetches += 1 if args.include?("fetch")
      args.include?("fetch") ? [ "", false ] : ChangePrFacts.run_git(dir, *args, **kw)
    end
    open_session(git: failing) do |session|
      assert_raises(ChangePrFacts::Unreadable) { session.change_md }
      assert_raises(ChangePrFacts::Unreadable) { session.change }
    end
    assert_equal 1, fetches
  end

  def test_the_deadline_denies_instead_of_running_on
    assert_raises(ChangePrFacts::Unreadable) { change(budget: ChangePrFacts::Budget.new(0)) }
    error = assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.capture({}, [ "/bin/sleep", "5" ], 0.2) }
    assert_match(/did not finish/, error.message)
  end

  def test_a_grandchild_holding_the_pipes_is_killed_with_the_deadline
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.capture({}, [ "/bin/sh", "-c", "sleep 5 & wait" ], 0.2) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2
  end

  def test_nothing_is_left_behind_in_the_state_directory
    change
    assert_empty Dir.children(File.join(@state, "..", "state")).reject { |name| name.start_with?(".") }
  end

  # Where the change is computed: the canonical URL, over https only, with the
  # token in the environment and never on a command line.
  def test_it_fetches_from_the_canonical_url_with_the_token_off_argv
    seen = []
    spy = lambda do |dir, *args, **kw|
      seen << [ args, kw ]
      args.include?("fetch") ? [ "", false ] : ChangePrFacts.run_git(dir, *args, **kw)
    end
    gh = ->(*args) { args.first(2) == %w[auth token] ? "sekrit-token\n" : raise(ChangePrFacts::Unreadable, "no") }
    assert_raises(ChangePrFacts::Unreadable) do
      ChangePrFacts.local_change(url: PrGitFixture::PR_URL, head_sha: @fx[:head_sha], base_branch: "main", gh: gh, git: spy, state_dir: @state)
    end
    args, kw = seen.find { |a, _| a.include?("fetch") }
    assert_includes args, "https://github.com/acme/widgets"
    assert_includes args, "protocol.https.allow=always"
    refute(seen.any? { |a, _| a.join(" ").include?("sekrit-token") }, "the token is never an argument")
    assert_match(/\AAuthorization: Basic /, kw[:auth].values.first)
    assert_equal [ "http.https://github.com/.extraheader" ], kw[:auth].keys
  end

  def test_a_hostile_global_url_rewrite_has_no_effect
    evil = build_pr_fixture(File.join(@dir, "evil").tap { |d| FileUtils.mkdir_p(d) }, pr_files: { "scripts/change_merge_guard.rb" => "x\n" })
    File.write(File.join(ENV["HOME"], ".gitconfig"), "[url \"#{evil[:origin]}\"]\n\tinsteadOf = #{@fx[:origin]}\n")
    assert_equal [ "docs/a.md" ], files
    ENV["GIT_CONFIG_COUNT"] = "1"
    ENV["GIT_CONFIG_KEY_0"] = "url.#{evil[:origin]}.insteadOf"
    ENV["GIT_CONFIG_VALUE_0"] = @fx[:origin]
    assert_equal [ "docs/a.md" ], files
  end

  def test_a_replace_ref_in_the_callers_checkout_has_no_effect
    git!(@fx[:checkout], "fetch", "-q", "origin", "pr")
    other = git!(@fx[:checkout], "rev-parse", "FETCH_HEAD~1")
    git!(@fx[:checkout], "replace", "-f", @fx[:head_sha], other)
    ENV["GIT_DIR"] = File.join(@fx[:checkout], ".git")
    ENV["GIT_OBJECT_DIRECTORY"] = File.join(@fx[:checkout], ".git", "objects")
    ENV["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = File.join(@fx[:checkout], ".git", "objects")
    ENV["GIT_REPLACE_REF_BASE"] = "refs/replace/"
    assert_equal [ "docs/a.md" ], files
  end

  def test_a_planted_hook_in_the_callers_checkout_does_not_run
    marker = File.join(@dir, "ran")
    %w[reference-transaction post-checkout post-merge pre-auto-gc].each do |hook|
      path = File.join(@fx[:checkout], ".git", "hooks", hook)
      File.write(path, "#!/bin/sh\ntouch #{marker}\n")
      File.chmod(0o755, path)
    end
    ENV["GIT_DIR"] = File.join(@fx[:checkout], ".git")
    assert_equal [ "docs/a.md" ], files
    refute File.exist?(marker)
  end

  # ----- the scratch repository is private to this user ---------------------

  def test_the_scratch_directory_is_0700_and_owned_by_this_user_while_it_is_used
    modes = []
    spy = lambda do |dir, *args, **kw|
      modes << (File.stat(dir).mode & 0o777)
      ChangePrFacts.run_git(dir, *args, **kw)
    end
    change(git: spy)
    assert_equal [ 0o700 ], modes.uniq
  end

  def test_a_state_directory_others_can_write_is_refused
    FileUtils.mkdir_p(@state)
    File.chmod(0o777, @state)
    error = assert_raises(ChangePrFacts::Unreadable) { change }
    assert_match(/not a private directory/, error.message)
  end

  def test_a_symlinked_or_loose_directory_fails_verification
    loose = File.join(@dir, "loose")
    Dir.mkdir(loose, 0o755)
    File.chmod(0o755, loose)
    link = File.join(@dir, "link")
    File.symlink(loose, link)
    private_dir = File.join(@dir, "private")
    Dir.mkdir(private_dir, 0o700)
    assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.verify_private_dir(loose, 0o077) }
    assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.verify_private_dir(link, 0o077) }
    assert_nil ChangePrFacts.verify_private_dir(private_dir, 0o077)
  end

  def test_the_one_budget_covers_the_api_the_token_and_a_slow_gh
    spent = ChangePrFacts::Budget.new(0)
    assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.api_base_tip(->(*) { "x" }, "github.com", "o", "r", "main", spent) }
    assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.fetch_auth("github.com", ->(*) { "tok" }, spent) }
    error = assert_raises(ChangePrFacts::Unreadable) { ChangePrFacts.capture(ENV.to_h, [ "/bin/sleep", "5" ], 0.2, clean: false) }
    assert_match(/did not finish/, error.message)
  end

  # ----- Enterprise: the host of the PR, not github.com ---------------------

  def test_a_ghe_pr_reads_its_base_policy_from_the_ghe_host_with_hostname_on_every_gh_call
    ghe_url = "https://ghe.example.com/up/proj/pull/7"
    tip = "a" * 40
    calls = []
    fetches = []
    runner = lambda do |dir, *args, **kw|
      fetches << [ args, kw ] if args.include?("fetch")
      case args.find { |arg| %w[init check-ref-format fetch rev-parse ls-tree cat-file show].include?(arg) }
      when "rev-parse" then [ "#{tip}\n", true ]
      when "ls-tree" then [ "CHANGE.md\n", true ]
      when "cat-file" then [ "29\n", true ]
      when "show" then [ "---\nchange_policy: {}\n---\n", true ]
      else ChangePrFacts.run_git(dir, *args, **kw).then { |out, ok| args.include?("fetch") ? [ "", true ] : [ out, ok ] }
      end
    end
    gh = lambda do |*args|
      calls << args
      args.first == "api" ? "#{tip}\n" : "token\n"
    end
    text = ChangePrFacts::Session.open(url: ghe_url, base_branch: "main", gh: gh, git: runner, state_dir: @state, &:change_md)
    assert_match(/change_policy/, text)
    assert_includes fetches.first.first, "https://ghe.example.com/up/proj"
    assert_equal [ "http.https://ghe.example.com/.extraheader" ], fetches.first.last[:auth].keys
    token_call = calls.find { |args| args.first(2) == %w[auth token] }
    api_call = calls.find { |args| args.first == "api" }
    assert_equal %w[--hostname ghe.example.com], token_call.last(2)
    assert_equal %w[--hostname ghe.example.com], api_call.each_cons(2).find { |pair| pair.first == "--hostname" }
    assert_includes api_call, "repos/up/proj/git/ref/heads/main"
  end
end

# The patch fingerprint (phase 6): the SHA-256 of the diff of the locally
# computed merge base against the exact head, nil when it would be ambiguous
# (git fixture repos, no network).
class ChangePrFactsPatchSha256Test < Minitest::Test
  include PrGitFixture

  LIB = (1..20).map { |n| "line #{n}\n" }.join

  def setup
    @dir = File.realpath(Dir.mktmpdir)
    @state = File.join(@dir, "state")
    @env = ENV.to_h
    @home = ENV["HOME"]
    ENV["HOME"] = File.join(@dir, "home").tap { |h| FileUtils.mkdir_p(h) }
    @count = 0
  end

  def teardown
    ENV["HOME"] = @home
    ENV.keys.grep(/\AGIT_/).each { |key| ENV.delete(key) }
    @env.each { |key, value| ENV[key] = value if key.start_with?("GIT_") }
    FileUtils.remove_entry(@dir)
  end

  def fixture(base: { "lib.txt" => LIB, "other.txt" => "o\n" }, pr_files: { "lib.txt" => LIB.sub("line 5\n", "line five\n") }, delete: [])
    fx = build_pr_fixture(File.join(@dir, "fx#{@count += 1}").tap { |d| FileUtils.mkdir_p(d) }, base: base, pr_files: pr_files)
    unless delete.empty?
      git!(fx[:origin], "checkout", "-q", "pr")
      git!(fx[:origin], "rm", "-q", *delete)
      git!(fx[:origin], "commit", "-q", "-m", "delete")
      fx[:head_sha] = git!(fx[:origin], "rev-parse", "HEAD")
      git!(fx[:origin], "checkout", "-q", "main")
    end
    fx
  end

  def fingerprint(fx, head: fx[:head_sha])
    change = ChangePrFacts.local_change(url: PrGitFixture::PR_URL, head_sha: head, base_branch: "main", remote_url: fx[:origin],
                                        gh: fake_api(fx), state_dir: @state, patch: true)
    ChangePrFacts.patch_sha256(change)
  end

  def commit_on(fx, branch, files, message: "more")
    git!(fx[:origin], "checkout", "-q", branch)
    write_files!(fx[:origin], files)
    git!(fx[:origin], "add", "-A")
    git!(fx[:origin], "commit", "-q", "-m", message)
    git!(fx[:origin], "rev-parse", "HEAD").tap { git!(fx[:origin], "checkout", "-q", "main") }
  end

  def rebase_onto_main(fx)
    git!(fx[:origin], "checkout", "-q", "pr")
    git!(fx[:origin], "rebase", "-q", "main")
    git!(fx[:origin], "rev-parse", "HEAD").tap { git!(fx[:origin], "checkout", "-q", "main") }
  end

  # A new head for the PR branch with `path` rewritten (the old head stays fetchable by sha).
  def edited(fx, text, path: "lib.txt")
    git!(fx[:origin], "checkout", "-q", "pr")
    write_files!(fx[:origin], path => text)
    git!(fx[:origin], "add", "-A")
    git!(fx[:origin], "commit", "-q", "--amend", "-m", "pr edited")
    git!(fx[:origin], "rev-parse", "HEAD").tap { git!(fx[:origin], "checkout", "-q", "main") }
  end

  def test_the_value_is_64_hex_for_an_ordinary_edit
    assert_match(/\A\h{64}\z/, fingerprint(fixture))
  end

  def test_a_rebase_onto_a_base_that_changed_other_files_keeps_the_value
    fx = fixture
    before = fingerprint(fx)
    commit_on(fx, "main", { "other.txt" => "moved\n" }, message: "later")
    rebased = rebase_onto_main(fx)
    refute_equal fx[:head_sha], rebased
    assert_equal before, fingerprint(fx, head: rebased)
  end

  def test_a_one_space_change_changes_the_value
    fx = fixture
    refute_equal fingerprint(fx), fingerprint(fx, head: edited(fx, LIB.sub("line 5\n", "line five \n")))
  end

  def test_an_added_line_changes_the_value
    fx = fixture
    refute_equal fingerprint(fx), fingerprint(fx, head: edited(fx, LIB.sub("line 5\n", "line five\nextra\n")))
  end

  def test_a_changed_context_line_changes_the_value
    fx = fixture
    changed = LIB.sub("line 5\n", "line five\n").sub("line 7\n", "line seven\n")
    refute_equal fingerprint(fx), fingerprint(fx, head: edited(fx, changed))
  end

  def test_a_changed_path_changes_the_value
    other = fixture(base: { "lib2.txt" => LIB, "other.txt" => "o\n" }, pr_files: { "lib2.txt" => LIB.sub("line 5\n", "line five\n") })
    refute_equal fingerprint(fixture), fingerprint(other)
  end

  def test_a_base_that_changed_one_of_the_prs_own_files_gives_a_different_value
    fx = fixture
    before = fingerprint(fx)
    commit_on(fx, "main", { "lib.txt" => LIB.sub("line 18\n", "line eighteen\n") }, message: "base edits lib")
    after = fingerprint(fx, head: rebase_onto_main(fx))
    refute_nil after
    refute_equal before, after
  end

  def test_duplicate_blocks_give_no_fingerprint_wherever_the_edit_sits
    block = (1..7).map { |n| "dup #{n}\n" }.join
    base = { "dup.txt" => "#{block}--\n#{block}", "other.txt" => "o\n" }
    first = fixture(base: base, pr_files: { "dup.txt" => "#{block.sub("dup 4\n", "dup four\n")}--\n#{block}" })
    second = fixture(base: base, pr_files: { "dup.txt" => "#{block}--\n#{block.sub("dup 4\n", "dup four\n")}" })
    assert_nil fingerprint(first)
    assert_nil fingerprint(second)
  end

  def test_a_post_image_block_that_fits_two_places_gives_nil
    copy = "a\nb\nc\nX\nd\ne\nf\n"
    base = { "dup.txt" => "a\nb\nc\nd\ne\nf\n--\n#{copy}" }
    assert_nil fingerprint(fixture(base: base, pr_files: { "dup.txt" => "#{copy}--\n#{copy}" }))
  end

  # Bounded before any Ruby walks it: the diff of an unapproved PR is untrusted.
  def test_a_diff_over_the_limit_has_no_fingerprint_and_is_never_walked
    big = "-- a line of forty characters or thereabouts\n" * (ChangePrFacts::MAX_PATCH_BYTES / 40)
    walked = ChangePrFacts.method(:hunk_blocks)
    ChangePrFacts.define_singleton_method(:hunk_blocks) { |_chunk| raise "walked" }
    assert_nil ChangePrFacts.fingerprint(->(*, **) { [ big, true ] }, @dir, "a" * 40, "b" * 40, -> { 1 }, { only_https: [], auth: nil })
  ensure
    ChangePrFacts.define_singleton_method(:hunk_blocks, walked)
  end

  def test_a_new_file_has_a_fingerprint_with_the_pre_image_side_skipped
    assert_match(/\A\h{64}\z/, fingerprint(fixture(pr_files: { "docs/new.md" => "one\ntwo\nthree\n" })))
  end

  def test_a_deleted_file_has_a_fingerprint_with_the_post_image_side_skipped
    assert_match(/\A\h{64}\z/, fingerprint(fixture(pr_files: { "extra.txt" => "x\n" }, delete: [ "lib.txt" ])))
  end

  def test_a_binary_change_gives_nil
    assert_nil fingerprint(fixture(pr_files: { "blob.bin" => "a\0b\0\1\2\3".b }))
  end

  def test_an_empty_diff_gives_nil
    fx = fixture
    assert_nil fingerprint(fx, head: fx[:base_sha])
  end

  def test_the_uniqueness_scan_checks_the_deadline_while_it_runs
    file = Array.new(5000) { |n| "line #{n}\n".b }
    checks = 0
    assert_raises(ChangePrFacts::TimedOut) do
      ChangePrFacts.occurrences(file, [ "nothing\n".b ], -> { (checks += 1) > 2 ? raise(ChangePrFacts::TimedOut, "spent") : 1 })
    end
    assert_operator checks, :>, 2
  end

  def test_the_value_is_not_computed_unless_asked_for
    fx = fixture
    change = ChangePrFacts.local_change(url: PrGitFixture::PR_URL, head_sha: fx[:head_sha], base_branch: "main", remote_url: fx[:origin],
                                        gh: fake_api(fx), state_dir: @state)
    assert_nil ChangePrFacts.patch_sha256(change)
  end

  def test_each_head_gets_its_own_value_from_its_own_objects
    fx = fixture
    first = fingerprint(fx)
    second = fingerprint(fx, head: edited(fx, LIB.sub("line 5\n", "line 5 b\n")))
    refute_equal first, second
    assert_equal first, fingerprint(fx)
  end
end
