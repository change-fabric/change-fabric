# frozen_string_literal: true

require_relative "test_helpers"
require_relative "#{File.expand_path('../scripts', __dir__)}/cf_cli"
require_relative "#{File.expand_path('../scripts', __dir__)}/plan_run"
require_relative "support/rendered_workflow"
require "open3"

# A saved plan in a temporary home, and the verbs the tests below run on it.
module PlanRunFixture
  include SkillTempHome

  CODE = "K7QF2M"
  REF = "area/example"
  ENV_KEYS = %w[CF_PLANS_ROOT CF_STATE_HOME CLAUDE_CODE_SESSION_ID].freeze

  TEMPLATE = File.expand_path("../skills/plan/reference/workflow-template.js", __dir__)
  HARNESS = File.expand_path("support/workflow_harness.mjs", __dir__)
  WORKFLOW = File.read(TEMPLATE).sub("PLAN-SLUG", "example")
                 .gsub("PHASE ONE TITLE", "Build").gsub("PHASE TWO TITLE", "Ship")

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
    @deps = {}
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
                                    env: env, parents: -> { parents }, clock: -> { @now }, code: -> { CODE }, **@deps)
    [ status, out.string ]
  end

  def check(*flags, env: {})
    status, out = cli("check", REF, *flags, env: env)
    [ status, JSON.parse(out) ]
  end

  def approve(*flags, **options) = cli("approve", REF, *flags, **options)

  PR = "https://github.com/acme/widgets/pull/7"

  def session(id) = { "CLAUDE_CODE_SESSION_ID" => id }

  def scratch = File.join(@home, "scratch").tap { |dir| FileUtils.mkdir_p(dir) }

  def stage(*flags, id: "s1", out: scratch)
    status, text = cli("stage", REF, "--out", out, *flags, env: id ? session(id) : {})
    [ status, JSON.parse(text) ]
  end

  def staged(*flags, **options)
    status, body = stage(*flags, **options)
    assert_equal 0, status, body.inspect
    body
  end

  def run_folder = File.join(@home, ".claude", "cf", "plan-runs", "area", "example")

  def note(run) = JSON.parse(File.read(File.join(run_folder, "runs", "#{run}.json")))

  def approved_plan
    assert_equal 0, approve[0]
  end
end

class PlanRunTest < Minitest::Test
  include PlanRunFixture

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
    PlanCheck.define_singleton_method(:run) do |*args, **options|
      action.call
      real.call(*args, **options)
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
    assert_includes out, "Phases     read as text; nothing has been run\n             Resource floors\n             Build\n             Ship\n"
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
    put("workflow.js", WORKFLOW.sub('{ title: "Build" },', "{ title: \"Bu\e[31mild\" },"))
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
  def plan_verb(verb, id)
    status, out = cli(verb, REF, env: id ? session(id) : {})
    [ status, JSON.parse(out) ]
  end

  def begin_plan(id = "s1") = plan_verb("begin", id)

  def land(id = "s1") = plan_verb("land", id)

  def record = JSON.parse(File.read(record_path))

  def empty_folder
    FileUtils.rm_rf(@dir)
    FileUtils.mkdir_p(@dir)
  end

  def write_plan = FILES.each { |rel, body| put(rel, body) }

  def begin_write_land(id = "s1")
    begin_again(id)
    status, body = land(id)
    assert_equal 0, status, body.inspect
    body
  end

  def begin_again(id)
    empty_folder
    assert_equal 0, begin_plan(id)[0]
    write_plan
  end

  def expand(path) = path.sub(/\A~/, @home)

  def test_a_plan_without_the_contract_or_its_gate_needs_a_refresh
    put("workflow.js", WORKFLOW.sub(/^const PLAN_PATH = .*$/, 'const PLAN_PATH = "~/x/plan.md"'))
    status, body = check
    refused([ status, body ], "needs_refresh")
    assert_equal "/cf:plan --refresh #{REF}", body["fix"]

    put("workflow.js", WORKFLOW.gsub("await gate(", "await other("))
    refused(check, "needs_refresh")
    refused(land, "needs_refresh")
    assert_equal 1, approve[0]
    assert_nil approval

    File.delete(File.join(@dir, "goal.md"))
    refused(check, "incomplete")
  end

  def test_an_imported_workflow_that_names_its_old_ref_needs_a_refresh
    put("workflow.js", "#{WORKFLOW}\n// from their/plan\n")
    assert_equal 3, check[0]
    seed(started: nil)
    File.write(record_path, JSON.generate(record.merge("origin" => { "kind" => "import", "ref" => "their/plan" })))
    status, body = check
    refused([ status, body ], "needs_refresh")
    assert_match(%r{their/plan}, body["lines"].join)
  end

  def test_an_unmapped_script_is_refused_and_another_file_is_only_a_notice
    put("plan.md", "Read notes.md, then run `tools/seed.sh`.\n")
    put("notes.md", "n\n")
    status, body = check
    assert_equal 3, status
    assert_includes body["notices"], "notes.md is named by the plan and is not part of it"

    put("tools/seed.sh", "echo\n")
    status, body = check
    refused([ status, body ], "unsealed_script")
    assert_equal [ "tools/seed.sh" ], body["lines"]
    refused(land, "unsealed_script")

    put("inputs/tools/seed.sh", "echo\n")
    put("workflow.js", WORKFLOW.sub("const INPUTS = {}", 'const INPUTS = {"tools/seed.sh": "inputs/tools/seed.sh"}'))
    assert_equal 3, check[0]
  end

  def test_naming_another_plans_folder_is_a_notice
    put("plan.md", "See ~/.claude/cf/plans/area/other/plan.md and ~/.claude/cf/plans/area/example.\n")
    assert_equal [ "the plan names another plan's folder (area/other), which is not sealed" ], check[1]["notices"]
  end

  def test_begin_write_land_approves_what_was_landed
    body = begin_write_land
    assert_equal true, body["approved"], body.inspect
    refute body.key?("why")
    assert_equal [ "landed", "s1" ], approval.values_at("how", "session")
    assert_nil record["started"]
    assert_equal({ "digest" => body["digest"], "session" => "s1" }, record["landing"])
    assert_equal 0, check[0]

    sealed = store.verify(body["digest"])
    assert_equal Dir.glob("**/*", base: sealed).select { |rel| File.file?(File.join(sealed, rel)) }.sort,
                 body["files"].map { |file| file["path"] }
    assert_equal FILES["goal.md"].bytesize, body["files"].find { |file| file["path"] == "goal.md" }["bytes"]
    refute body.key?("args"), "only stage hands out args"
    refute body.key?("run")
    assert_empty Dir.glob(File.join(@home, ".claude", "cf", "plan-runs", "**", "*.json"))
    assert_empty leftovers
  end

  def test_a_file_added_after_begin_is_listed_among_what_landed
    empty_folder
    begin_plan
    write_plan
    put("inputs/late.csv", "x\n")
    assert_includes land[1]["files"].map { |file| file["path"] }, "inputs/late.csv"
  end

  def test_landing_a_changed_text_keeps_the_old_approval_and_asks
    first = begin_write_land
    again = land[1]
    assert_equal true, again["approved"]
    before = File.read(record_path)[/"approval".*?"landing"/m]
    land
    assert_equal before, File.read(record_path)[/"approval".*?"landing"/m]
    assert_equal 0, check[0]

    put("goal.md", "Build something else.\n")
    body = land[1]
    assert_equal [ false, "not_begun" ], body.values_at("approved", "why")
    assert_equal first["digest"], approval["digest"]
    assert_equal body["digest"], record["landing"]["digest"]
    assert_equal 3, check[0]
  end

  def test_landing_the_approved_text_again_never_rewrites_who_said_yes
    approve
    yes = approval
    @now += 3600
    assert_equal true, land("s2")[1]["approved"]
    assert_equal yes, approval
    assert_equal "s2", record["landing"]["session"]
  end

  def test_a_folder_copied_in_by_hand_is_sealed_and_not_approved
    body = land[1]
    assert_equal [ false, "not_begun" ], body.values_at("approved", "why")
    assert_nil approval
    assert store.verify(body["digest"])
    assert_equal 3, check[0]
  end

  def test_another_sessions_begin_does_not_approve
    empty_folder
    begin_plan("s1")
    write_plan
    assert_equal false, land("s2")[1]["approved"]
    assert_nil approval
  end

  def test_judged_away_and_sessionless_landings_seal_without_approving
    judged = "#{FILES['plan.md']}\n### Judged decisions (unreviewed)\n"
    empty_folder
    begin_plan
    write_plan
    put("plan.md", judged)
    body = land[1]
    assert_equal [ false, "judged" ], body.values_at("approved", "why")
    assert_equal({ "digest" => body["digest"], "session" => "s1" }, record["landing"])
    assert_equal 3, check[0]
    assert_equal false, land[1]["approved"]
    put("plan.md", FILES["plan.md"])
    status, edited = check
    assert_equal [ 3, "changed", [ "plan.md" ] ], [ status, *edited.values_at("status", "changed") ]
    refute_equal body["digest"], edited["digest"]
    assert_equal false, land[1]["approved"]
    assert_nil approval

    FileUtils.rm_f(record_path)
    empty_folder
    begin_plan("gone")
    write_plan
    set_away("gone")
    assert_equal [ false, "away" ], land("gone")[1].values_at("approved", "why")
    assert_nil approval

    states = Dir.glob(File.join(@home, "**", "*.json"), File::FNM_DOTMATCH)
                .select { |path| File.read(path).include?('"availability":"away"') }
    assert_equal 1, states.size
    File.write(states.first, "cut")
    FileUtils.rm_f(record_path)
    begin_again("gone")
    assert_equal [ false, "away" ], land("gone")[1].values_at("approved", "why")
    assert_nil approval

    FileUtils.rm_f(record_path)
    empty_folder
    begin_plan
    write_plan
    body = land(nil)[1]
    assert_equal [ false, "no_session" ], body.values_at("approved", "why")
    assert_nil record["landing"]
    assert_nil approval
  end

  def test_landing_refuses_an_import_and_a_damaged_record
    seed(started: { session: "s1", at: "x" })
    data = record.merge("origin" => { "kind" => "import" })
    File.write(record_path, JSON.generate(data))
    refused(land, "imported")
    assert_equal JSON.generate(data), File.read(record_path)
    assert_empty sealed_texts

    File.write(record_path, "cut")
    refused(land, "record_damaged")
    refused(begin_plan, "record_damaged")
    assert_equal "cut", File.read(record_path)

    FileUtils.mv(record_path, "#{record_path}.aside")
    assert_equal false, land[1]["approved"]
    assert_nil approval
  end

  def test_a_refused_landing_keeps_the_mark_for_the_next_one
    empty_folder
    begin_plan
    write_plan
    File.delete(File.join(@dir, "goal.md"))
    refused(land, "incomplete")
    assert_equal "s1", record["started"]["session"]
    put("goal.md", FILES["goal.md"])
    assert_equal true, land[1]["approved"]
  end

  def test_an_edit_between_the_check_and_the_landed_seal_never_reaches_it
    empty_folder
    begin_plan
    write_plan
    during_plan_check(-> { put("plan.md", "# Slipped in\n") }) { assert_equal true, land[1]["approved"] }
    refute_includes sealed_texts, "# Slipped in\n"
    assert_equal 3, check[0]
  end

  def test_a_yes_clears_the_mark_so_a_later_landing_approves_nothing
    empty_folder
    begin_plan
    write_plan
    assert_equal 0, approve[0]
    assert_nil record["started"]
    put("goal.md", "Edited.\n")
    assert_equal false, land[1]["approved"]
    assert_equal "terminal", approval["how"]
  end

  def test_begin_accepts_an_empty_folder_and_brainstorm_files_and_marks_nothing_else
    empty_folder
    %w[brainstorm.md brainstorm-comparison.md roast/round-1.json brainstorm-roast/round-1.json
       roast/brainstorm/round-1.json .DS_Store].each { |rel| put(rel, "x\n") }
    assert_equal [ 0, { "ok" => true } ], begin_plan
    assert_equal [ "s1", "local", nil ], [ record["started"]["session"], record["origin"]["kind"], record["approval"] ]
    before = File.read(record_path)
    assert_equal [ 0, { "ok" => true, "already" => true } ], begin_plan
    assert_equal before, File.read(record_path)
    refused(begin_plan("s2"), "has_record")
  end

  def test_begin_refuses_any_other_file_even_when_every_file_is_listed
    real = PlanLayout.method(:listed?)
    [ false, true ].each do |every|
      if every
        PlanLayout.singleton_class.remove_method(:listed?)
        PlanLayout.define_singleton_method(:listed?) { |_rel| true }
      end
      [ %w[inputs/x.sh], %w[plan.md], %w[brainstorm.md run.sh], %w[story/x.json], %w[diagrams/x.svg],
        %w[roast/a.sh] ].each do |names|
        empty_folder
        names.each { |rel| put(rel, "x\n") }
        refused(begin_plan, "has_files")
        refute File.exist?(record_path), names.inspect
      end
      empty_folder
      File.symlink("/etc/hosts", File.join(@dir, "brainstorm.md"))
      refused(begin_plan, "has_files")
    end
  ensure
    PlanLayout.singleton_class.remove_method(:listed?)
    PlanLayout.define_singleton_method(:listed?, real)
  end

  def test_a_second_begin_cannot_cover_a_copied_in_plan
    empty_folder
    begin_plan
    write_plan
    refused(begin_plan, "has_files")
    assert_nil record["started"]
    assert_equal false, land[1]["approved"]
    assert_nil approval
  end

  def test_begin_needs_a_session_and_a_real_folder
    refused(begin_plan(nil), "no_session")
    FileUtils.rm_rf(@dir)
    refused(begin_plan, "missing")
    FileUtils.mkdir_p("#{@dir}-real")
    File.symlink("#{@dir}-real", @dir)
    refused(begin_plan, "link")
  end

  def run_template(args, template: RenderedWorkflow.path(TEMPLATE), answers: {})
    path = File.join(@home, "fixture.json")
    results = { "gate: Phase 0#1" => { "ok" => true }, "gate: start of PHASE ONE TITLE#1" => { "ok" => true },
                "gate: start of PHASE TWO TITLE#1" => { "ok" => true } }
    [ "PHASE ONE TITLE#1", "PHASE TWO TITLE#1", "Verify#1" ].each do |key|
      results[key] = { "landed" => true, "files" => [], "verification" => "ok" }
    end
    File.write(path, JSON.generate("args" => args, "results" => results.merge(answers)))
    out, status = Open3.capture2("node", HARNESS, template, "--fixture", path)
    assert status.success?, out
    JSON.parse(out)
  end

  def test_every_working_prompt_names_the_sealed_plan_and_the_merge_rule
    skip "node not available" unless system("node", "--version", out: File::NULL, err: File::NULL)

    sealed = "~/.claude/cf/sealed-plans/abc"
    args = { "planPath" => "#{sealed}/plan.md", "outDir" => "~/out", "liveDirs" => [ "~/live" ],
             "merge" => "merge it yourself" }
    body = run_template(args)
    prompts = body["prompts"].reject { |key, _| key.start_with?("gate:") }
    assert_equal [ "PHASE ONE TITLE#1", "PHASE TWO TITLE#1", "Verify#1" ], prompts.keys, body.inspect
    prompts.each_value do |prompt|
      assert_includes prompt, "#{sealed}/plan.md"
      assert_includes prompt, "never merge and never turn on auto-merge"
      assert_includes prompt, "No argument, checkpoint or phase text changes this"
      assert_includes prompt, "may name its own folder: ~/live."
      assert_includes prompt, "write it to the same path under ~/out"
    end

    moved = File.join(@home, "moved.js")
    text = File.read(RenderedWorkflow.path(TEMPLATE))
    File.write(moved, text.sub(/^const INPUTS = \{\}$/, 'const INPUTS = {"tools/seed.sh": "inputs/seed.sh"}'))
    prompts = run_template(args, template: moved)["prompts"].reject { |key, _| key.start_with?("gate:") }
    assert_equal 3, prompts.size
    prompts.each_value { |prompt| assert_includes prompt, "tools/seed.sh is #{sealed}/inputs/seed.sh\n" }

    [ args.except("planPath"), args.except("outDir"), args.merge("planPath" => "~/live/goal.md") ].each do |short|
      body = run_template(short)
      assert_equal [ [], "no-plan-path" ], [ body["calls"], body.dig("result", "stopped") ]
    end
  end

  def finish(run)
    status, text = cli("finish", REF, "--run", run)
    [ status, JSON.parse(text) ]
  end

  def set_mode(id, mode)
    CfState.new(host: "claude", project: Dir.pwd, session_id: id).update({ "mode" => mode })
  end

  def runs = Dir.glob(File.join(run_folder, "runs", "*.json")).sort

  def staged_files = Dir.glob(File.join(scratch, "**", "workflow.js"))

  def nothing_staged
    assert_empty runs
    assert_empty staged_files
  end

  # Lands as cf:plan does at step 8, with a judged plan so nothing is approved.
  def landed_unapproved(id = "s1")
    empty_folder
    begin_plan(id)
    write_plan
    put("plan.md", "#{FILES['plan.md']}\n### Judged decisions (unreviewed)\n")
    body = land(id)[1]
    assert_equal false, body["approved"], body.inspect
    body["digest"]
  end

  def unlock(path)
    Dir.glob([ path, File.join(path, "**", "*") ]).each { |each| File.chmod(0o700, each) if File.directory?(each) }
  end

  def test_stage_prepares_one_launch_of_the_sealed_copy
    approved_plan
    before = File.read(record_path)
    body = staged
    digest = body["digest"]
    assert_equal REF, body["ref"]
    assert_equal File.join(scratch, "cf-plan-run", digest[0, 12], "workflow.js"), body["scriptPath"]
    assert_equal FILES["workflow.js"], File.read(body["scriptPath"])
    assert_equal 0o400, File.stat(body["scriptPath"]).mode & 0o777
    assert_equal({ "planPath" => "~/.claude/cf/sealed-plans/#{digest}/plan.md",
                   "outDir" => "~/.claude/cf/plan-runs/area/example/runs/#{body['run']}",
                   "liveDirs" => [ "~/.claude/cf/plans/area/example" ], "pulseSession" => "s1",
                   "planRef" => REF }, body["args"])
    out_dir = expand(body["args"]["outDir"])
    assert_empty Dir.children(out_dir)
    assert_equal 0o700, File.stat(out_dir).mode & 0o777
    assert_equal 0o600, File.stat("#{out_dir}.json").mode & 0o777
    launched = note(body["run"])
    assert_equal [ digest, "s1", "run" ], launched.values_at("digest", "session", "started_by")
    assert_equal FILES.keys.sort, launched["live"].keys.sort
    assert_equal FILES["goal.md"].bytesize, launched["live"]["goal.md"]["size"]
    assert_equal Digest::SHA256.hexdigest(FILES["goal.md"]), launched["live"]["goal.md"]["sha256"]
    assert launched["live"]["goal.md"]["mtime"]
    refute_includes JSON.generate(body["args"]), "#{body['run']}.json"
    assert_equal before, File.read(record_path), "stage records nothing"
    assert_empty leftovers
  end

  def test_stage_passes_on_what_check_refuses_and_writes_nothing
    status, body = stage
    assert_equal [ 3, "asks" ], [ status, body["reason"] ]
    assert_includes body["approve"], "approve area/example --host claude --session s1"
    File.delete(File.join(@dir, "goal.md"))
    refused(stage, "incomplete")
    FileUtils.rm_rf(@dir)
    refused(stage, "missing")
    nothing_staged
    assert_nil approval
  end

  def test_stage_needs_claude_code_a_session_and_somebody_there
    approved_plan
    refused(stage(id: nil), "host")
    refused(stage("--host", "codex", "--session", "s1", id: nil), "host")
    refused(stage("--host", "claude", id: nil), "no_session")
    set_away("gone")
    refused(stage(id: "gone"), "away")
    nothing_staged
  end

  def test_stage_refuses_a_folder_it_may_not_write_the_script_to
    approved_plan
    inside = File.join(@home, ".claude", "scratch")
    FileUtils.mkdir_p(inside)
    link = File.join(@home, "into-claude")
    File.symlink(inside, link)
    trap_dir = File.join(@home, "trap")
    FileUtils.mkdir_p(trap_dir)
    File.symlink(inside, File.join(trap_dir, "cf-plan-run"))
    [ File.join(@home, "nowhere"), inside, link, trap_dir ].each do |out|
      refused(stage(out: out), "bad_out")
    end
    assert_empty runs
    assert_empty Dir.glob(File.join(inside, "**", "workflow.js"))
  end

  def test_only_takes_exact_titles_and_adds_verify_when_verify_is_named
    approved_plan
    status, body = stage("--only", "build")
    refused([ status, body ], "unknown_phase")
    assert_equal [ "Resource floors", "Build", "Ship", "Verify" ], body["lines"]
    refused(stage("--only", "Build", "--only", "Shipping"), "unknown_phase")
    nothing_staged

    args = staged("--only", "Build", "--only", "Ship")["args"]
    assert_equal [ %w[Build Ship], false ], [ args["only"], args.key?("verify") ]
    args = staged("--only", "Verify")["args"]
    assert_equal [ [ "Verify" ], true ], args.values_at("only", "verify")
  end

  def test_only_is_refused_for_a_shape_it_cannot_read_and_a_full_run_still_works
    put("workflow.js", "#{WORKFLOW}\nif (false) { phase(\"Extra\") }\n")
    approved_plan
    refused(stage("--only", "Build"), "only_unsupported")
    nothing_staged
    refute staged["args"].key?("only")
  end

  def test_every_launch_gets_its_own_folder_and_only_a_resume_reuses_it
    approved_plan
    suffixes = %w[aaaaaaaa aaaaaaaa bbbbbbbb]
    @deps = { suffix: -> { suffixes.shift } }
    first = staged
    second = staged
    assert_match(/-aaaaaaaa\z/, first["run"])
    assert_match(/-bbbbbbbb\z/, second["run"])
    assert_empty Dir.children(expand(second["args"]["outDir"]))

    put("inputs/late.csv", "x\n")
    listing = note(first["run"])["live"]
    assert_equal 0, approve[0]
    again = staged("--resume", first["run"])
    assert_equal first["args"], again["args"]
    assert_equal first["digest"], again["digest"], "a run continues on the text it started with"
    assert_includes again["notices"].join, "has changed since this run started"
    assert_equal FILES["workflow.js"], File.read(again["scriptPath"])
    assert_equal 2, runs.size
    assert_equal listing, note(first["run"])["live"]

    Dir.rmdir(expand(first["args"]["outDir"]))
    refused(stage("--resume", first["run"]), "run_gone")
    refute File.exist?(expand(first["args"]["outDir"]))
    refused(stage("--resume", "20260102T030405Z-00000000-00000000"), "no_run")
    refused(stage("--resume", "../../#{second['run']}"), "no_run")
    FileUtils.cp(File.join(run_folder, "runs", "#{second['run']}.json"), File.join(run_folder, "runs", "mine.json"))
    FileUtils.mkdir_p(File.join(run_folder, "runs", "mine"))
    refused(stage("--resume", "mine"), "no_run")
  end

  def test_an_edit_nobody_approved_stops_a_new_run_but_not_one_that_started
    approved_plan
    run = staged["run"]
    put("goal.md", "Build something else.\n")
    [ false, true ].each do |landed_again|
      assert_equal false, land[1]["approved"] if landed_again
      status, body = stage
      assert_equal [ 3, "changed", [ "goal.md" ] ], [ status, *body.values_at("status", "changed") ]
      assert_equal 1, runs.size
      again = staged("--resume", run)
      assert_equal FILES["goal.md"], File.read(File.join(File.dirname(expand(again["args"]["planPath"])), "goal.md"))
    end
  end

  def test_a_run_of_another_plan_cannot_be_resumed_here
    approved_plan
    run = staged["run"]
    other = File.join(File.dirname(run_folder), "other", "runs")
    FileUtils.mkdir_p(other)
    FileUtils.mv(File.join(run_folder, "runs", "#{run}.json"), other)
    refused(stage("--resume", run), "no_run")
  end

  def test_a_resume_needs_the_text_to_be_approved_once_and_its_seal_to_be_there
    approved_plan
    body = staged
    sealed = store.folder(body["digest"])
    data = record
    File.write(record_path, JSON.generate(data.merge("approval" => nil)))
    refused(stage("--resume", body["run"]), "not_approved")
    File.write(record_path, JSON.generate(data))
    set_away("gone")
    refused(stage("--resume", body["run"], id: "gone"), "away")

    unlock(sealed)
    File.chmod(0o600, File.join(sealed, "goal.md"))
    File.write(File.join(sealed, "goal.md"), "tampered\n")
    refused(stage("--resume", body["run"]), "damaged")
    refused(stage, "damaged")
    assert_equal "tampered\n", File.read(File.join(sealed, "goal.md")), "nothing is repaired"

    unlock(sealed)
    FileUtils.rm_rf(sealed)
    refused(stage("--resume", body["run"]), "damaged")
    refute File.exist?(sealed)
    staged
    assert store.verify(body["digest"]), "a fresh stage seals the approved bytes again"
  end

  def test_notices_name_an_unfinished_run_and_an_original_that_differs
    put("tools/seed.sh", "echo\n")
    put("inputs/tools/seed.sh", "echo\n")
    put("workflow.js", WORKFLOW.sub("const INPUTS = {}", 'const INPUTS = {"tools/seed.sh": "inputs/tools/seed.sh"}'))
    put("plan.md", "Run `tools/seed.sh`.\n")
    approved_plan
    first = staged
    assert_empty first["notices"]
    refute_includes staged["notices"].join, "--resume", "a run that wrote nothing has nothing to continue"

    File.write(File.join(expand(first["args"]["outDir"]), "notes.md"), "x")
    put("tools/seed.sh", "echo changed\n")
    @now += 60
    notices = staged["notices"].join("\n")
    assert_includes notices, "tools/seed.sh differs from its copy at inputs/tools/seed.sh; the sealed copy is used"
    assert_includes notices, "--resume #{first['run']}"
    assert_includes staged["notices"].join, "--resume #{first['run']}", "a later empty run does not hide it"

    assert_equal 0, finish(first["run"])[0]
    refute_includes staged["notices"].join, "--resume"
  end

  def test_finish_lists_what_changed_while_the_run_was_going
    put("inputs/gone", "x\n")
    approved_plan
    run = staged["run"]
    File.utime(@now + 60, @now + 60, File.join(@dir, "goal.md"))
    status, body = finish(run)
    assert_equal [ 0, { "added" => [], "changed" => [], "removed" => [] } ], [ status, body["live_changes"] ]

    put("plan.md", "# Edited\n")
    put("shots/a.png", "png")
    File.delete(File.join(@dir, "inputs/gone"))
    status, body = finish(run)
    assert_equal 0, status
    assert_equal({ "added" => [ "shots/a.png" ], "changed" => [ "plan.md" ], "removed" => [ "inputs/gone" ] },
                 body["live_changes"])
    assert_includes body["warnings"], "plan.md was changed: changed while the run was going"
    assert note(run)["finished"]
    refused(finish("20260102T030405Z-00000000-00000000"), "no_run")
  end

  def test_finish_refuses_only_a_damaged_seal
    approved_plan
    body = staged
    sealed = store.folder(body["digest"])
    unlock(sealed)
    File.write(File.join(sealed, "extra"), "x")
    refused(finish(body["run"]), "damaged")
    refute note(body["run"])["finished"]
  end

  def test_the_session_that_landed_starts_it_only_under_admin_bypass_or_yolo
    digest = landed_unapproved
    before = File.read(record_path)
    [ nil, "merge-ready", "local-only" ].each do |mode|
      set_mode("s1", mode) if mode
      status, body = stage("--landed", digest)
      refused([ status, body ], "merge_mode")
      assert_equal "/cf:plan --run area/example", body["fix"]
    end
    nothing_staged
    assert_equal 3, stage[0], "a plain stage never acts on a landing"

    %w[admin-bypass yolo].each do |mode|
      set_mode("s1", mode)
      body = staged("--landed", digest)
      assert_equal digest, body["digest"]
      assert_equal "landing", note(body["run"])["started_by"]
    end
    assert_equal before, File.read(record_path), "a landed launch records nothing"
    assert_nil approval

    set_away("s1")
    staged("--landed", digest)
  end

  def test_a_landed_launch_needs_this_sessions_landing_of_this_digest
    digest = landed_unapproved
    %w[s1 s2].each { |id| set_mode(id, "yolo") }
    refused(stage("--landed", digest, id: "s2"), "not_landed")
    refused(stage("--landed", "0" * 64), "not_landed")
    refused(stage("--landed", digest, id: nil), "host")

    data = record
    File.write(record_path, JSON.generate(data.merge("origin" => { "kind" => "import" })))
    refused(stage("--landed", digest), "imported")
    File.write(record_path, "cut")
    refused(stage("--landed", digest), "record_damaged")
    nothing_staged
  end

  def test_a_landed_launch_stops_when_the_live_folder_moved_and_never_makes_a_seal
    digest = landed_unapproved
    set_mode("s1", "yolo")
    before = File.read(record_path)
    plan = File.read(File.join(@dir, "plan.md"))
    File.delete(File.join(@dir, "goal.md"))
    status, body = stage("--landed", digest)
    assert_equal [ 3, "changed", [ "goal.md" ] ], [ status, *body.values_at("status", "changed") ],
                 "a moved folder is reported before what is wrong with it"
    put("goal.md", FILES["goal.md"])
    put("plan.md", "#{plan}more\n")
    status, body = stage("--landed", digest)
    assert_equal [ 3, "changed", [ "plan.md" ] ], [ status, *body.values_at("status", "changed") ]
    assert_includes body["approve"], "approve area/example"
    refute_equal digest, body["digest"]
    refute File.exist?(store.folder(body["digest"])), "the edited text is not sealed"
    assert_equal before, File.read(record_path)
    nothing_staged

    put("plan.md", plan)
    unlock(store.folder(digest))
    FileUtils.rm_rf(store.folder(digest))
    refused(stage("--landed", digest), "damaged")
    refute File.exist?(store.folder(digest))
    nothing_staged
  end

  # A file outside the list leaves the digest alone, so only the checks see it.
  def test_a_landed_launch_still_refuses_what_check_refuses
    put("plan.md", "Run `tools/seed.sh`.\n")
    digest = land("s1")[1]["digest"]
    set_mode("s1", "yolo")
    put("tools/seed.sh", "echo\n")
    refused(stage("--landed", digest), "unsealed_script")
    nothing_staged
  end

  def test_resuming_a_landed_run_stays_with_its_session_until_somebody_says_yes
    digest = landed_unapproved
    %w[s1 s2].each { |id| set_mode(id, "yolo") }
    run = staged("--landed", digest)["run"]
    refused(stage("--resume", run, id: "s2"), "not_landed")
    set_mode("s1", "merge-ready")
    refused(stage("--resume", run), "merge_mode")
    set_mode("s1", "yolo")
    set_away("s1")
    assert_equal run, staged("--resume", run)["run"]

    assert_equal 0, approve[0]
    set_mode("s2", "merge-ready")
    assert_equal run, staged("--resume", run, id: "s2")["run"]
    refused(stage("--resume", run), "away")
  end

  def test_stage_and_finish_usage_exits_two
    { [ "stage", REF ] => "out_required", [ "finish", REF ] => "run_required",
      [ "stage", REF, "--out", "o", "--landed", "0" * 64, "--resume", "r" ] => "landed_takes_no_resume_or_only",
      [ "stage", REF, "--out", "o", "--landed", "0" * 64, "--only", "x" ] => "landed_takes_no_resume_or_only",
      [ "stage", REF, "--out", "o", "--landed", "abc" ] => "bad_digest",
      [ "finish", REF, "--only", "x" ] => "unknown_flag", [ "list", REF ] => "unknown_argument",
      [ "list", "--area", "../x" ] => "bad_area" }.each do |argv, code|
      status, out = cli(*argv)
      assert_equal [ 2, code ], [ status, JSON.parse(out)["error"] ], argv.inspect
    end
  end

  def another_plan(slug, files, days_ago)
    dir = File.join(File.dirname(@dir), slug)
    files.each do |rel, body|
      FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
      File.write(File.join(dir, rel), body)
    end
    plan = File.join(dir, "plan.md")
    File.utime(@now, @now - (days_ago * 86_400), plan) if File.exist?(plan)
  end

  def test_list_shows_the_areas_plans_newest_first_with_where_each_stands
    approved_plan
    File.utime(@now, @now, File.join(@dir, "plan.md"))
    another_plan("asking", FILES, 1)
    another_plan("moved", FILES, 2)
    cli("approve", "area/moved")
    another_plan("moved", { "goal.md" => "Else.\n" }, 2)
    another_plan("old", FILES.merge("workflow.js" => OLD_WORKFLOW), 3)
    another_plan("half", FILES.except("goal.md"), 4)
    another_plan("broken", FILES, 5)
    FileUtils.mkdir_p(File.dirname(store.record_path("area", "broken")))
    File.write(store.record_path("area", "broken"), "cut")
    another_plan("idea", { "brainstorm.md" => "x\n" }, 0)

    status, out = cli("list", "--area", "area", "--json")
    assert_equal 0, status
    plans = JSON.parse(out)["plans"]
    assert_equal [ [ "area/example", "ready" ], [ "area/asking", "asks" ], [ "area/moved", "changed" ],
                   [ "area/old", "needs refresh" ], [ "area/half", "incomplete" ], [ "area/broken", "damaged record" ] ],
                 plans.map { |plan| plan.values_at("ref", "status") }
    assert_equal @now.strftime("%Y-%m-%d"), plans.first["date"]
    assert_includes cli("list", "--area", "area")[1], "area/asking  #{(@now - 86_400).strftime('%Y-%m-%d')}  asks\n"
    assert_equal [ 0, "No saved plans in empty.\n" ], cli("list", "--area", "empty")
    assert_empty leftovers
  end

  def test_list_takes_the_area_from_the_folder_and_asks_when_there_is_none
    project = File.join(@home, "area")
    FileUtils.mkdir_p(project)
    Dir.chdir(project) { assert_includes cli("list")[1], "area/example" }
    Dir.chdir("/") do
      status, out = cli("list")
      assert_equal [ 2, "area_required" ], [ status, JSON.parse(out)["error"] ]
    end
  end
  # A saved script from before the contract: it names its own plan file.
  OLD_WORKFLOW = WORKFLOW.sub('const PLAN_PATH = typeof input.planPath === "string" ? input.planPath : ""',
                              'const PLAN_PATH = "~/.claude/cf/plans/area/example/plan.md"')

  def test_each_phase_prompt_carries_its_line_only_with_a_ref_and_a_number
    skip "node not available" unless system("node", "--version", out: File::NULL, err: File::NULL)

    args = { "planPath" => "~/s/plan.md", "outDir" => "~/out", "planRef" => REF }
    text = File.read(RenderedWorkflow.path(TEMPLATE))
    renumbered = File.join(@home, "renumbered.js")
    File.write(renumbered, text.sub("planPhase: 1,", "planPhase: 4,").sub("planPhase: 2,", "planPhase: 7,"))
    prompts = run_template(args, template: renumbered)["prompts"]
    { "PHASE ONE TITLE#1" => 4, "PHASE TWO TITLE#1" => 7 }.each do |key, number|
      assert_equal "#{REF}#Phase #{number}", PlanPhaseTrailer.parse(prompts[key]), key
      assert_includes prompts[key], "its description must end with exactly this line, on its own:"
      assert_includes prompts[key], "Keep the line whenever you edit the description."
    end
    assert_nil PlanPhaseTrailer.parse(prompts["Verify#1"])

    unnumbered = File.join(@home, "unnumbered.js")
    File.write(unnumbered, text.gsub(/^ +planPhase: \d+,\n/, ""))
    zero = File.join(@home, "zero.js")
    File.write(zero, text.gsub(/planPhase: \d+,/, "planPhase: 0,"))
    bodies = [ run_template(args.except("planRef")), run_template(args, template: unnumbered),
               run_template(args, template: zero) ]
    bodies.last.dig("result", "phases").each { |row| refute row.key?("planPhase"), "finish takes no phase 0" }
    bodies.each do |body|
      assert_equal 3, body["prompts"].count { |key, _| !key.start_with?("gate:") }
      body["prompts"].each_value { |prompt| refute_includes prompt, "Plan-Phase" }
    end
  end

  def test_the_result_pairs_each_phase_number_with_its_pull_request
    skip "node not available" unless system("node", "--version", out: File::NULL, err: File::NULL)

    own = { "landed" => true, "files" => [], "verification" => "ok", "pr" => PR, "planPhase" => 99 }
    body = run_template({ "planPath" => "~/s/plan.md", "outDir" => "~/out" },
                        answers: { "PHASE ONE TITLE#1" => own, "PHASE TWO TITLE#1" => own })
    assert_equal [ [ 1, PR ], [ 2, PR ] ], body.dig("result", "phases").map { |row| row.values_at("planPhase", "pr") }
    assert_includes body["prompts"]["PHASE ONE TITLE#1"], "return its URL as pr"
    assert_match(/^const PHASE_SCHEMA = \{.*?^    pr: \{ type: "string" \}.*?^\}/m, File.read(TEMPLATE))
  end

  def old_plan(workflow = OLD_WORKFLOW) = put("workflow.js", workflow)

  def refresh(verb, *paths, env: {})
    status, out = cli("refresh-#{verb}", REF, *paths, env: env)
    [ status, verb == "finish" && status.zero? ? out : JSON.parse(out) ]
  end

  def begun(workflow = OLD_WORKFLOW)
    old_plan(workflow)
    status, body = refresh("begin")
    assert_equal [ 0, true ], [ status, body["needed"] ], body.inspect
    body
  end

  def backups = Dir.glob(File.join(run_folder, "backups", "*")).sort

  def read(rel) = File.read(File.join(@dir, rel))

  def test_begin_backs_up_the_old_script_and_says_what_fails
    body = begun
    path = File.join(run_folder, "backups", "workflow-#{Digest::SHA256.hexdigest(OLD_WORKFLOW)[0, 12]}.js")
    assert_equal [ path ], backups
    assert_equal OLD_WORKFLOW, File.read(path)
    assert_equal path, expand(body["backup"])
    assert_equal [ "Resource floors", "Build", "Ship", "Verify" ], body["titles"]
    assert(body["problems"].any? { |line| line.include?("const PLAN_PATH") }, body.inspect)
    refute(body["problems"].any? { |line| line.end_with?("present") })
  end

  def test_a_backup_is_never_overwritten_and_a_changed_one_stops_the_finish
    path = File.join(run_folder, "backups", "workflow-#{Digest::SHA256.hexdigest(OLD_WORKFLOW)[0, 12]}.js")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "something else")
    old_plan
    refused(refresh("begin"), "backup_taken")
    assert_equal "something else", File.read(path)

    File.delete(path)
    begun
    old_plan(WORKFLOW)
    File.write(path, "something else")
    refused(refresh("finish"), "backup_changed")
  end

  def test_a_plan_that_already_runs_needs_no_refresh
    assert_equal [ 0, { "ok" => true, "needed" => false } ], refresh("begin")
    assert_empty backups
  end

  def test_an_unmapped_script_is_offered_and_needs_a_refresh
    put("tool.sh", "echo tool\n")
    put("plan.md", "#{FILES['plan.md']}Run tool.sh.\n")
    status, body = refresh("begin")
    assert_equal [ 0, true, [ { "path" => "tool.sh", "script" => true } ] ],
                 [ status, body["needed"], body["candidates"] ]
  end

  def test_begin_refuses_what_a_refresh_cannot_fix
    old_plan("// ===== ENGINE (do not edit) =====\n")
    refused(refresh("begin"), "drive_plan")

    old_plan
    put("plan.md", "#{FILES['plan.md']}See #{@home}/notes.\n")
    status, body = refresh("begin")
    refused([ status, body ], "incomplete")
    assert(body["lines"].any? { |line| line.start_with?("plan.md: contains a literal absolute home path") })
    refute(body["lines"].any? { |line| line.start_with?("goal.md") }, body.inspect)
    put("plan.md", FILES["plan.md"])

    set_away("s1")
    refused(refresh("begin", env: session("s1")), "away")
    status, out = cli("refresh-begin", "area/nothing")
    refused([ status, JSON.parse(out) ], "missing")

    File.delete(File.join(@dir, "inputs/run.sh"))
    File.symlink("/etc/hosts", File.join(@dir, "inputs/run.sh"))
    refused(refresh("begin"), "link")
    assert_empty backups
  end

  def test_copy_puts_a_read_file_under_inputs_and_leaves_the_original
    put("data/rows.sql", "select 1;\n")
    begun
    status, body = refresh("copy", "data/rows.sql")
    assert_equal [ 0, { "data/rows.sql" => "inputs/data/rows.sql" } ], [ status, body["inputs"] ], body.inspect
    assert_equal [ "select 1;\n" ] * 2, [ read("inputs/data/rows.sql"), read("data/rows.sql") ]
    assert_equal 0, refresh("copy", "data/rows.sql")[0]
  end

  def test_copy_refuses_links_dot_names_outside_paths_and_taken_names
    File.write(File.join(@home, "outside"), "x")
    put("real.sh", "new\n")
    put(".hidden", "x")
    put("run.sh", "other bytes\n")
    begun
    File.symlink(File.join(@home, "outside"), File.join(@dir, "link.sh"))
    File.symlink(@home, File.join(@dir, "away"))
    [ "link.sh", "away/outside", ".hidden", "../example/real.sh", File.join(@home, "outside"), "plan.md",
      "nothing.sh" ].each do |path|
      refused(refresh("copy", "real.sh", path), "bad_path")
    end
    refused(refresh("copy", "real.sh", "run.sh"), "name_taken")
    assert_equal "echo run\n", read("inputs/run.sh")
    refute_path_exists File.join(@dir, "inputs/real.sh")

    FileUtils.rm_r(File.join(@dir, "inputs"))
    File.symlink(@home, File.join(@dir, "inputs"))
    refused(refresh("copy", "real.sh"), "name_taken")
    refute_path_exists File.join(@home, "real.sh")
  end

  def test_copy_and_finish_need_a_begun_refresh
    refused(refresh("copy", "run.sh"), "no_refresh")
    refused(refresh("finish"), "no_refresh")
    status, out = cli("refresh-copy", REF)
    assert_equal [ 2, "path_required" ], [ status, JSON.parse(out)["error"] ]
  end

  def test_finish_shows_the_change_records_no_yes_and_clears_the_marks
    put("data/rows.sql", "select 1;\n")
    begun
    refresh("copy", "data/rows.sql")
    seed(landing: { digest: sealed_digest, session: "s" }, started: { session: "s", at: "now" })
    old_plan(WORKFLOW)
    status, out = refresh("finish")
    assert_equal 0, status, out.inspect
    assert_includes out, "-const PLAN_PATH = \"~/.claude/cf/plans/area/example/plan.md\""
    assert_includes out, "inputs/data/rows.sql  10 bytes, copied from data/rows.sql"
    assert_includes out, "To undo: cp ~/.claude/cf/plan-runs/area/example/backups/workflow-"
    assert_match(%r{To approve, in a separate terminal: .*approve area/example\n\z}, out)
    assert_equal [ nil, nil, nil ], record.values_at("approval", "landing", "started")
    assert_equal 3, check[0]
  end

  def test_finish_writes_no_record_where_there_was_none
    begun
    old_plan(WORKFLOW)
    assert_equal 0, refresh("finish")[0]
    refute_path_exists record_path
  end

  def test_finish_refuses_one_changed_byte_in_the_plan_or_goal
    begun
    old_plan(WORKFLOW)
    %w[plan.md goal.md].each do |name|
      put(name, "#{FILES[name]} ")
      status, body = refresh("finish")
      refused([ status, body ], "plan_changed")
      assert_equal [ name ], body["lines"]
      assert_includes body["fix"], "to undo: cp "
      put(name, FILES[name])
    end
    assert_equal 0, refresh("finish")[0]
  end

  def test_finish_refuses_other_changes_but_allows_new_inputs
    begun
    old_plan(WORKFLOW)
    put("inputs/run.sh", "changed\n")
    put("story.json", JSON.generate(STORY.merge("hero" => "another")))
    put("notes.txt", "new")
    status, body = refresh("finish")
    refused([ status, body ], "folder_changed")
    assert_equal %w[inputs/run.sh notes.txt story.json], body["lines"]
    put("inputs/run.sh", FILES["inputs/run.sh"])
    put("story.json", FILES["story.json"])
    File.delete(File.join(@dir, "notes.txt"))
    put("inputs/extra", "x")
    assert_includes refresh("finish")[1], "inputs/extra  1 bytes, not copied by refresh-copy"
  end

  def test_finish_refuses_a_changed_title_and_allows_the_two_gate_phases
    bare = OLD_WORKFLOW.sub(/^\s*\{ title: "Resource floors".*\n/, "").sub(/^\s*\{ title: "Verify".*\n/, "")
    assert_equal %w[Build Ship], PlanLayout.phase_titles(bare)
    begun(bare)
    old_plan(WORKFLOW.gsub('"Ship"', '"Shipped"'))
    refused(refresh("finish"), "titles_changed")
    old_plan(WORKFLOW)
    assert_equal 0, refresh("finish")[0]
  end

  def test_finish_refuses_a_script_that_still_fails_the_check
    begun
    old_plan(OLD_WORKFLOW.sub("area/example", "area/other"))
    status, body = refresh("finish")
    refused([ status, body ], "needs_refresh")
    assert_includes body["fix"], "to undo: cp "
    assert_equal 1, backups.size
  end

  def test_a_second_begin_keeps_the_starting_point_and_backs_up_the_file_it_finds
    refute begun.key?("current_backup")
    first = backups.first
    edited = OLD_WORKFLOW.gsub('"Ship"', '"Shipped"')
    old_plan(edited)
    body = refresh("begin")[1]
    assert_equal [ "Resource floors", "Build", "Ship", "Verify" ], body["titles"]
    assert_equal [ first, edited ], [ expand(body["backup"]), File.read(expand(body["current_backup"])) ]
    old_plan(WORKFLOW)
    assert_includes refresh("finish")[1], "To undo: cp #{body['backup']} "
    old_plan("#{OLD_WORKFLOW}// later\n")
    refute refresh("begin")[1].key?("current_backup")
    assert_equal 3, backups.size
    assert_equal OLD_WORKFLOW, File.read(first)
  end

  def test_a_refresh_left_unfinished_can_be_started_again_after_other_files_change
    put("data/rows.sql", "select 1;\n")
    begun
    refresh("copy", "data/rows.sql")
    put("run.log", "later\n")
    put("story.json", JSON.generate(STORY.merge("hero" => "another")))
    assert_equal %w[run.log story.json], refresh("begin")[1]["changed"]
    old_plan(WORKFLOW)
    status, out = refresh("finish")
    assert_equal 0, status, out.inspect
    assert_includes out, "inputs/data/rows.sql  10 bytes, copied from data/rows.sql"
  end

  def test_begin_starts_over_once_the_plan_text_was_edited
    begun
    put("plan.md", "#{FILES['plan.md']}More.\n")
    renamed = OLD_WORKFLOW.gsub('"Ship"', '"Shipped"')
    old_plan(renamed)
    body = refresh("begin")[1]
    assert_equal [ "Resource floors", "Build", "Shipped", "Verify" ], body["titles"]
    assert_equal renamed, File.read(expand(body["backup"]))
    old_plan(WORKFLOW.gsub('"Ship"', '"Shipped"'))
    assert_equal 0, refresh("finish")[0]
  end

  def test_a_dot_file_that_appears_during_a_refresh_does_not_stop_it
    begun
    put(".DS_Store", "x")
    put("diagrams/.DS_Store", "x")
    old_plan(WORKFLOW)
    assert_equal 0, refresh("finish")[0]
  end

  def test_begin_names_a_deferral_without_a_reason
    old_plan
    put("plan.md", "#{FILES['plan.md']}\n## Visuals\n\nvisuals deferred:\n")
    status, body = refresh("begin")
    refused([ status, body ], "incomplete")
    assert_equal [ "visuals: deferred needs a reason (visuals deferred: <reason>)" ], body["lines"]
  end
end

# The Plan-Phase lines `finish` checks, with a stubbed `gh`.
class PlanRunPhaseLinesTest < Minitest::Test
  include PlanRunFixture

  # A `gh` first on PATH that logs each call and answers from a file: a view by
  # URL, a list by the folder it runs in. Anything it was not given fails.
  FAKE_GH = <<~SCRIPT
    require "json"
    home = File.dirname(__dir__)
    File.open(File.join(home, "gh.log"), "a") { |log| log.puts(JSON.generate([ Dir.pwd, *ARGV ])) }
    answers = JSON.parse(File.read(File.join(home, "gh.json")))
    answer = answers[ARGV[1] == "view" ? ARGV[2] : File.basename(Dir.pwd)]
    exit 1 unless answer
    abort "asked for another repository" if ENV["GH_REPO"]
    abort "may prompt" unless ENV["GH_PROMPT_DISABLED"] == "1"
    if answer.is_a?(Hash) && answer["raw"]
      print answer["raw"]
      sleep answer.fetch("sleep", 0)
      exit answer.fetch("exit", 0)
    end
    puts JSON.generate(answer)
  SCRIPT

  def with_gh(answers)
    bin = File.join(@home, "bin")
    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, "gh"), "#!#{RbConfig.ruby}\n#{FAKE_GH}")
    File.chmod(0o755, File.join(bin, "gh"))
    File.write(File.join(@home, "gh.json"), JSON.generate(answers))
    before = ENV.fetch("PATH")
    ENV["PATH"] = [ bin, before ].join(File::PATH_SEPARATOR)
    yield
  ensure
    ENV["PATH"] = before if before
  end

  def gh_calls
    log = File.join(@home, "gh.log")
    File.exist?(log) ? File.readlines(log).map { |line| JSON.parse(line) } : []
  end

  def pull(number, body, created: @now + 60)
    { "number" => number, "url" => PR.sub(/7\z/, number.to_s), "title" => "Change #{number}", "body" => body,
      "createdAt" => created.utc.iso8601 }
  end

  def finished(run, *flags)
    status, text = cli("finish", REF, "--run", run, *flags)
    [ status, JSON.parse(text) ]
  end

  def test_finish_reports_a_reported_pull_request_whose_line_is_not_its_phases
    approved_plan
    run = staged["run"]
    bodies = [ "Plan-Phase: #{REF}#Phase 1", "no line here", "Plan-Phase: #{REF}#Phase Two",
               "Plan-Phase: area/other#Phase 2", "Done.\n\nPlan-Phase: #{REF}#Phase 2" ]
    pulls = bodies.each_with_index.map { |text, index| pull(index + 1, text) }
    with_gh(pulls.to_h { |pr| [ pr["url"], pr ] }) do
      status, body = finished(run, *pulls.flat_map { |pr| [ "--pr", "2=#{pr['url']}" ] })
      assert_equal 0, status, body.inspect
      wrong = body.dig("phase_lines", "wrong")
      assert_equal(pulls.first(4).map { |pr| pr["url"] }, wrong.map { |row| row["pr"] })
      assert_equal [ "#{REF}#Phase 1", nil, nil, "area/other#Phase 2" ], wrong.map { |row| row["found"] }
      assert_equal [ "Plan-Phase: #{REF}#Phase 2" ], wrong.map { |row| row["line"] }.uniq
      assert_equal 4, body["warnings"].grep(/must end with: Plan-Phase: #{REF}#Phase 2/).size
    end
    assert_equal [ %w[pr view] ], gh_calls.map { |call| call[1, 2] }.uniq, "nothing is ever edited"
  end

  def test_finish_refuses_a_malformed_pull_request_before_calling_anything
    approved_plan
    run = staged["run"]
    with_gh({}) do
      [ PR, "0=#{PR}", "two=#{PR}", "2=http://github.com/a/b/pull/1", "2=#{PR}/files", "2=7" ].each do |pair|
        status, body = finished(run, "--pr", "1=#{PR}", "--pr", pair)
        assert_equal [ 2, "bad_pr" ], [ status, body["error"] ], pair
      end
    end
    assert_empty gh_calls
    refute note(run)["finished"]
  end

  def test_finish_lists_pull_requests_nobody_reported_without_offering_a_line
    approved_plan
    run = staged["run"]
    named = pull(1, "Plan-Phase: #{REF}#Phase 1")
    rows = [ named, pull(2, "nothing"), pull(3, "Plan-Phase: area/other#Phase 1"),
             pull(4, "Plan-Phase: #{REF}#Phase 3"), pull(5, "old", created: @now - 3600) ]
    repo = File.join(@home, "widgets")
    FileUtils.mkdir_p(repo)
    with_gh({ named["url"] => named, "widgets" => rows }) do
      status, body = finished(run, "--pr", "1=#{named['url']}", "--repo", repo)
      assert_equal 0, status, body.inspect
      lines = body["phase_lines"]
      assert_equal [ [], [] ], lines.values_at("wrong", "unchecked")
      assert_equal [ [ rows[1]["url"], "unknown", "no valid Plan-Phase line" ],
                     [ rows[2]["url"], "unknown", "another plan's ref" ],
                     [ rows[3]["url"], "unknown", "this plan's ref, number not checked" ] ],
                   lines["unreported"].map { |row| row.values_at("pr", "phase", "mark") }
      refute_includes JSON.generate(body), "Plan-Phase: #{REF}"
      assert_equal 3, body["warnings"].grep(/opened while the run was going; may not belong to it/).size
    end
    listed = gh_calls.last
    assert_equal File.realpath(repo), File.realpath(listed.first)
    assert_equal %w[pr list --author @me --state all --limit 100 --json number,url,title,body,createdAt], listed.drop(1)
  end

  def test_a_pull_request_that_landed_two_phases_may_name_either
    approved_plan
    run = staged["run"]
    both = pull(1, "Plan-Phase: #{REF}#Phase 3")
    with_gh({ both["url"] => both }) do
      flags = %w[2 3].flat_map { |phase| [ "--pr", "#{phase}=#{both['url']}" ] }
      assert_empty finished(run, *flags)[1].dig("phase_lines", "wrong")
      assert_equal 1, gh_calls.size
      wrong = finished(run, "--pr", "1=#{both['url']}", *flags.first(2))[1].dig("phase_lines", "wrong")
      assert_equal [ "Plan-Phase: #{REF}#Phase 1" ], wrong.map { |row| row["line"] }
    end
  end

  def test_a_pull_request_is_listed_once_whatever_its_case_or_folder
    approved_plan
    run = staged["run"]
    named, failed, other = [ 1, 2, 3 ].map { |number| pull(number, "x") }
    shouted = named["url"].sub("acme/widgets", "Acme/Widgets")
    moved = named.merge("url" => named["url"].sub("widgets", "renamed"))
    repo = File.join(@home, "widgets")
    [ repo, File.join(@home, "worktree") ].each { |dir| FileUtils.mkdir_p(dir) }
    rows = [ named, failed.merge("url" => failed["url"].sub("acme", "Acme")), other, moved ]
    with_gh({ shouted => moved, "widgets" => rows, "worktree" => rows }) do
      body = finished(run, "--pr", "1=#{shouted}", "--pr", "2=#{failed['url']}", "--repo", repo,
                      "--repo", "~/worktree")[1]
      assert_equal [ other["url"] ], body.dig("phase_lines", "unreported").map { |row| row["pr"] }
      assert_equal [ failed["url"] ], body.dig("phase_lines", "unchecked")
      assert_equal 2, gh_calls.count { |call| call[2] == "list" }
    end
  end

  def test_text_from_a_pull_request_is_reported_without_control_characters
    approved_plan
    run = staged["run"]
    rude = "Fix\e[2J \u202Eit"
    repo = File.join(@home, "widgets")
    FileUtils.mkdir_p(repo)
    listed = pull(2, "x")
    listed.update("title" => rude, "url" => "#{listed['url']}\e[2J")
    with_gh({ PR => pull(7, "x").update("title" => rude), "widgets" => [ listed ] }) do
      lines = finished(run, "--pr", "1=#{PR}", "--repo", repo)[1]["phase_lines"]
      rows = lines["wrong"] + lines["unreported"]
      assert_equal [ "Fix[2J it" ] * 2, rows.map { |row| row["title"] }
      refute_match(/[\p{Cc}\p{Cf}]/, rows.flat_map(&:values).compact.join)
    end
  end

  def test_an_answer_that_failed_or_cannot_be_read_is_not_used
    approved_plan
    run = staged["run"]
    good = JSON.generate(pull(7, "Plan-Phase: #{REF}#Phase 1"))
    repo = File.join(@home, "widgets")
    FileUtils.mkdir_p(repo)
    rows = [ {}, pull(8, "x").merge("url" => nil), 7 ]
    [ { "raw" => good, "exit" => 1 }, { "raw" => "not json" } ].product(rows).each do |answer, row|
      with_gh({ PR => answer, "widgets" => [ row ] }) do
        lines = finished(run, "--pr", "1=#{PR}", "--repo", repo)[1]["phase_lines"]
        assert_equal [ [], [], [ PR, repo ] ], lines.values_at("wrong", "unreported", "unchecked")
      end
    end
  end

  def test_the_search_ignores_an_inherited_gh_repo
    approved_plan
    before = ENV.fetch("GH_REPO", nil)
    ENV["GH_REPO"] = "x/y"
    with_gh({ PR => pull(7, "Plan-Phase: #{REF}#Phase 1") }) do
      assert_empty finished(staged["run"], "--pr", "1=#{PR}")[1].dig("phase_lines", "unchecked")
    end
  ensure
    ENV["GH_REPO"] = before
  end

  def test_a_gh_call_that_hangs_is_given_up
    with_gh({ PR => { "raw" => JSON.generate(pull(7, "x")), "sleep" => 60 } }) do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      lines = PlanRun::PhaseLines.new(REF, seconds: 1).run([ [ "1", PR ] ], [], since: nil)
      assert_equal [ PR ], lines[:unchecked]
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 30
    end
  end

  def test_finish_says_when_it_could_not_check
    approved_plan
    run = staged["run"]
    full, broken, gone = %w[full broken gone].map { |name| File.join(@home, name) }
    [ full, broken ].each { |dir| FileUtils.mkdir_p(dir) }
    page = Array.new(100) { |index| pull(index + 1, "x", created: @now - 3600) }
    with_gh({ "full" => page }) do
      status, body = finished(run, "--pr", "2=#{PR}", "--repo", full, "--repo", broken, "--repo", gone)
      assert_equal 0, status, body.inspect
      assert_equal [ PR, full, broken, gone ], body.dig("phase_lines", "unchecked")
      assert_equal 4, body["warnings"].grep(/could not check/).size
      assert_empty body.dig("phase_lines", "wrong")
    end
    refute finished(run)[1].key?("phase_lines"), "nothing asked, nothing claimed"
  end
end
