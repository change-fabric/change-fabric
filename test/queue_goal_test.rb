# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"
require "rbconfig"
require_relative "queue_test_home"

# The pinned goals (QueueGoal), as machine_queue.rb sets and shows them.
class QueueGoalTest < Minitest::Test
  include QueueTestHome

  SCRIPT = File.expand_path("../scripts/suite_lock.rb", __dir__)

  # Two accounts of one person: same home, different Claude config folders.
  def test_two_accounts_share_one_queue_and_one_goal
    home = File.join(@dir, "home")
    FileUtils.mkdir_p(home)
    goal = repo("goal")
    account = ->(name) { { "HOME" => home, "CLAUDE_CONFIG_DIR" => File.join(home, name), "CF_SUITE_LOCK_DIR" => nil } }
    queue = File.expand_path("../scripts/machine_queue.rb", __dir__)
    assert system(account.call("one"), RbConfig.ruby, queue, "goal", "set", "ship it", goal, out: File::NULL)
    ready = File.join(@dir, "ready")
    pid = Process.spawn(account.call("one"), RbConfig.ruby, SCRIPT, "--name", "scan", "--mem-mb", "10", "--cpus", "1", "--",
                        "sh", "-c", "echo > #{ready}; exec sleep 20", chdir: goal, err: File::NULL)
    sleep 0.02 until File.exist?(ready)
    shown, = Open3.capture2(account.call("two"), RbConfig.ruby, queue)
    assert_match(/Pinned goal 1: ship it/, shown)
    assert_match(/scan for goal \(pid #{pid}, .*; pinned goal ship it; runs to the end$/, shown)
    assert_empty Dir.glob(File.join(home, "{one,two}", "**", "*")), "nothing is kept in an account's folder"
  ensure
    Process.kill("TERM", pid) && Process.wait(pid) if pid
  end

  def test_the_goal_is_set_shown_and_cleared
    a, b = repo("a"), repo("b")
    assert_equal 0, queue_cli("goal", "set", "ship it", a, b, File.join(a, ".")).first
    assert_match(%r{Pinned goal 1: ship it \(.*/a, .*/b\), pinned 20}, queue_cli("goal").last)
    assert_equal 2, QueueGoal.all.first.repos.size
    assert_match(/No pinned goal/, queue_cli("goal", "clear").last)
    assert_empty QueueGoal.all
    status, text = queue_cli("goal", "set", "typo", File.join(@dir, "missing"))
    assert_equal 2, status
    assert_match(/not in a git repo/, text)
    assert_equal 2, queue_cli("nonsense").first
  end

  def test_goals_are_added_ordered_and_removed
    a, b, c = repo("a"), repo("b"), repo("c")
    names = -> { QueueGoal.all.map(&:name) }
    { "one" => a, "two" => b, "three" => c }.each { |name, path| assert_equal 0, queue_cli("goal", "add", name, path).first }
    assert_equal %w[one two three], names.call
    assert_equal 0, queue_cli("goal", "add", "two", b, c).first
    assert_equal [ %w[one two three], 2 ], [ names.call, QueueGoal.all[1].repos.size ]
    assert_match(/Pinned goal 1: three .*\nPinned goal 2: one .*\nPinned goal 3: two /, queue_cli("goal", "order", "three").last)
    [ %w[order nope], %w[clear nope] ].each do |args|
      status, text = queue_cli("goal", *args)
      assert_equal 2, status
      assert_match(/no pinned goal is named nope/, text)
    end
    assert_equal 0, queue_cli("goal", "clear", "one").first
    assert_equal %w[three two], names.call
    assert_equal 0, queue_cli("goal", "set", "only", a).first
    assert_equal %w[only], names.call
  end

  def test_goals_added_at_the_same_moment_are_all_kept
    paths = Array.new(8) { |i| repo("r#{i}") }
    queue = File.join(File.dirname(SCRIPT), "machine_queue.rb")
    pids = paths.map.with_index { |path, i| Process.spawn(RbConfig.ruby, queue, "goal", "add", "g#{i}", path, out: File::NULL) }
    assert(pids.all? { |pid| Process.wait2(pid).last.success? })
    assert_equal Array.new(8) { |i| "g#{i}" }, QueueGoal.all.map(&:name).sort
  end

  def test_a_damaged_entry_costs_no_other_goal
    a, b = repo("a"), repo("b")
    QueueGoal.set("one", [ a ])
    QueueGoal.add("two", [ b ])
    data = JSON.parse(File.read(QueueGoal.path))
    goals = data["goals"]
    [ data.merge("goals" => [ goals[0], { "name" => "bad" }, goals[1] ]), data.merge("version" => 2) ].each_with_index do |damaged, i|
      File.write(QueueGoal.path, text = JSON.generate(damaged))
      assert_equal i.zero? ? %w[one two] : [], QueueGoal.all.map(&:name)
      [ [ "add", "three", a ], %w[order two], %w[clear two] ].each do |args|
        status, said = queue_cli("goal", *args)
        assert_equal 2, status
        assert_match(/this version cannot read/, said)
        assert_equal text, File.read(QueueGoal.path), "an edit that cannot read it all changes nothing"
      end
    end
    assert_equal 0, queue_cli("goal", "set", "one", a).first
    assert_equal %w[one], QueueGoal.all.map(&:name)
  end

  def test_a_goals_name_is_found_as_it_was_typed
    odd = "caf\xC3"
    [ " spaced ", odd ].each { |name| assert_equal 0, queue_cli("goal", "add", name, repo("a")).first }
    assert_equal [ "caf?", "spaced" ], queue_cli("goal", "order", odd).then { QueueGoal.all.map(&:name) }
    [ " spaced ", odd ].each { |name| assert_equal 0, queue_cli("goal", "clear", name).first }
    assert_empty QueueGoal.all
  end

  # launchd and cron start jobs without a locale.
  def test_a_goal_with_an_accent_works_without_a_locale
    a = repo("a")
    plain = { "LANG" => nil, "LC_ALL" => "C", "LC_CTYPE" => nil, "CLAUDE_CODE_SESSION_ID" => "s" }
    queue = File.join(File.dirname(SCRIPT), "machine_queue.rb")
    assert system(plain, RbConfig.ruby, queue, "goal", "set", "caf\u00E9", a, out: File::NULL)
    assert_equal [ "caf\u00E9" ], QueueGoal.all.map(&:name)
    GoalLinks.link("s")
    out, status = Open3.capture2e(plain, RbConfig.ruby, SCRIPT, "--name", "scan", "--mem-mb", "10", "--cpus", "1", "--",
                                  RbConfig.ruby, queue, chdir: repo("b"))
    assert status.success?
    refute_match(/not working/, out)
    assert_includes out.dup.force_encoding("UTF-8"), "pinned goal caf\u00E9"
  end

  def test_a_goal_file_of_another_version_or_a_damaged_one_is_no_goal
    pin(repo("a"))
    data = JSON.parse(File.read(QueueGoal.path))
    [ JSON.generate(data.merge("version" => 2)), "{", "[]", '{"version":1,"goals":[{}]}' ].each do |text|
      File.write(QueueGoal.path, text)
      assert_empty QueueGoal.all, text
    end
  end

  def test_the_order_says_who_pinned_the_goal
    saved = ENV.fetch("CLAUDE_CODE_SESSION_ID", nil)
    ENV["CLAUDE_CODE_SESSION_ID"] = "abc-123"
    pin(repo("a"))
    assert_match(/pinned \d{4}-\d\d-\d\d \d\d:\d\d from agent session abc-123 in #{Regexp.escape(Dir.pwd)}$/, queue_cli.last)
    ENV.delete("CLAUDE_CODE_SESSION_ID")
    pin(repo("a"))
    assert_match(/from a terminal in/, queue_cli.last)
    assert_match(/only\s+when the user asked/, queue_cli("--help").last)
  ensure
    ENV["CLAUDE_CODE_SESSION_ID"] = saved
  end
end

# Which goal a session works on (GoalLinks).
class GoalLinksTest < Minitest::Test
  include QueueTestHome

  def linked(session, repo)
    link = GoalLinks.of(QueueGoal.all, session: session, repo: repo && QueueGoal.repo_id(repo), links: GoalLinks.load)
    [ link.goal&.name, link.why.sub(/ at 20.*/, "") ]
  end

  def pin_two
    a, b = repo("a"), repo("b")
    QueueGoal.set("one", [ a ])
    QueueGoal.add("two", [ a, b ])
    [ a, b ]
  end

  def test_a_session_is_on_the_highest_goal_of_its_repo
    a, b = pin_two
    assert_equal [ "one", "same repo as the goal" ], linked("s", a)
    assert_equal [ "two", "same repo as the goal" ], linked("s", b)
    assert_equal [ nil, "its repo is in no goal" ], linked("s", repo("c"))
    assert_equal [ nil, "not in a git repo" ], linked("s", nil)
    git = [ "git", "-C", a, "-c", "user.name=t", "-c", "user.email=t@example.com" ]
    assert system(*git, "commit", "-q", "--allow-empty", "-m", "x")
    assert system(*git, "worktree", "add", "-q", File.join(@dir, "wt"), err: File::NULL)
    assert_equal [ "one", "same repo as the goal" ], linked("s", File.join(@dir, "wt")), "a worktree is the same repo"
  end

  def test_the_users_correction_beats_the_repo_until_it_is_reset
    a, = pin_two
    GoalLinks.link("s", "two")
    assert_equal [ "two", "linked by hand" ], linked("s", a)
    assert_equal [ "two", "linked by hand" ], linked("s", nil)
    assert_equal [ "one", "same repo as the goal" ], linked("other", a)
    GoalLinks.unlink("s")
    assert_equal [ nil, "taken off by hand" ], linked("s", a)
    GoalLinks.reset("s")
    assert_equal [ "one", "same repo as the goal" ], linked("s", a)
  end

  def test_a_correction_counts_only_for_goals_that_are_pinned
    a, b = pin_two
    GoalLinks.link("linked", "two")
    GoalLinks.unlink("off")
    QueueGoal.set("three", [ a ])
    assert_equal [ "three", "same repo as the goal" ], linked("linked", a)
    assert_equal [ "three", "same repo as the goal" ], linked("off", a), "a goal pinned later goes by the repo"
    assert_equal [ nil, "its repo is in no goal" ], linked("off", b)
  end

  def test_a_link_needs_a_goal_and_its_name_when_there_are_several
    assert_match(/no goal is pinned/, assert_raises(QueueGoal::Invalid) { GoalLinks.link("s") }.message)
    assert_match(/no goal is pinned/, assert_raises(QueueGoal::Invalid) { GoalLinks.unlink("s") }.message)
    pin_two
    assert_match(/name one: "one", "two"/, assert_raises(QueueGoal::Invalid) { GoalLinks.link("s") }.message)
    assert_match(/no pinned goal is named three/, assert_raises(QueueGoal::Invalid) { GoalLinks.link("s", "three") }.message)
    QueueGoal.remove("two")
    GoalLinks.link("s")
    assert_equal [ "one", "linked by hand" ], linked("s", nil)
  end

  def test_damaged_corrections_are_ignored_but_never_overwritten
    a, = pin_two
    GoalLinks.link("s", "two")
    good = JSON.parse(File.read(GoalLinks.path))
    good["x"] = { "goal" => "one" }
    endless = %({ "s": { "goal": "two", "off": [], "at": 1e400 } })
    [ "{", "[]", endless, JSON.generate(good), "{ \"\xFF\": 1 }" ].each do |text|
      File.write(GoalLinks.path, text)
      assert_nil GoalLinks.load
      assert_equal [ "one", "same repo as the goal" ], linked("s", a)
      [ -> { GoalLinks.link("s", "two") }, -> { GoalLinks.unlink("s") }, -> { GoalLinks.reset("s") } ].each do |edit|
        assert_match(/would lose its corrections/, assert_raises(QueueGoal::Invalid, &edit).message)
      end
      assert_equal text, File.read(GoalLinks.path)
    end
    GoalLinks.reset_all
    assert_equal({}, GoalLinks.load)
  end

  def test_a_change_drops_corrections_older_than_a_year
    pin_two
    entry = ->(days) { { "goal" => "two", "off" => [], "at" => Time.now.to_i - (days * 86_400) } }
    File.write(GoalLinks.path, JSON.generate("old" => entry.(366), "new" => entry.(364)))
    GoalLinks.link("s", "one")
    assert_equal %w[new s], GoalLinks.load.keys
  end
end
