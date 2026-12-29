# frozen_string_literal: true

require_relative "test_helpers"
require_relative "#{File.expand_path('../scripts', __dir__)}/cf_cli"
require_relative "#{File.expand_path('../scripts', __dir__)}/plan_run"

class PlanRunTest < Minitest::Test
  include SkillTempHome

  CODE = "K7QF2M"
  REF = "area/example"
  ENV_KEYS = %w[CF_PLANS_ROOT CF_STATE_HOME CLAUDE_CODE_SESSION_ID].freeze

  WORKFLOW = <<~JS
    export const meta = {
      name: "example",
      phases: [ { title: "Resource floors" }, { title: "Build" } ]
    }

    async function gate(where) { return await agent("gate " + where, { phase: "Resource floors" }) }
    const PHASES = [ { title: "Build" } ]

    phase("Resource floors")
    const first = await gate("Phase 0")
    if (!first || !first.ok) return { stopped: "resource-floor", gate: first }
    for (const spec of PHASES) {
      phase(spec.title)
      const g = await gate("start of " + spec.title)
      if (!g || !g.ok) break
      const built = await agent("Build it", { phase: spec.title })
    }
    return { first }
  JS

  STORY = {
    "hero" => "the admin", "audience" => "platform team", "before" => { "state" => "waits" },
    "turn" => { "moment" => "opens the console" }, "after" => { "outcomes" => [ "ships fast" ] }
  }.freeze

  FILES = {
    "plan.md" => "# Example\n\n## Goal\n\nBuild it.\n",
    "goal.md" => "Build the example.\n",
    "workflow.js" => WORKFLOW,
    "story.json" => JSON.generate(STORY),
    "diagrams/flow.svg" => %(<svg data-diagram-type="flow"></svg>\n),
    "inputs/run.sh" => "echo run\n"
  }.freeze

  # What `approve` reads the code from. The block runs while the prompt is open.
  Terminal = Struct.new(:answer, :meanwhile, :interactive) do
    def tty? = interactive

    def gets
      meanwhile&.call
      "#{answer}\n"
    end
  end

  def setup
    super
    @saved = ENV_KEYS.to_h { |key| [ key, ENV.delete(key) ] }
    @now = Time.now.utc
    @dir = File.join(@home, ".claude", "cf", "plans", "area", "example")
    FILES.each { |rel, body| put(rel, body) }
  end

  def teardown
    Dir.glob(File.join(@home, "**", "*"), File::FNM_DOTMATCH).each do |path|
      File.chmod(0o700, path) if File.directory?(path) && !File.symlink?(path)
    end
    @saved.each { |key, value| ENV[key] = value }
    super
  end

  def put(rel, body)
    FileUtils.mkdir_p(File.dirname(File.join(@dir, rel)))
    File.write(File.join(@dir, rel), body)
  end

  def cli(*argv, answer: CODE, meanwhile: nil, tty: true, env: {}, parents: [])
    out = StringIO.new
    status = PlanRun::CLI.run(argv, out: out, err: StringIO.new, stdin: Terminal.new(answer, meanwhile, tty),
                                    env: env, parents: -> { parents }, clock: -> { @now }, code: -> { CODE })
    [ status, out.string ]
  end

  def check(*flags, env: {})
    status, out = cli("check", REF, *flags, env: env)
    [ status, JSON.parse(out) ]
  end

  def approve(*flags, **options) = cli("approve", REF, *flags, **options)

  def store = PlanSeal.new

  # What a landing leaves behind, which no verb writes yet.
  def seed(**fields)
    sealer = store
    sealer.with_lock { sealer.write_record("area", "example", **fields) }
  end

  def sealed_digest
    sealer = store
    snapshot = sealer.snapshot(FILES)
    sealer.with_lock { sealer.seal(snapshot) }
    snapshot.digest
  end

  def record_path = store.record_path("area", "example")

  def approval = File.exist?(record_path) ? JSON.parse(File.read(record_path))["approval"] : nil

  def sealed_texts
    Dir.glob(File.join(store.root, "**", "plan.md"), File::FNM_DOTMATCH).map { |path| File.read(path) }
  end

  def leftovers = Dir.glob(File.join(store.root, ".tmp-*"), File::FNM_DOTMATCH)

  # Runs the action just before PlanCheck.run, as a second writer would.
  def during_plan_check(action)
    real = PlanCheck.method(:run)
    PlanCheck.singleton_class.remove_method(:run)
    PlanCheck.define_singleton_method(:run) do |*args|
      action.call
      real.call(*args)
    end
    yield
  ensure
    PlanCheck.singleton_class.remove_method(:run)
    PlanCheck.define_singleton_method(:run, real)
  end

  def set_away(session)
    state = CfState.new(host: "claude", project: Dir.pwd, session_id: session)
    state.update({ "availability" => "away" })
  end

  def refused(result, reason)
    status, body = result
    assert_equal [ 1, reason ], [ status, body["reason"] ], body.inspect
  end

  def test_a_hand_copied_plan_asks
    status, body = check
    assert_equal [ 3, "asks", "asks", [] ], [ status, *body.values_at("reason", "status", "changed") ]
    assert_match(/\A\h{64}\z/, body["digest"])
    assert_equal FILES.keys.sort, body["files"]
    ruby, script, *rest = Shellwords.split(body["approve"])
    assert_equal File.realpath(RbConfig.ruby), File.realpath(ruby)
    assert_equal [ "~/.claude/cf/bin/plan_run.rb", "approve", REF ], [ script, *rest ]
  end

  def test_a_missing_plan_is_refused
    status, out = cli("check", "area/nothing")
    refused([ status, JSON.parse(out) ], "missing")
  end

  def test_an_incomplete_plan_is_refused_with_the_lines_and_live_paths
    File.delete(File.join(@dir, "goal.md"))
    status, body = check
    refused([ status, body ], "incomplete")
    assert_includes body["lines"], "goal.md: MISSING or empty (~/.claude/cf/plans/area/example/goal.md)"
    refute(body["lines"].any? { |line| line.include?(".tmp-") })
  end

  def test_a_drive_plan_is_named_before_it_is_called_incomplete
    put("workflow.js", "// ===== ENGINE (do not edit) =====\n")
    refused(check, "drive_plan")
  end

  def test_links_and_oversize_plans_are_refused
    File.delete(File.join(@dir, "inputs/run.sh"))
    File.symlink("/etc/hosts", File.join(@dir, "inputs/run.sh"))
    refused(check, "link")
    File.delete(File.join(@dir, "inputs/run.sh"))
    put("inputs/big", "")
    File.truncate(File.join(@dir, "inputs/big"), PlanLayout::MAX_BYTES + 1)
    refused(check, "too_big")
    FileUtils.mv(@dir, "#{@dir}-real")
    File.symlink("#{@dir}-real", @dir)
    refused(check, "link")
  end

  def test_after_a_yes_check_passes_and_every_listed_change_asks_and_is_named
    status, out = approve
    assert_equal 0, status, out
    assert_equal [ 0, true ], [ check[0], check[1]["ok"] ]
    assert_equal "terminal", approval["how"]
    FILES.each do |rel, body|
      put(rel, rel == "story.json" ? JSON.generate(STORY.merge("hero" => "another")) : "#{body} ")
      status, result = check
      assert_equal [ 3, "changed", [ rel ] ], [ status, result["status"], result["changed"] ], rel
      put(rel, body)
    end
    assert_equal 0, check[0]
  end

  def test_a_change_since_an_unapproved_landing_asks_and_is_named
    seed(landing: { digest: sealed_digest, session: "s" })
    assert_equal [ 3, "asks", [] ], [ check[0], *check[1].values_at("status", "changed") ]
    put("goal.md", "Build something else.\n")
    status, body = check
    assert_equal [ 3, "changed", [ "goal.md" ] ], [ status, *body.values_at("status", "changed") ]
  end

  def test_a_plan_gets_a_notice_from_day_fourteen_that_does_not_block
    approve
    plan = File.join(@dir, "plan.md")
    File.utime(@now, @now - (14 * 86_400) + 1, plan)
    assert_equal [ 0, 13, [] ], [ check[0], *check[1].values_at("age_days", "notices") ]
    File.utime(@now, @now - (14 * 86_400), plan)
    status, body = check
    assert_equal [ 0, 14 ], [ status, body["age_days"] ]
    assert_match(/14 days ago/, body["notices"].first)
  end

  def test_the_screen_shows_what_is_approved
    status, out = approve
    assert_equal 0, status
    assert_includes out, "Plan       area/example\nCame from  no record on this Mac\n"
    assert_includes out, "Folder     ~/.claude/cf/plans/area/example\nFiles      6 files, "
    assert_includes out, "Phases     read as text; nothing has been run\n             Resource floors\n             Build\n"
    assert_includes out, Digest::SHA256.hexdigest(FILES["goal.md"])[0, 8]
    assert_includes out, "Type #{CODE} to approve this exact plan, or press Return to stop: "
    refute_includes out, "Changed    "
    assert_includes approve[1], "Already approved"
  end

  def test_the_screen_shows_the_change_since_the_last_yes
    approve
    put("goal.md", "Build something else.\n")
    out = approve(answer: "")[1]
    assert_includes out, "Came from  changed since you approved it on #{approval['at'][0, 10]}"
    assert_includes out, "Changed    goal.md (diff below)"
    assert_includes out, "-Build the example.\n+Build something else.\n"
  end

  def test_the_screen_never_calls_a_landing_a_yes_from_the_person
    digest = sealed_digest
    seed(landing: { digest: digest, session: "s" })
    assert_includes approve(answer: "")[1], "Came from  made here, never approved\n"

    seed(approval: { layout: "fixed", digest: digest, files: PlanLayout.shas(FILES), how: "landed",
                     at: "2026-01-02T03:04:05Z", host: "claude", session: "s" })
    put("goal.md", "Build something else.\n")
    assert_includes approve(answer: "")[1],
                    "Came from  changed since it was landed here on 2026-01-02, which was not a yes from you\n"
  end

  def test_the_real_code_is_six_plain_characters_and_differs_each_time
    codes = Array.new(2) do
      out = StringIO.new
      PlanRun::CLI.run([ "approve", REF ], out: out, err: StringIO.new, stdin: Terminal.new("", nil, true),
                                           env: {}, parents: -> { [] })
      out.string[/^Type (\S+) to approve/, 1]
    end
    codes.each { |code| assert_match(/\A[ABCDEFGHJKMNPQRSTUVWXYZ23456789]{6}\z/, code) }
    refute_equal(*codes)
  end

  def test_nothing_is_recorded_without_a_person_at_a_terminal
    [ { tty: false }, { env: { "CLAUDECODE" => "1" } }, { parents: [ "claude" ] } ].each do |options|
      status, out = approve(**options)
      assert_equal 1, status
      assert_includes out, "a `!` command inside Claude Code will not work"
      refute_includes out, CODE
      assert_nil approval
    end
  end

  def test_nothing_is_recorded_on_a_wrong_or_empty_code
    [ "AAAAAA", "" ].each do |answer|
      assert_equal 1, approve(answer: answer)[0]
      assert_nil approval
    end
    assert_empty sealed_texts
    assert_empty leftovers
  end

  def test_nothing_is_recorded_on_an_expired_code
    status, out = approve(meanwhile: -> { @now += PlanRun::CODE_SECONDS + 1 })
    assert_equal 1, status
    assert_includes out, "Refused (expired)"
    assert_nil approval
  end

  def test_nothing_is_recorded_when_the_folder_changes_at_the_prompt
    status, out = approve(meanwhile: -> { put("plan.md", "# Edited\n") })
    assert_equal 1, status
    assert_includes out, "Refused (moved)"
    assert_nil approval
    assert_empty sealed_texts
  end

  def test_an_away_session_records_nothing_and_an_active_one_does
    set_away("gone")
    status, out = approve("--host", "claude", "--session", "gone")
    assert_equal 1, status
    assert_includes out, "Refused (away)"
    assert_nil approval

    assert_equal 0, approve("--host", "claude", "--session", "here")[0]
    assert_equal %w[claude here], approval.values_at("host", "session")
  end

  def test_a_session_without_a_host_is_wrong_usage
    status, out = approve("--session", "here")
    assert_equal [ 2, { "error" => "host_required" } ], [ status, JSON.parse(out) ]
    assert_nil approval
    assert_equal [ 2, { "error" => "host_required" } ], check("--session", "here")
  end

  def test_every_printed_command_with_a_session_has_a_host
    body = check(env: { "CLAUDE_CODE_SESSION_ID" => "s1" })[1]
    assert_includes body["approve"], "approve #{REF} --host claude --session s1"
    refute_includes check[1]["approve"], "--"

    launcher = File.join(@home, ".local", "bin", "cf")
    FileUtils.mkdir_p(File.dirname(launcher))
    File.write(launcher, "#!/usr/bin/env ruby\n# change-fabric managed launcher\n")
    assert_equal "cf plan approve #{REF} --host codex --session s2",
                 check("--host", "codex", "--session", "s2")[1]["approve"]
    FileUtils.mkdir_p(File.dirname(record_path))
    File.write(record_path, "cut")
    assert_includes check("--host", "claude", "--session", "s3")[1]["fix"],
                    "cf plan approve #{REF} --host claude --session s3"
  end

  def test_a_damaged_record_is_refused_and_left_alone
    FileUtils.mkdir_p(File.dirname(record_path))
    File.write(record_path, "{\"v\": 1,")
    refused(check, "record_damaged")
    status, out = approve
    assert_equal 1, status
    assert_includes out, "Refused (record_damaged)"
    assert_equal "{\"v\": 1,", File.read(record_path)
    FileUtils.mv(record_path, "#{record_path}.aside")
    assert_equal 3, check[0]
  end

  def test_an_edit_between_the_check_and_the_seal_never_reaches_the_seal
    edit = -> { put("plan.md", "# Slipped in\n") }
    during_plan_check(edit) { assert_equal 1, approve[0] }
    assert_nil approval
    refute_includes sealed_texts, "# Slipped in\n"

    put("plan.md", FILES["plan.md"])
    digest = check[1]["digest"]
    during_plan_check(edit) { assert_equal digest, check[1]["digest"] }
  end

  def test_check_leaves_no_snapshot_behind
    check
    assert_empty leftovers
    File.delete(File.join(@dir, "goal.md"))
    check
    assert_empty leftovers
    assert_nil approval
  end

  def test_escape_codes_do_not_reach_the_output
    put("workflow.js", WORKFLOW.sub('title: "Build" } ]', "title: \"Bu\e[31mild\" } ]"))
    out = approve(answer: "")[1]
    assert_includes out, "Bu[31mild"
    refute_includes out, "\e"

    approve
    put("goal.md", "Build the \e[31mexample.\n")
    out = approve(answer: "")[1]
    assert_includes out, "+Build the [31mexample."
    refute_includes out, "\e"

    put("inputs/a\e[31m", "x")
    status, out = cli("check", REF)
    assert_equal 1, status
    refute_includes out, "\\u001b"
    refute_includes approve[1], "\e"
  end

  def test_bad_usage_exits_two
    { [ "nope", REF ] => "unknown_verb", [ "check" ] => "ref_required", [ "check", "../x" ] => "bad_ref",
      [ "check", "a/b/c" ] => "bad_ref", [ "check", REF, "--only", "x" ] => "unknown_flag",
      [ "check", REF, "--host", "vim" ] => "bad_host" }.each do |argv, code|
      status, out = cli(*argv)
      assert_equal [ 2, code ], [ status, JSON.parse(out)["error"] ], argv.inspect
    end
  end

  def test_cf_plan_flags_reach_the_plan_verbs_not_the_option_parser
    io = StringIO.new
    status = CfCli.run([ "plan", "check", REF, "--only", "Build" ], io: io)
    assert_equal 2, status
    assert_equal "unknown_flag", JSON.parse(io.string.lines.first)["error"]
  end
end
