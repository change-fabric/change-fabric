# frozen_string_literal: true

require_relative "test_helpers"
require_relative "#{File.expand_path('../scripts', __dir__)}/plan_run"
require_relative "#{File.expand_path('../scripts', __dir__)}/plan_yes_record"
require_relative "#{File.expand_path('../scripts', __dir__)}/cf_runtime"
require "open3"

# The hook payloads here have the shapes a live probe of AskUserQuestion showed,
# with made-up values. Each refusal case changes one thing from a yes that is
# recorded.
class PlanYesRecordTest < Minitest::Test
  include SkillTempHome

  SESSION = "11111111-2222-3333-4444-555555555555"
  CODE = "K7QF2M"
  REF = "area/example"
  YES = "Run this exact plan"
  ENV_KEYS = %w[CF_PLANS_ROOT CF_STATE_HOME CLAUDE_CODE_SESSION_ID].freeze
  SCRIPT = File.expand_path("../scripts/plan_yes_record.rb", __dir__)
  TEMPLATE = File.expand_path("../skills/plan/reference/workflow-template.js", __dir__)
  WORKFLOW = File.read(TEMPLATE).sub("PLAN-SLUG", "example")
                 .gsub("PHASE ONE TITLE", "Build").gsub("PHASE TWO TITLE", "Ship")
  FILES = {
    "plan.md" => "# Example\n\n## Goal\n\nBuild it.\n",
    "goal.md" => "Build the example.\n",
    "workflow.js" => WORKFLOW
  }.freeze

  def setup
    super
    @saved = ENV_KEYS.to_h { |key| [ key, ENV.delete(key) ] }
    @now = Time.now.utc
    @dir = File.join(@home, ".claude", "cf", "plans", "area", "example")
    FileUtils.mkdir_p(@dir)
    FILES.each { |rel, body| File.write(File.join(@dir, rel), body) }
  end

  def teardown
    Dir.glob(File.join(@home, "**", "*"), File::FNM_DOTMATCH).each do |path|
      File.chmod(0o700, path) if File.directory?(path) && !File.symlink?(path)
    end
    @saved.each { |key, value| ENV[key] = value }
    super
  end

  def challenge(*argv, host: "claude", session: SESSION, ref: REF)
    flags = [ "--host", host, *([ "--session", session ] if session) ]
    out = StringIO.new
    status = PlanRun::CLI.run([ "challenge", ref, *flags, *argv ], out: out, err: StringIO.new, env: {},
                                                                   clock: -> { @now }, code: -> { CODE })
    [ status, JSON.parse(out.string) ]
  end

  def asked
    status, body = challenge
    assert_equal 0, status, body.inspect
    body.fetch("question")
  end

  def event(name, tool_input, **extra)
    { "session_id" => SESSION, "cwd" => Dir.pwd, "permission_mode" => "auto", "hook_event_name" => name,
      "tool_name" => "AskUserQuestion", "tool_input" => tool_input, "tool_use_id" => "toolu_made_up" }
      .merge(extra.transform_keys(&:to_s))
  end

  def pre(question, **extra) = event("PreToolUse", copy(question), **extra)

  def post(question, answer: YES, **extra)
    text = question["questions"].first["question"]
    side = copy(question).merge("answers" => { text => answer }, "annotations" => {})
    event("PostToolUse", side, tool_response: copy(side), duration_ms: 0, **extra)
  end

  def copy(value) = JSON.parse(JSON.generate(value))

  def fire(payload, at: @now)
    printed, = capture_io { PlanYesRecord.new(payload, clock: -> { at }).run }
    assert_empty printed, "the hook must never answer or deny"
  end

  # The whole exchange, with the answer's payload open to one change.
  def answered(at: @now, **options)
    question = asked
    fire(pre(question))
    payload = post(question, **options)
    yield payload if block_given?
    fire(payload, at: at)
  end

  def pending_path = PlanRun.pending_yes_path(SESSION)

  def pending = JSON.parse(File.read(pending_path))

  def record
    path = PlanSeal.new.record_path("area", "example")
    File.exist?(path) ? JSON.parse(File.read(path)) : nil
  end

  def approval = record&.fetch("approval")

  def seed(**fields)
    store = PlanSeal.new
    store.with_lock { store.write_record("area", "example", **fields) }
  end

  def imported_from(dir)
    store = PlanSeal.new
    store.with_lock { store.import_record("area", "example", { "kind" => "import", "from" => "", "ref" => REF, "dir" => dir }) }
  end

  # Where a plan came from is on the screen and not in the digest.
  def test_a_yes_holds_only_for_the_import_the_question_was_about
    imported_from("~/shown")
    question = asked
    fire(pre(question))
    imported_from("~/never shown")
    fire(post(question))
    assert_no_yes

    imported_from("~/shown")
    answered
    assert_equal "asked", approval["how"]
  end

  def assert_no_yes
    assert_nil approval
    assert_empty Dir.glob(File.join(PlanSeal.new.root, ".tmp-*"), File::FNM_DOTMATCH)
  end

  def test_the_challenge_prints_the_exact_question_and_keeps_it_for_15_minutes
    status, body = challenge
    assert_equal 0, status
    digest = body.fetch("digest")
    expected = { "questions" => [ {
      "header" => "Plan run",
      "question" => "Run the saved plan #{REF}, version #{digest[0, 12]}, code #{CODE}? " \
                    "It can read your files, use your credentials and reach the network.",
      "multiSelect" => false,
      "options" => [
        { "label" => "Do not run", "description" => "Nothing starts and nothing is recorded." },
        { "label" => YES, "description" => "Trust these exact files. Any later change asks again." }
      ]
    } ] }
    assert_equal expected, body["question"]
    assert_equal [ REF, digest, CODE, SESSION, expected ], pending.values_at(*%w[ref digest code session question])
    assert_equal (@now + 900).iso8601, pending["expires_at"]
    assert_equal 0o600, File.stat(pending_path).mode & 0o777
    summary = body["summary"].join("\n")
    [ "Came from  no record on this Mac", "plan.md", "Build", "Folder", "A saved plan is trusted code" ]
      .each { |part| assert_includes summary, part }
    assert_nil record
  end

  def test_the_summary_names_changed_files_without_their_text
    answered
    File.write(File.join(@dir, "plan.md"), "#{FILES['plan.md']}\nPROSE ONLY IN THE PLAN\n")
    summary = challenge.last["summary"].join("\n")
    assert_includes summary, "Changed    plan.md"
    refute_includes summary, "PROSE ONLY IN THE PLAN"
  end

  def test_the_challenge_refuses_outside_claude_code_without_a_session_and_while_away
    assert_equal "host", challenge(host: "codex").last["reason"]
    assert_equal "no_session", challenge(session: nil).last["reason"]
    assert_equal "no_session", challenge(session: "../escape").last["reason"]
    assert_equal "missing", challenge(ref: "area/nothing").last["reason"]
    CfState.new(host: "claude", project: Dir.pwd, session_id: SESSION).update({ "availability" => "away" })
    status, body = challenge
    assert_equal [ 1, "away" ], [ status, body["reason"] ]
    refute_path_exists pending_path
  end

  def test_an_approved_plan_gets_no_question
    answered
    status, body = challenge
    assert_equal [ 0, nil ], [ status, body["question"] ]
    refute_path_exists pending_path
  end

  def test_a_picked_yes_is_recorded_and_seals_the_asked_bytes
    seed(started: { session: SESSION, at: @now.iso8601 }, landing: { digest: "a" * 64, session: SESSION })
    answered
    digest = PlanLayout.digest(PlanLayout.shas(FILES))
    assert_equal [ "asked", digest, "toolu_made_up", SESSION ],
                 approval.values_at("how", "digest", "tool_use_id", "session")
    assert_equal [ nil, nil ], record.values_at("started", "landing")
    assert_equal PlanSeal.new.folder(digest), PlanSeal.new.verify(digest)
    refute_path_exists pending_path
  end

  def test_the_installed_entry_point_records_a_yes
    question = asked
    [ pre(question), post(question) ].each do |payload|
      out, status = Open3.capture2(RbConfig.ruby, SCRIPT, stdin_data: JSON.generate(payload))
      assert status.success?
      assert_empty out
    end
    assert_equal "asked", approval["how"]
  end

  def test_a_call_that_filled_in_its_own_answer_is_not_noted
    question = asked
    filled = copy(question).merge("answers" => { question["questions"].first["question"] => YES })
    fire(event("PreToolUse", filled))
    refute pending.key?("tool_use_id")
    fire(post(question))
    assert_no_yes
  end

  def test_a_call_with_an_altered_question_is_not_noted
    question = asked
    altered = copy(question)
    altered["questions"].first["options"].last["label"] = "#{YES} (Recommended)"
    fire(pre(altered))
    refute pending.key?("tool_use_id")
    fire(post(question))
    assert_no_yes
  end

  def test_an_answer_without_a_noted_call_records_nothing
    fire(post(asked))
    assert_no_yes
  end

  def test_an_answer_to_another_call_records_nothing
    answered(tool_use_id: "toolu_other")
    assert_no_yes
  end

  def test_a_subagent_answer_records_nothing
    answered(agent_id: "a1")
    assert_no_yes
  end

  def test_an_answer_in_another_session_records_nothing
    answered(session_id: "99999999-0000-0000-0000-000000000000")
    assert_no_yes
    assert_path_exists pending_path
  end

  def test_a_pending_file_naming_another_session_records_nothing
    answered do
      File.write(pending_path, JSON.generate(pending.merge("session" => "another")))
    end
    assert_no_yes
  end

  def test_a_pending_file_whose_question_names_another_plan_or_version_records_nothing
    File.write(File.join(@dir, "goal.md"), "Something else.\n")
    other = challenge.last["digest"]
    File.write(File.join(@dir, "goal.md"), FILES["goal.md"])
    answered do
      File.write(File.join(@dir, "goal.md"), "Something else.\n")
      File.write(pending_path, JSON.generate(pending.merge("digest" => other)))
    end
    assert_no_yes

    File.write(File.join(@dir, "goal.md"), FILES["goal.md"])
    answered { File.write(pending_path, JSON.generate(pending.merge("ref" => "area/other"))) }
    refute_path_exists PlanSeal.new.record_path("area", "other")
    assert_no_yes
  end

  def test_the_yes_is_for_the_folder_the_question_was_about
    elsewhere = File.join(@home, "plans")
    FileUtils.mkdir_p(elsewhere)
    FileUtils.mv(File.join(@home, ".claude", "cf", "plans", "area"), elsewhere)
    ENV["CF_PLANS_ROOT"] = elsewhere
    question = asked
    ENV.delete("CF_PLANS_ROOT")
    fire(pre(question))
    fire(post(question))
    assert_equal "asked", approval["how"]
  end

  def test_the_bytes_that_were_compared_are_the_bytes_sealed
    question = asked
    fire(pre(question))
    edit = -> { File.write(File.join(@dir, "goal.md"), "Slipped in.\n") }
    read = PlanLayout.method(:read)
    begin
      PlanLayout.define_singleton_method(:read) { |*args| read.call(*args).tap { edit.call } }
      fire(post(question))
    ensure
      PlanLayout.define_singleton_method(:read, read)
    end
    digest = PlanLayout.digest(PlanLayout.shas(FILES))
    assert_equal digest, approval["digest"]
    assert_equal FILES["goal.md"], File.read(File.join(PlanSeal.new.verify(digest), "goal.md"))
  end

  def test_a_linked_pending_file_records_nothing
    answered do
      aside = File.join(@home, "aside.json")
      FileUtils.mv(pending_path, aside)
      File.symlink(aside, pending_path)
    end
    assert_no_yes
  end

  def test_a_damaged_pending_file_records_nothing_and_raises_nothing
    [ "", "{", "[]", "null", "{}", '{"question":[]}', '{"question":{"questions":[]}}' ].each do |body|
      answered { File.write(pending_path, body) }
      assert_no_yes
    end
  end

  def test_a_call_without_an_id_is_never_a_yes
    question = asked
    fire(pre(question, tool_use_id: nil))
    refute pending.key?("tool_use_id")
    fire(post(question, tool_use_id: nil))
    assert_no_yes
  end

  def test_another_answer_beside_the_right_one_records_nothing
    answered { |payload| payload["tool_response"]["answers"]["Another?"] = "No" }
    assert_no_yes
  end

  def test_a_second_question_beside_it_records_nothing
    answered do |payload|
      extra = { "question" => "And this?", "header" => "Other", "options" => [], "multiSelect" => false }
      [ payload["tool_input"], payload["tool_response"] ].each { |side| side["questions"] << extra }
    end
    assert_no_yes
  end

  def test_a_question_that_changed_after_the_noted_call_records_nothing
    answered { |payload| payload["tool_response"]["questions"].first["header"] = "Other" }
    assert_no_yes
  end

  def test_only_the_exact_label_counts
    [ "Do not run", "hello", "#{YES}, but not yet", nil ].each do |answer|
      answered(answer: answer)
      assert_no_yes
    end
  end

  def test_an_answer_under_another_question_text_records_nothing
    answered { |payload| payload["tool_response"]["answers"] = { "Another?" => YES } }
    assert_no_yes
  end

  def test_a_timeout_a_typed_response_or_a_note_records_nothing
    { "afkTimeoutMs" => 60_000, "response" => "wait", "annotations" => { "q" => { "notes" => "no" } } }
      .each do |key, value|
        %w[tool_input tool_response].each do |side|
          answered { |payload| payload[side][key] = value }
          assert_no_yes
        end
      end
  end

  def test_an_expired_question_records_nothing
    answered(at: @now + 901)
    assert_no_yes
  end

  def test_an_away_session_records_nothing
    answered do
      CfState.new(host: "claude", project: Dir.pwd, session_id: SESSION).update({ "availability" => "away" })
    end
    assert_no_yes
  end

  def test_a_plan_changed_between_question_and_answer_records_nothing
    answered { File.write(File.join(@dir, "goal.md"), "Something else.\n") }
    assert_no_yes
    assert_empty Dir.glob(File.join(PlanSeal.new.root, "????????*"))
  end

  def test_a_damaged_record_is_left_alone
    path = PlanSeal.new.record_path("area", "example")
    answered do
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "{")
    end
    assert_equal "{", File.read(path)
    assert_empty Dir.glob(File.join(PlanSeal.new.root, ".tmp-*"), File::FNM_DOTMATCH)
  end

  def test_one_answer_is_good_once
    question = asked
    fire(pre(question))
    fire(post(question))
    seed(approval: nil)
    fire(post(question))
    assert_nil approval
  end

  def test_any_answer_to_the_question_uses_it_up
    answered(answer: "Do not run")
    refute_path_exists pending_path
  end

  def test_an_unrelated_question_leaves_the_pending_file_alone
    question = asked
    fire(pre(question))
    before = File.read(pending_path)
    other = { "questions" => [ { "question" => "Which colour?", "header" => "Colour",
                                 "options" => [ { "label" => YES } ], "multiSelect" => false } ] }
    fire(pre(other, tool_use_id: "toolu_other"))
    fire(post(other, tool_use_id: "toolu_other"))
    assert_equal before, File.read(pending_path)
    assert_no_yes
  end

  def test_away_mode_still_denies_the_plan_question
    refute_includes CfRuntime::FLOOR, "Plan run"
  end
end
