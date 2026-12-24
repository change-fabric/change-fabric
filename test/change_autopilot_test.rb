# frozen_string_literal: true

require "minitest/autorun"
require "delegate"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"
require "shellwords"
require_relative "support/phone_console"
require_relative "support/pr_git_fixture"
require_relative "../scripts/approval_console"
require_relative "../scripts/change_autopilot"

# Autopilot receipts are real console receipts from the in-process console,
# recorded by the one Recorder and re-verified by ChangeAutopilot on every read.
class ChangeAutopilotTest < Minitest::Test
  include PhoneConsole
  include PrGitFixture

  SHA = "b" * 40
  T0 = Time.utc(2026, 11, 24, 15, 0, 0)
  ALL = %w[carve_out host_daemon review run_script sensitive_term].freeze

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    @project = File.join(@home, "proj")
    FileUtils.mkdir_p(@project)
    @repo = CfProjectIdentity.for(@project).id
    start_phone_console(now: T0)
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
  end

  def attrs(scope: ALL, ends: T0 + 7200, repo: @repo)
    { "type" => "autopilot", "repo" => repo, "sha" => SHA, "profile" => nil, "summary" => "pilot",
      "scope_list" => scope, "autopilot_expires_at" => ends.utc.iso8601 }
  end

  def record(body = attrs)
    proof = phone_proof(body)
    result = ApprovalConsole::Recorder.new(authority: authority, store: @store, clock: -> { @now }, recorded_by: "t")
                                      .record(proof, expected: ApprovalConsole::Remote.expected(body, mid))
    assert result.ok?, result.error
    ApprovalConsole::Canonical.body_sha256(proof["body"])
  end

  def record_with(publisher, body = attrs)
    proof = phone_proof(body)
    ApprovalConsole::Recorder.new(authority: authority, store: @store, clock: -> { @now }, recorded_by: "t", autopilot_publisher: publisher)
                             .record(proof, expected: ApprovalConsole::Remote.expected(body, mid))
  end

  def test_the_recorder_hands_a_recorded_autopilot_to_the_publisher_and_reports_its_note
    seen = []
    result = record_with(->(proof, expected) { seen << [ proof["kind"], expected["scope_list"] ]; "published somewhere" })
    assert result.ok?, result.error
    assert_equal [ [ "webauthn+totp", ALL ] ], seen
    assert_match(/autopilot for .* \(published somewhere\)\z/, result.summary)
  end

  def test_the_recorded_summary_states_the_generated_breadth
    summary = record_with(nil, attrs(scope: %w[release run_script])).summary
    assert_includes summary, "release tags: every family except image"
    assert_includes summary, "any queued script with whatever credentials this machine holds"
    assert_includes record_with(nil, narrowed(%w[skills])).summary, "[release tags: skills]"
    assert_includes record_with(nil, attrs(scope: %w[carve_out_locked])).summary, "locked paths: the guards, CHANGE.md"
    refute_includes record_with(nil, attrs(scope: %w[review])).summary, "["
  end

  def test_a_refused_autopilot_is_never_published
    seen = []
    late = attrs(ends: T0 + 1000)
    proof = phone_proof(late, ttl: 900)
    @now += 2000
    result = ApprovalConsole::Recorder.new(authority: authority, store: @store, clock: -> { @now }, recorded_by: "t", autopilot_publisher: ->(*) { seen << true })
                                      .record(proof, expected: ApprovalConsole::Remote.expected(late, mid))
    refute result.ok?
    assert_empty seen
  end

  def autopilot(at: @now, approvers: approvers_for(authoritative_pins), store: @store, autopilots: ChangeAutopilotStore.new)
    ChangeAutopilot.new(project: @project, store: store, now: at, approvers: approvers, autopilots: autopilots)
  end

  def stored_file = Dir.glob(File.join(@home, ".claude", "cf", "change", "autopilot", "*.json")).first

  def rewrite_stored
    record = JSON.parse(File.read(stored_file))
    yield record
    File.write(stored_file, JSON.generate(record))
  end

  def test_a_valid_autopilot_covers_each_listed_gate
    record
    ALL.each { |gate| assert autopilot.covers?(gate), gate }
  end

  def test_an_unlisted_gate_is_not_covered
    record(attrs(scope: %w[review]))
    assert autopilot.covers?("review")
    refute autopilot.covers?("carve_out")
    refute autopilot.covers?("prod")
  end

  def test_the_autopilot_lands_under_the_autopilot_dir
    record
    assert_match %r{/\.claude/cf/change/autopilot/}, stored_file
  end

  def test_another_repo_is_not_covered
    record(attrs(repo: "repo:github.com/acme/other"))
    reader = autopilot
    refute reader.covers?("review")
    assert_includes reader.rejected.values, "wrong-project"
  end

  def test_another_machine_is_not_covered
    record
    other = SimpleDelegator.new(@store)
    other.define_singleton_method(:machine_id) { "00000000-0000-4000-8000-000000000000" }
    refute autopilot(store: other).covers?("review")
  end

  def test_a_file_copied_under_another_id_is_not_covered
    record
    rewrite_stored { |rec| rec["autopilot_id"] = "0" * 64 }
    refute autopilot.covers?("review")
  end

  def test_widening_the_stored_body_breaks_the_receipt
    record(attrs(scope: %w[review]))
    rewrite_stored do |rec|
      body = JSON.parse(rec["proof"]["body"])
      body["scope_list"] = ALL
      rec["proof"]["body"] = ApprovalConsole::Canonical.serialize(body)
      rec["autopilot_id"] = ApprovalConsole::Canonical.body_sha256(rec["proof"]["body"])
    end
    refute autopilot.covers?("carve_out")
    refute autopilot.covers?("review")
  end

  def test_bad_or_missing_pins_cover_nothing
    record
    refute autopilot(approvers: approvers_for(authoritative_pins.merge("receipt_key_fingerprint" => "0" * 64))).covers?("review")
    refute autopilot(approvers: nil).covers?("review")
  end

  def test_expiry_is_lazy_and_exact
    record
    assert autopilot(at: T0 + 7199).covers?("review")
    refute autopilot(at: T0 + 7200).covers?("review")
  end

  def test_a_receipt_outside_the_request_window_is_not_covered
    record
    refute autopilot(at: T0 - 600).covers?("review")
  end

  def test_a_tombstone_ends_every_gate
    id = record
    reader = autopilot
    assert_equal [ id ], reader.end!(by: "agent", reason: "pilot")
    ALL.each { |gate| refute autopilot.covers?(gate), gate }
    assert_includes autopilot.tap(&:active).rejected.values, "ended"
  end

  def test_the_end_cli_ends_it_with_no_mfa
    record
    out = StringIO.new
    assert_equal 0, ChangeAutopilotCLI.run(%w[end --reason pilot], out: out, autopilot: autopilot)
    assert_match(/ended autopilot/, out.string)
    ALL.each { |gate| refute autopilot.covers?(gate), gate }
  end

  def test_end_marks_the_runner_end_pending_until_it_is_told
    id = record
    reader = autopilot
    assert_empty reader.unannounced
    reader.end!(by: "agent", reason: "pilot")
    assert_equal [ id ], autopilot.unannounced.map { |row| row["id"] }
    assert_equal "pilot", autopilot.unannounced.first["reason"]
    # Another repo does not see it.
    assert_empty ChangeAutopilot.new(project: File.join(@home, "other"), store: @store, now: @now, approvers: approvers_for(authoritative_pins),
                                     project_id: "repo:github.com/acme/other").unannounced
    autopilot.told!(id)
    assert_empty autopilot.unannounced
  end

  def test_the_real_end_cli_keeps_failing_until_the_runner_confirms
    record
    ok = ChangeProdAutopilotRef::Outcome
    results = [ ok.new(ok: false, note: "down"), ok.new(ok: true, note: "told") ]
    ender = ->(**) { results.shift }
    codes = Array.new(2) { ChangeAutopilotCLI.run(%w[end], out: StringIO.new, err: StringIO.new, autopilot: autopilot, root: @project, ender: ender) }
    assert_equal [ 1, 0 ], codes
    assert_empty autopilot.unannounced
  end

  def test_status_cli_lists_gates_and_end
    record
    out = StringIO.new
    ChangeAutopilotCLI.run(%w[status --json], out: out, autopilot: autopilot)
    row = JSON.parse(out.string)["autopilot"].first
    assert_equal ALL, row["gates"]
    assert_equal (T0 + 7200).utc.iso8601, row["ends_at"]
  end

  def test_status_says_plainly_that_an_expired_window_ended_and_how_to_request_a_new_one
    record
    out = StringIO.new
    ChangeAutopilotCLI.run(%w[status], out: out, autopilot: autopilot(at: T0 + 7200))
    assert_includes out.string, "no autopilot is active for this repo"
    assert_includes out.string, "window expired"
    assert_includes out.string, "request --type autopilot"
  end

  def test_the_printed_renewal_command_parses_as_a_request
    command = ChangeAutopilotCLI::EXPIRED_NOTICE[/`ruby \S+ (.+?)`/, 1]
    args = Shellwords.split(command).drop(1)
    err = StringIO.new
    opts = ApprovalConsoleCli.parse_request(args, err)
    refute_nil opts, err.string
    assert_equal "autopilot", opts[:type]
    assert_equal "renew autopilot", opts[:summary]
    assert_equal "2h", opts[:expires]
  end

  def test_status_does_not_claim_expiry_for_an_autopilot_that_never_existed
    out = StringIO.new
    ChangeAutopilotCLI.run(%w[status], out: out, autopilot: autopilot)
    refute_includes out.string, "expired"
  end

  def test_waive_writes_a_ledger_row_and_returns_the_id
    id = record
    assert_equal id, autopilot.waive!("review", guard: "review_gate", detail: "2 files", command: "git push", session: "s1")
    row = autopilot.ledger(id).first
    assert_equal %w[review review_gate s1], row.values_at("gate", "guard", "session")
    assert_equal Digest::SHA256.hexdigest("git push"), row["command_sha256"]
    assert_nil autopilot.waive!("prod", guard: "x")
  end

  def autopilot_dir = File.join(@home, ".claude", "cf", "change", "autopilot")

  def test_a_waiver_whose_ledger_was_deleted_under_its_checkpoint_is_not_taken_and_says_so
    id = record
    assert_equal id, autopilot.waive!("review", guard: "review_gate")
    File.delete(File.join(autopilot_dir, "#{id}.jsonl"))
    assert_output(nil, /autopilot #{id} does not cover review: its waiver ledger does not verify \(checkpoint mismatch/) do
      assert_nil autopilot.waive!("review", guard: "review_gate")
    end
    refute File.exist?(File.join(autopilot_dir, "#{id}.jsonl"))
  end

  def test_a_waiver_whose_checkpoint_write_fails_is_not_taken_and_leaves_no_row
    id = record
    assert_equal id, autopilot.waive!("review", guard: "review_gate")
    File.chmod(0o500, File.join(autopilot_dir, "checkpoints"))
    assert_output(nil, /not waived/) { assert_nil autopilot.waive!("carve_out", guard: "merge_guard") }
    assert_equal %w[review], autopilot.ledger(id).map { |row| row["gate"] }
  ensure
    File.chmod(0o700, File.join(autopilot_dir, "checkpoints"))
  end

  def test_two_concurrent_waivers_from_separate_stores_both_land_on_a_valid_chain
    id = record
    readers = Array.new(2) { autopilot(autopilots: ChangeAutopilotStore.new) }
    ids = readers.each_with_index.map { |reader, n| Thread.new { reader.waive!("review", guard: "g#{n}") } }.map(&:value)
    assert_equal [ id, id ], ids
    assert_equal %w[g0 g1], autopilot.ledger(id).map { |row| row["guard"] }.sort
    assert_equal [ true, 2 ], autopilot.verify_ledger(id).to_h.values_at(:ok, :rows)
  end

  def test_ledger_verify_exits_zero_on_a_sound_chain_and_six_naming_the_first_broken_line
    id = record
    3.times { |n| autopilot.waive!("review", guard: "g#{n}") }
    out = StringIO.new
    assert_equal 0, ChangeAutopilotCLI.run([ "ledger", id, "--verify" ], out: out, autopilot: autopilot)
    assert_match(/\Achain ok: 3 rows, last row_sha256 [0-9a-f]{64}\n\z/, out.string)
    file = File.join(autopilot_dir, "#{id}.jsonl")
    File.write(file, File.readlines(file).values_at(0, 2).join)
    out = StringIO.new
    assert_equal 6, ChangeAutopilotCLI.run([ "ledger", id, "--verify" ], out: out, autopilot: autopilot)
    assert_equal "chain broken at line 2: prev does not match the previous line\n", out.string
  end

  def test_ledger_verify_exits_six_on_a_checkpoint_mismatch
    id = record
    2.times { autopilot.waive!("review", guard: "g") }
    file = File.join(autopilot_dir, "#{id}.jsonl")
    File.write(file, File.readlines(file).first)
    out = StringIO.new
    assert_equal 6, ChangeAutopilotCLI.run([ "ledger", id, "--verify" ], out: out, autopilot: autopilot)
    assert_equal "chain broken: checkpoint mismatch: 1 rows, the checkpoint expects at least 2\n", out.string
  end

  def test_ledger_verify_refuses_a_missing_or_malformed_id
    err = StringIO.new
    assert_equal 2, ChangeAutopilotCLI.run(%w[ledger --verify], out: StringIO.new, err: err, autopilot: autopilot)
    assert_equal 2, ChangeAutopilotCLI.run(%w[ledger ../x --verify], out: StringIO.new, err: err, autopilot: autopilot)
    assert_includes err.string, "not an autopilot id"
  end

  # The window's own approval logged, one carve-out tap inside it, three
  # waivers: two review_gate reviews and one run_script.
  def fixture_window
    id = record
    payload = JSON.parse(JSON.parse(File.read(stored_file)).dig("proof", "receipt", "payload"))
    @start = Time.iso8601(payload["accepted_at"])
    change = File.join(@home, ".claude", "cf", "change")
    TapLedger.append(repo_id: @repo, event: "requested", type: "carve-out", request_id: "seed", now: T0 - 3600, change_dir: change)
    TapLedger.append(repo_id: @repo, event: "denied", type: "carve-out", request_id: "seed", now: T0 - 3500, change_dir: change)
    TapLedger.append(repo_id: @repo, event: "approved", type: "autopilot", request_id: payload["request_id"], now: @start,
                     approved_at: @start.utc.iso8601, change_dir: change)
    inside = (@start + 1).utc.iso8601
    FileUtils.mkdir_p(File.join(change, "carve_outs"))
    File.write(File.join(change, "carve_outs", "inside.json"),
               JSON.generate("repo" => @repo, "recorded_at" => inside,
                             "proof" => { "body" => JSON.generate("request_id" => "inside"),
                                          "receipt" => { "payload" => JSON.generate("accepted_at" => inside, "request_id" => "inside") } }))
    TapLedger.append(repo_id: @repo, event: "approved", type: "carve-out", request_id: "inside", now: @start + 1, approved_at: inside, change_dir: change)
    2.times { autopilot.waive!("review", guard: "review_gate") }
    autopilot.waive!("run_script", guard: "runner")
    id
  end

  def test_a_window_and_its_waiver_carry_the_derived_approver
    record
    window = autopilot.active.fetch(0)
    assert_equal "default", window.approver
    autopilot.waive!("review", guard: "review_gate")
    assert_equal "default", autopilot.ledger(window.id).last["approver"]
    assert_equal "default", autopilot.report(window.id)["approver"]
  end

  def test_report_prints_gates_waivers_chain_and_tap_counts_for_a_fixture_window
    id = fixture_window
    out = StringIO.new
    assert_equal 0, ChangeAutopilotCLI.run([ "report", id ], out: out, autopilot: autopilot)
    lines = out.string.lines.map(&:chomp)
    assert_equal "autopilot #{id}: #{ALL.join(', ')}", lines[0]
    assert_equal "  window: #{@start.utc.iso8601} to #{(T0 + 7200).utc.iso8601}", lines[1]
    assert_equal "  waivers: review/review_gate 2, run_script/runner 1", lines[2]
    assert_match(/\A  chain ok: 3 rows, last row_sha256 [0-9a-f]{64}\z/, lines[3])
    assert_equal "  console taps inside the window: 1", lines[4]
    assert_equal "  taps for this window: 2", lines[5]
  end

  def test_report_json_carries_the_same_counts
    id = fixture_window
    out = StringIO.new
    ChangeAutopilotCLI.run([ "report", id, "--json" ], out: out, autopilot: autopilot)
    report = JSON.parse(out.string)
    assert_equal [ ALL, {}, false, 1, 2, [] ], report.values_at("gates", "narrowing", "ended", "taps_inside", "taps", "incomplete")
    assert_equal [ { "gate" => "review", "guard" => "review_gate", "count" => 2 }, { "gate" => "run_script", "guard" => "runner", "count" => 1 } ],
                 report["waivers"]
    assert_equal [ true, 3, 0 ], report["chain"].values_at("ok", "rows", "unchained")
  end

  def test_report_names_a_window_with_no_tap_ledger_as_incomplete
    id = record
    out = StringIO.new
    ChangeAutopilotCLI.run([ "report", id ], out: out, autopilot: autopilot)
    assert_includes out.string, "  waivers: none\n"
    assert_includes out.string, "  taps for this window: incomplete (ledger starts after the window began; unlogged receipt inside the window)\n"
  end

  def test_report_on_an_unknown_window_exits_one
    err = StringIO.new
    assert_equal 1, ChangeAutopilotCLI.run([ "report", "c" * 64 ], out: StringIO.new, err: err, autopilot: autopilot)
    assert_includes err.string, "no autopilot cccccccccccc for this repo"
  end

  def test_end_prints_the_report_of_each_window_it_ends
    id = fixture_window
    out = StringIO.new
    ender = ->(**) { ChangeProdAutopilotRef::Outcome.new(ok: true, note: nil) }
    assert_equal 0, ChangeAutopilotCLI.run(%w[end], out: out, err: StringIO.new, autopilot: autopilot, root: @project, ender: ender)
    assert_includes out.string, "autopilot #{id}: #{ALL.join(', ')}\n  window: #{@start.utc.iso8601} to #{@now.utc.iso8601} (ended)\n"
    assert_includes out.string, "  taps for this window: 2\n"
  end

  def test_an_unreadable_store_or_a_raise_is_not_covered
    record
    broken = Object.new
    broken.define_singleton_method(:all) { raise Errno::EACCES, "nope" }
    refute autopilot(autopilots: broken).covers?("review")
    assert_nil ChangeAutopilot.waive!("review", project: "/nonexistent/x", guard: "g")
    raising = Class.new(ChangeAutopilot) { def covers?(_gate) = raise("boom") }
    refute raising.covers?("review")
  end

  def test_a_forged_file_with_no_valid_proof_covers_nothing
    store = ChangeAutopilotStore.new
    store.record(repo: @repo, autopilot_id: "a" * 64, proof: { "kind" => "webauthn+totp", "body" => "{}" }, policy_sha: "x", recorded_by: "agent")
    store.record(repo: @repo, autopilot_id: "b" * 64, proof: nil, policy_sha: "x", recorded_by: "agent")
    refute autopilot.covers?("review")
  end

  def test_locked_paths
    %w[CHANGE.md install.rb scripts/change_merge_guard.rb scripts/change_autopilot.rb scripts/change_autopilot_store.rb
       scripts/approval_console/canonical.rb approval_console/infra/lambda/pages.rb .github/workflows/release-skills.yml].each do |path|
      assert ChangeAutopilot.locked_path?(path), path
    end
    %w[PRINCIPLES.md AGENTS.md skills/ctx/SKILL.md scripts/pulse_watch.rb].each { |path| refute ChangeAutopilot.locked_path?(path), path }
  end

  # Decision 19: a window never stands in for the tap on a PR that changes a
  # file CI proof rests on. The policy lists them all as carve-outs, so
  # `policy_file?` is not what refuses them.
  def waivable?(files)
    policy = ChangePolicy.new({ "admin_bypass" => { "carve_out_paths" => [ "**/*" ] } }, nil)
    ChangeAutopilot.carve_out_waivable?(policy, files, pr_repo: @repo, root: @project)
  end

  def test_a_workflow_file_is_never_waived
    refute waivable?([ ".github/workflows/ci.yml" ])
    refute waivable?([ ".github/workflows/nested/new.yaml" ])
  end

  def test_the_rakefile_is_never_waived
    refute waivable?([ "Rakefile" ])
  end

  def test_a_githooks_file_is_never_waived
    refute waivable?([ ".githooks/pre-push" ])
  end

  def test_required_ci_is_never_waived
    refute waivable?([ "scripts/required_ci.rb" ])
  end

  # Decision 21: the test-proof files and the files that define this list.
  def test_test_proof_and_self_defining_files_are_never_waived
    files = %w[scripts/suite_pass_cache.rb scripts/change_merge_guard.rb test/git_fixture.rb scripts/change_autopilot.rb]
    assert_equal files, ChangeAutopilot.never_waived(files)
  end

  # Every -r preload the Rakefile gives the suite, and every repo file a
  # preload loads in turn, is never waived, so a new preload can't slip past
  # the list.
  def test_every_rakefile_preload_is_never_waived
    root = File.expand_path("..", __dir__)
    rakefile = File.read(File.join(root, "Rakefile"))
    opts = rakefile.scan(/ruby_opts\s*=\s*%w\[([^\]]*)\]/).flatten.join(" ")
    preloads = opts.scan(/(?:\A|\s)-r(\w+)/).flatten.uniq.map { |name| "test/#{name}.rb" }
    refute_empty preloads
    closure = require_closure(root, preloads.dup)
    assert_includes closure, "test/home_fixture.rb"
    assert_equal closure, ChangeAutopilot.never_waived(closure)
  end

  # Decision 23: every repo file the guard and the CI verdict load is never
  # waived, recomputed from their require graph so a new require fails CI.
  def test_the_guard_and_verdict_require_closure_is_never_waived
    root = File.expand_path("..", __dir__)
    entries = %w[scripts/required_ci.rb scripts/change_merge_guard.rb scripts/change_autopilot.rb
                 scripts/change_pr_facts.rb scripts/change_policy.rb]
    closure = require_closure(root, entries)
    assert_operator closure.size, :>=, entries.size
    assert_empty closure - ChangeAutopilot.never_waived(closure)
  end

  # Every file a ci.yml run step reads is never waived: the files its
  # commands imply (bundle, npm, rubocop, rake), each repo path it names, the
  # Rakefile's -r preloads, and any test helper more than 10 tests load.
  def test_every_ci_input_is_never_waived
    root = File.expand_path("..", __dir__)
    runs = File.read(File.join(root, ".github/workflows/ci.yml"))
    inputs = runs.scan(%r{(?:scripts|test)/[\w/]+\.rb}).uniq
    inputs += %w[Gemfile Gemfile.lock] if runs.include?("bundle ")
    inputs += %w[.rubocop.yml] if runs.include?("rubocop")
    inputs += %w[Rakefile] if runs.include?("rake ")
    runs.scan(/working-directory: (\S+)\n(?:.*\n){0,3}?\s*npm /).flatten.each { |dir| inputs += %W[#{dir}/package.json #{dir}/package-lock.json] }
    inputs += %w[package.json package-lock.json] if runs.include?("npm ")
    opts = File.read(File.join(root, "Rakefile")).scan(/ruby_opts\s*=\s*%w\[([^\]]*)\]/).flatten.join(" ")
    inputs += opts.scan(/(?:\A|\s)-r(\w+)/).flatten.map { |name| "test/#{name}.rb" }
    loads = Dir[File.join(root, "test/*_test.rb")].flat_map { |file| File.read(file).scan(/require_relative ["']([\w\/]+)["']/).flatten.uniq }
    inputs += loads.tally.select { |name, count| count > 10 && !name.start_with?("..") }.keys.map { |name| "test/#{name}.rb" }
    inputs = inputs.uniq.select { |path| File.file?(File.join(root, path)) }
    assert_includes inputs, "test/test_helpers.rb"
    assert_includes inputs, "site/package.json"
    assert_empty inputs - ChangeAutopilot.never_waived(inputs)
  end

  def require_closure(root, queue)
    seen = []
    until queue.empty?
      file = queue.shift
      next if seen.include?(file) || !File.file?(File.join(root, file))

      seen << file
      File.read(File.join(root, file)).scan(/^\s*require_relative\s*\(?\s*["']([^"']+)["']/).flatten.each do |name|
        path = File.expand_path(name, File.join(root, File.dirname(file))).delete_prefix("#{root}/")
        queue << (path.end_with?(".rb") ? path : "#{path}.rb")
      end
    end
    seen
  end

  def test_a_never_waived_file_among_ordinary_carve_outs_is_not_waived
    files = [ "scripts/x_guard.rb", "scripts/change_merge_guard.rb", "scripts/ci_local.rb" ]
    refute waivable?(files)
    assert_equal [ "scripts/change_merge_guard.rb", "scripts/ci_local.rb" ], ChangeAutopilot.never_waived(files)
  end

  def test_an_ordinary_locked_path_alone_is_still_waivable
    assert waivable?([ "scripts/x_guard.rb", "scripts/pulse_watch.rb" ])
    assert_empty ChangeAutopilot.never_waived([ "scripts/ready_bar_helper.rb", "Rakefile.bak" ])
  end

  # The two-step bypass: a window may not first strip CHANGE.md's carve-out
  # list and then change a file the list no longer names, nor change the gems.
  def test_change_md_the_policy_reader_and_the_gems_are_never_waived
    refute waivable?([ "CHANGE.md" ])
    refute waivable?([ "scripts/change_policy.rb" ])
    refute waivable?([ "Gemfile" ])
    refute waivable?([ "Gemfile.lock" ])
  end

  # The prod gate and its credentials are the prod lock: a window never waives them.
  def test_the_prod_credentials_and_vendored_prod_gate_are_never_waived
    paths = [ ".github/cf-prod-approval-credentials.json", ".github/cf-prod/scripts/change_prod_gate.rb",
              ".github/cf-prod/scripts/nested/deep.rb" ]
    paths.each do |path|
      refute waivable?([ path ]), path
      assert_equal [ path ], ChangeAutopilot.never_waived([ path ])
    end
    assert_empty ChangeAutopilot.never_waived([ ".github/cf-prod-approval-credentials.json.bak", ".github/cf-prod/README.md" ])
  end

  # A symlink or file put where a pinned directory goes is the bare path,
  # with no trailing slash; it must not escape the directory pin.
  def test_a_bare_pinned_directory_path_is_never_waived
    [ ".github/cf-prod/scripts", ".github/workflows", ".githooks" ].each do |path|
      refute waivable?([ path ]), path
      assert_equal [ path ], ChangeAutopilot.never_waived([ path ])
    end
    assert_empty ChangeAutopilot.never_waived([ ".github/cf-prod/scripts-old/x.rb", ".github/workflowsx" ])
  end

  # In a repo with an admin_bypass block the list pins its files as carve-outs,
  # whatever carve_out_paths says.
  def test_a_never_waived_file_the_policy_does_not_list_is_pinned
    [ [], [ "scripts/x.rb" ] ].each do |paths|
      policy = ChangePolicy.new({ "admin_bypass" => { "carve_out_paths" => paths } }, nil)
      refute ChangeAutopilot.carve_out_waivable?(policy, [ "Rakefile" ], pr_repo: @repo, root: @project), paths.inspect
      assert_equal [ "Rakefile" ], ChangeAutopilot.pinned(policy, [ "Rakefile", "scripts/x.rb" ])
    end
  end

  # A repo with no admin_bypass block is unaffected: nothing is pinned there.
  def test_a_repo_without_an_admin_bypass_block_pins_nothing
    policy = ChangePolicy.new({}, nil)
    assert_empty ChangeAutopilot.pinned(policy, [ "Rakefile", "Gemfile" ])
    assert ChangeAutopilot.carve_out_waivable?(policy, [ "Rakefile" ], pr_repo: @repo, root: @project)
  end

  def test_an_already_ended_autopilot_is_never_recorded
    late = attrs(ends: T0 + 1000)
    proof = phone_proof(late, ttl: 900)
    @now += 2000
    result = ApprovalConsole::Recorder.new(authority: authority, store: @store, clock: -> { @now }, recorded_by: "t")
                                      .record(proof, expected: ApprovalConsole::Remote.expected(late, mid))
    refute result.ok?
    assert_nil stored_file
  end

  def request(*args)
    guard = File.join(@home, ApprovalConsole::HostHealth::GUARD)
    FileUtils.mkdir_p(File.dirname(guard))
    File.write(guard, "")
    err = StringIO.new
    status = ApprovalConsoleCli.run(%w[request --type autopilot --summary x --no-wait --sha] + [ SHA, "--repo", @project ] + args,
                                    stdin: StringIO.new, stdout: StringIO.new, stderr: err, env: {}, store: @store,
                                    parents: -> { [] }, io: { client: client, clock: -> { @now } })
    [ status, err.string ]
  end

  def test_request_needs_known_gates_and_an_end_within_72h
    assert_match(/needs --scope/, request("--expires", "2h").last)
    assert_match(/must be among/, request("--scope", "review,secrets", "--expires", "2h").last)
    assert_match(/needs --expires/, request("--scope", "review").last)
    assert_match(/over 72 hours/, request("--scope", "review", "--expires", "73h").last)
    status, err = request("--scope", "review,carve_out", "--expires", "2h")
    assert_equal 0, status, err
    body = ApprovalConsole::Canonical.parse(pending_request_body)
    assert_equal %w[carve_out review], body["scope_list"]
    assert_nil stored_file, "a request alone never writes an autopilot"
  end

  # --- rolling renewal: each window is its own question ---

  def renew_check(*args, at: @now)
    out = StringIO.new
    code = ChangeAutopilotCLI.run([ "renew-check", *args ], out: out, autopilot: autopilot(at: at))
    [ code, out.string ]
  end

  def test_a_window_ending_in_five_hours_is_due_and_one_ending_in_thirty_is_not
    id = record(attrs(scope: %w[release], ends: T0 + 5 * 3600))
    code, out = renew_check
    assert_equal 10, code
    assert_includes out, "approval_console.rb request --type autopilot --renew #{id} --expires 72h --no-wait"
    assert_includes out, ": due"

    FileUtils.rm_f(stored_file)
    record(attrs(scope: %w[release], ends: T0 + 30 * 3600))
    code, out = renew_check
    assert_equal 0, code
    refute_includes out, "--renew"
  end

  def test_overlapping_windows_are_judged_separately_and_the_command_renews_only_the_due_one
    a = record(attrs(scope: %w[release], ends: T0 + 5 * 3600))
    b = record(attrs(scope: %w[carve_out review], ends: T0 + 40 * 3600))
    code, out = renew_check("--json")
    assert_equal 10, code
    report = JSON.parse(out)
    assert_equal [ a ], report["due"]
    states = report["windows"].to_h { |row| [ row["id"], row["state"] ] }
    assert_equal({ a => "due", b => "ok" }, states)
    assert_includes report["windows"].find { |row| row["id"] == a }["command"], "--renew #{a} "
    assert_nil report["windows"].find { |row| row["id"] == b }["command"]
  end

  def test_a_window_with_the_same_gates_ending_later_beyond_the_lead_is_covered_not_due
    early = record(attrs(scope: %w[review], ends: T0 + 5 * 3600))
    late = record(attrs(scope: %w[review], ends: T0 + 40 * 3600))
    code, out = renew_check("--json")
    assert_equal 0, code
    states = JSON.parse(out)["windows"].to_h { |row| [ row["id"], row["state"] ] }
    assert_equal({ early => "covered", late => "ok" }, states)
  end

  def test_a_later_window_that_also_ends_inside_the_lead_does_not_cover
    record(attrs(scope: %w[review], ends: T0 + 5 * 3600))
    record(attrs(scope: %w[review], ends: T0 + 8 * 3600))
    code, = renew_check
    assert_equal 10, code
  end

  def test_the_lead_is_an_option
    record(attrs(scope: %w[review], ends: T0 + 10 * 3600))
    assert_equal 10, renew_check.first
    assert_equal 10, renew_check("--lead", "12h").first
    assert_equal 0, renew_check("--lead", "6h").first
    assert_equal 2, ChangeAutopilotCLI.run(%w[renew-check --lead soon], out: StringIO.new, err: StringIO.new, autopilot: autopilot)
  end

  def test_a_lead_above_the_default_is_refused_so_no_command_is_printed_that_the_request_rejects
    record(attrs(scope: %w[review], ends: T0 + 20 * 3600))
    %w[13h 24h 30d].each do |lead|
      out = StringIO.new
      err = StringIO.new
      assert_equal 2, ChangeAutopilotCLI.run([ "renew-check", "--lead", lead ], out: out, err: err, autopilot: autopilot)
      assert_empty out.string
      assert_match(/is over the default 12h/, err.string)
    end
  end

  def test_the_real_request_renews_a_recorded_window_marks_it_and_refuses_a_second_call_as_pending
    id = record(attrs(scope: %w[carve_out review], ends: @now + 5 * 3600))
    argv = [ "request", "--type", "autopilot", "--renew", id[0, 12], "--repo", @project, "--sha", SHA, "--no-wait" ]
    run = lambda do
      out = StringIO.new
      err = StringIO.new
      io = { client: client, clock: -> { @now }, authority: authority, autopilot_approvers: approvers_for(authoritative_pins) }
      code = ApprovalConsoleCli.run(argv, stdin: StringIO.new, stdout: out, stderr: err, env: {}, store: @store, now: @now, io: io)
      [ code, out.string, err.string ]
    end
    code, out, err = run.call
    assert_equal 0, code, err
    body = ApprovalConsole::Canonical.parse(@db.items.values.reverse.find { |item| item["sk"].to_s.start_with?("REQ#") }["body"])
    assert_equal %w[carve_out review], body["scope_list"]
    assert_match(/\Arenew autopilot: carve_out, review; replaces #{id[0, 12]} ending \S+; new window 72h, ends \S+Z carve_out also covers/, body["summary"])
    marker = ChangeAutopilotStore.new.renewal(id)
    assert_equal JSON.parse(out)["request_id"], marker[:request_id]
    code, out, err = run.call
    assert_equal 2, code
    assert_empty out
    assert_match(/renewal pending/, err)
  end

  def test_a_pending_renewal_blocks_only_its_own_window
    a = record(attrs(scope: %w[release], ends: T0 + 5 * 3600))
    c = record(attrs(scope: %w[review], ends: T0 + 6 * 3600))
    autopilot.mark_renewal!(a, request_id: "r1", expires_at: T0 + 3600)
    code, out = renew_check("--json")
    assert_equal 10, code
    report = JSON.parse(out)
    assert_equal [ c ], report["due"]
    assert_equal "pending", report["windows"].find { |row| row["id"] == a }["state"]
  end

  def test_after_the_request_window_closes_the_next_renewal_waits_three_hours_from_the_last
    a = record(attrs(scope: %w[release], ends: T0 + 10 * 3600))
    asked = @now
    autopilot.mark_renewal!(a, request_id: "r1", expires_at: asked + 3600)
    assert_equal "pending", renewal_state(a, asked + 1800)
    assert_equal "backoff", renewal_state(a, asked + 3601)
    assert_equal "backoff", renewal_state(a, asked + 3 * 3600 - 1)
    assert_equal "due", renewal_state(a, asked + 3 * 3600)
  end

  def renewal_state(id, at)
    autopilot(at: at).renewals.find { |entry| entry.id == id }.state
  end

  def test_a_window_with_a_short_ceiling_gate_is_never_renewed
    id = record(attrs(scope: %w[carve_out review], ends: T0 + 5 * 3600))
    with_short_ceiling("carve_out" => 86_400) do
      code, out = renew_check("--json")
      assert_equal 0, code
      assert_equal "not renewable", JSON.parse(out)["windows"].find { |row| row["id"] == id }["state"]
    end
    assert_equal 10, renew_check.first
  end

  def with_short_ceiling(table)
    original = ChangeAutopilot::SHORT_CEILING_GATES
    ChangeAutopilot.send(:remove_const, :SHORT_CEILING_GATES)
    ChangeAutopilot.const_set(:SHORT_CEILING_GATES, table.freeze)
    yield
  ensure
    ChangeAutopilot.send(:remove_const, :SHORT_CEILING_GATES)
    ChangeAutopilot.const_set(:SHORT_CEILING_GATES, original)
  end

  def test_status_prints_the_renewal_due_line_beside_each_due_window_only
    due = record(attrs(scope: %w[release], ends: T0 + 5 * 3600))
    record(attrs(scope: %w[review], ends: T0 + 40 * 3600))
    out = StringIO.new
    ChangeAutopilotCLI.run(%w[status], out: out, autopilot: autopilot)
    assert_equal 1, out.string.scan("renewal due:").size
    assert_includes out.string, "--renew #{due}"
  end

  def narrowed(tags, ends: T0 + 7200) = attrs(scope: %w[release], ends: ends).merge("release_tags" => tags)

  def test_a_release_window_signed_for_some_families_admits_only_those_families
    id = record(narrowed(%w[site skills]))
    window = autopilot.active.first
    assert_equal %w[site skills], window.release_tags
    assert_equal id, autopilot.waive!("release", guard: "g", match: { release_tag: "skills" })
    assert_equal id, autopilot.waive!("release", guard: "g", match: { release_tag: "site" })
    assert_nil autopilot.waive!("release", guard: "g", match: { release_tag: "spec" })
    assert_nil autopilot.waive!("release", guard: "g", match: { release_tag: nil })
    assert_nil autopilot.waive!("release", guard: "g")
    refute autopilot.covers?("release")
  end

  def test_a_release_window_with_no_families_admits_every_tag_as_before
    id = record(attrs(scope: %w[release]))
    assert_nil autopilot.active.first.release_tags
    assert_equal id, autopilot.waive!("release", guard: "g", match: { release_tag: "spec" })
    assert_equal id, autopilot.waive!("release", guard: "g", match: { release_tag: nil })
    assert_equal id, autopilot.waive!("release", guard: "g")
  end

  def test_with_several_windows_any_one_that_admits_is_enough
    record(narrowed(%w[site]))
    wide = record(attrs(scope: %w[release review], ends: T0 + 3 * 3600))
    assert_equal wide, autopilot.waive!("release", guard: "g", match: { release_tag: "spec" })
  end

  def test_the_family_list_narrows_only_the_release_gate
    record(attrs(scope: %w[release review]).merge("release_tags" => %w[skills]))
    assert autopilot.covers?("review")
    assert autopilot.waive!("review", guard: "g", match: { release_tag: "spec" })
  end

  def test_status_prints_the_release_families_next_to_the_gates
    record(narrowed(%w[site skills]))
    out = StringIO.new
    ChangeAutopilotCLI.run(%w[status], out: out, autopilot: autopilot)
    assert_match(/: release \(release tags: site, skills\) until /, out.string)
    json = StringIO.new
    ChangeAutopilotCLI.run(%w[status --json], out: json, autopilot: autopilot)
    assert_equal %w[site skills], JSON.parse(json.string)["autopilot"].first["release_tags"]
  end

  def test_a_locked_carve_out_window_is_never_renewed_and_a_narrowed_release_window_renews_with_its_families
    id = record(attrs(scope: %w[carve_out_locked], ends: T0 + 5 * 3600))
    assert_equal %w[carve_out_locked], ChangeAutopilot::SHORT_CEILING_GATES.keys
    code, out = renew_check("--json")
    assert_equal 0, code
    assert_equal "not renewable", JSON.parse(out)["windows"].find { |row| row["id"] == id }["state"]
    record(narrowed(%w[skills], ends: T0 + 5 * 3600))
    assert_equal 10, renew_check.first
  end

  def test_a_wider_family_list_does_not_cover_a_narrower_window_for_renewal
    narrow = record(narrowed(%w[skills], ends: T0 + 5 * 3600))
    record(narrowed(%w[skills spec], ends: T0 + 60 * 3600))
    assert_equal "due", renewal_state(narrow, @now)
  end

  # --- window coverage: the request path refuses what a window already covers ---

  def ask(type, *args, io: {}, sha: SHA)
    guard = File.join(@home, ApprovalConsole::HostHealth::GUARD)
    FileUtils.mkdir_p(File.dirname(guard))
    File.write(guard, "")
    err = StringIO.new
    io = { client: client, clock: -> { @now }, autopilot_approvers: approvers_for(authoritative_pins), ready_bar: ->(*, **) { [] } }.merge(io)
    status = ApprovalConsoleCli.run([ "request", "--type", type, "--no-wait", "--sha", sha, "--repo", @project ] + args,
                                    stdin: StringIO.new, stdout: StringIO.new, stderr: err, env: {}, store: @store,
                                    parents: -> { [] }, io: io)
    [ status, err.string ]
  end

  def taps = File.readlines(Dir.glob(File.join(@home, ".claude", "cf", "change", "taps", "*.jsonl")).first).map { |line| JSON.parse(line) }

  def test_a_release_request_under_a_release_window_is_refused_and_names_the_window
    id = record(attrs(scope: %w[release]))
    status, err = ask("release", "--tag", "skills/v1.0.0")
    assert_equal 2, status
    assert_includes err, "already covered by autopilot #{id[0, 12]} (release) until #{(T0 + 7200).utc.iso8601}; no tap needed."
    assert_includes err, "the guard will waive it"
    assert_includes err, "If your session is not autopilot-eligible, run the action from an eligible session.\n"
    refute_includes err, "session.."
    row = taps.last
    assert_equal %w[covered release], row.values_at("event", "type")
    assert_equal id, row["window_id"]
  end

  def assert_tap(event, window_id)
    row = taps.last
    assert_equal event, row["event"]
    window_id.nil? ? assert_nil(row["window_id"]) : assert_equal(window_id, row["window_id"])
  end

  # A release window with two logged waivers; returns [id, ledger path].
  def release_window_with_ledger
    id = record(attrs(scope: %w[release]))
    2.times { |n| ChangeAutopilotStore.new.append_ledger(id, "gate" => "release", "guard" => "tag_guard", "n" => n) }
    [ id, File.join(autopilot_dir, "#{id}.jsonl") ]
  end

  # [status, CLI stderr, process stderr] for a skills tag request.
  def ask_release
    result = nil
    _, warned = capture_io { result = ask("release", "--tag", "skills/v1.0.0") }
    result + [ warned ]
  end

  def test_a_covered_release_request_with_an_edited_ledger_goes_to_the_phone
    id, file = release_window_with_ledger
    File.write(file, File.read(file).sub('"n":0', '"n":9'))
    status, err, warned = ask_release
    assert_equal 0, status, err
    assert_includes warned, "autopilot #{id} does not cover release: its waiver ledger does not verify (line 1: row_sha256 does not match the row)"
    assert_tap "requested", nil
  end

  def test_a_covered_release_request_with_its_ledger_deleted_under_a_checkpoint_goes_to_the_phone
    id, file = release_window_with_ledger
    File.delete(file)
    status, err, warned = ask_release
    assert_equal 0, status, err
    assert_includes warned, "autopilot #{id} does not cover release: its waiver ledger does not verify " \
                            "(checkpoint mismatch: 0 rows, the checkpoint expects at least 2)"
    assert_tap "requested", nil
  end

  def test_a_covered_release_request_whose_ledger_cannot_be_read_goes_to_the_phone
    id, file = release_window_with_ledger
    File.delete("#{file}.lock")
    Dir.mkdir("#{file}.lock")
    status, err, warned = ask_release
    assert_equal 0, status, err
    assert_includes warned, "autopilot #{id} does not cover release: its waiver ledger cannot be read (Errno::EISDIR"
    assert_tap "requested", nil
  end

  def test_a_covered_release_request_with_a_torn_tail_past_the_checkpoint_is_still_refused_as_covered
    id, file = release_window_with_ledger
    File.open(file, "a") { |out| out.write("{\"gate\":\"rel") }
    status, err, = ask_release
    assert_equal 2, status
    assert_includes err, "already covered by autopilot #{id[0, 12]} (release)"
    assert_tap "covered", id
  end

  def test_a_covered_release_request_with_an_intact_ledger_is_still_refused_as_covered
    id, = release_window_with_ledger
    status, err, warned = ask_release
    assert_equal 2, status
    assert_includes err, "already covered by autopilot #{id[0, 12]} (release)"
    refute_includes warned, "does not verify"
    assert_tap "covered", id
  end

  def test_a_release_request_outside_the_window_families_is_posted
    record(narrowed(%w[spec]))
    status, err = ask("release", "--tag", "skills/v1.0.0")
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  def test_a_release_request_inside_the_window_families_is_refused
    id = record(narrowed(%w[spec]))
    assert_equal 2, ask("release", "--tag", "spec/v1.0.0").first
    assert_tap "covered", id
  end

  def test_an_image_tag_request_is_posted_under_a_release_window
    record(attrs(scope: %w[release]))
    status, err = ask("release", "--tag", "image/v1.0.0")
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  def test_a_site_tag_request_is_refused_under_an_unnarrowed_release_window
    id = record(attrs(scope: %w[release]))
    assert_equal 2, ask("release", "--tag", "site/v1.0.0").first
    assert_tap "covered", id
  end

  # --- carve-out coverage: only when the merge guard would waive that PR ---

  GOVERNED_CHANGE_MD = <<~MD
    ---
    change_config:
      project: widgets
      apps:
        portal: { config: apps/portal/CHANGE.app.yml }
    change_policy:
      carve_out_paths: [CHANGE.md, scripts/*guard*.rb]
    ---
  MD

  # @project becomes a checkout of acme/widgets, the PR fixture's repo, so a
  # window recorded for @repo is this PR's own repo.
  def widgets_project!
    git!(@project, "init", "-q")
    git!(@project, "remote", "add", "origin", "https://github.com/acme/widgets.git")
    @repo = CfProjectIdentity.for(@project).id
  end

  def widgets_pr(files)
    dir = File.join(@home, "fx")
    FileUtils.mkdir_p(dir)
    build_pr_fixture(dir, base: { "CHANGE.md" => GOVERNED_CHANGE_MD, "apps/portal/CHANGE.app.yml" => "a: 1\n" }, pr_files: files)
  end

  def pr_gh(fx)
    lambda do |*args|
      next "#{fx[:base_sha]}\n" if args.first == "api"
      raise ChangePrFacts::Unreadable, "unexpected gh call #{args.first(2)}" unless args.first(2) == %w[pr view]

      JSON.generate("headRefOid" => fx[:head_sha], "baseRefName" => "main", "title" => "t")
    end
  end

  def ask_carve_out(fx, url: PrGitFixture::PR_URL, gh: pr_gh(fx))
    ask("carve-out", "--summary", "x", "--pr-url", url, io: { gh: gh, fetch_url: fx[:origin] }, sha: fx[:head_sha])
  end

  def test_a_plain_carve_out_pr_under_a_carve_out_window_is_covered
    widgets_project!
    id = record(attrs(scope: %w[carve_out]))
    status, err = ask_carve_out(widgets_pr("scripts/x_guard.rb" => "x\n"))
    assert_equal 2, status
    assert_includes err, "already covered by autopilot #{id[0, 12]}"
    assert_tap "covered", id
  end

  def test_an_app_policy_file_under_a_carve_out_window_is_posted
    widgets_project!
    record(attrs(scope: %w[carve_out]))
    status, err = ask_carve_out(widgets_pr("apps/portal/CHANGE.app.yml" => "a: 2\n"))
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  def test_a_window_for_this_repo_does_not_cover_a_pr_in_another_repo
    widgets_project!
    record(attrs(scope: %w[carve_out]))
    status, err = ask_carve_out(widgets_pr("scripts/x_guard.rb" => "x\n"), url: "https://github.com/acme/other/pull/612")
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  # CHANGE.md is pinned: a window never stands in for its tap, so a PR that
  # could strip the carve-out list is posted, not refused as covered.
  def test_change_md_under_a_carve_out_window_is_posted
    widgets_project!
    record(attrs(scope: %w[carve_out]))
    status, err = ask_carve_out(widgets_pr("CHANGE.md" => "#{GOVERNED_CHANGE_MD}\nmore\n"))
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  # Decision 19: a never-waived file needs a phone tap even inside a carve_out
  # window, so the request is posted, not refused as covered.
  def test_a_never_waived_carve_out_under_a_carve_out_window_is_posted
    widgets_project!
    record(attrs(scope: %w[carve_out]))
    dir = File.join(@home, "fx")
    FileUtils.mkdir_p(dir)
    policy = GOVERNED_CHANGE_MD.sub("change_policy:\n", "change_policy:\n  admin_bypass:\n    carve_out_paths: [scripts/required_ci.rb]\n")
    fx = build_pr_fixture(dir, base: { "CHANGE.md" => policy, "apps/portal/CHANGE.app.yml" => "a: 1\n" },
                               pr_files: { "scripts/required_ci.rb" => "x\n" })
    status, err = ask_carve_out(fx)
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  def test_a_base_with_no_change_md_is_posted
    widgets_project!
    record(attrs(scope: %w[carve_out]))
    dir = File.join(@home, "fx")
    FileUtils.mkdir_p(dir)
    fx = build_pr_fixture(dir, pr_files: { "scripts/x_guard.rb" => "x\n" })
    status, err = ask_carve_out(fx)
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  # Fails the first call `gh` gets that matches `kind` (the coverage check
  # reads first); every later call works, so the request itself posts.
  def failing_once(fx, kind)
    failed = false
    lambda do |*args|
      if args.first(kind.size) == kind && !failed
        failed = true
        raise ChangePrFacts::Unreadable, "down"
      end

      pr_gh(fx).call(*args)
    end
  end

  def test_a_failing_base_branch_read_is_posted
    widgets_project!
    record(attrs(scope: %w[carve_out]))
    fx = widgets_pr("scripts/x_guard.rb" => "x\n")
    status, err = ask_carve_out(fx, gh: failing_once(fx, %w[api]))
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  def test_a_failing_pr_view_head_read_is_posted
    widgets_project!
    record(attrs(scope: %w[carve_out]))
    fx = widgets_pr("scripts/x_guard.rb" => "x\n")
    status, err = ask_carve_out(fx, gh: failing_once(fx, %w[pr view]))
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  # The coverage check's fetch finds no repository; the origin appears at the
  # fetch URL when the request itself reads the PR head.
  def test_a_failing_session_file_and_change_md_read_is_posted
    widgets_project!
    record(attrs(scope: %w[carve_out]))
    fx = widgets_pr("scripts/x_guard.rb" => "x\n")
    late = "#{fx[:origin]}-late"
    views = 0
    gh = lambda do |*args|
      views += 1 if args.first(2) == %w[pr view]
      File.rename(fx[:origin], late) if views == 2 && !File.exist?(late)
      pr_gh(fx).call(*args)
    end
    status, err = ask("carve-out", "--summary", "x", "--pr-url", PrGitFixture::PR_URL, io: { gh: gh, fetch_url: late }, sha: fx[:head_sha])
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  def test_an_autopilot_request_covered_in_gates_and_end_is_refused
    id = record(attrs(scope: %w[carve_out review], ends: T0 + 5 * 3600))
    status, err = ask("autopilot", "--summary", "x", "--scope", "review", "--expires", "4h")
    assert_equal 2, status
    assert_includes err, "already covered by autopilot #{id[0, 12]} (carve_out, review)"
    assert_tap "covered", id
  end

  def test_an_autopilot_request_that_extends_the_end_is_posted
    record(attrs(scope: %w[carve_out review], ends: T0 + 5 * 3600))
    status, err = ask("autopilot", "--summary", "x", "--scope", "review", "--expires", "6h")
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  def test_an_autopilot_request_that_adds_a_gate_is_posted
    record(attrs(scope: %w[carve_out review], ends: T0 + 5 * 3600))
    status, err = ask("autopilot", "--summary", "x", "--scope", "review,run_script", "--expires", "2h")
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  def test_an_override_request_under_a_window_listing_every_gate_is_posted
    record(attrs(scope: ApprovalConsole::Canonical::AUTOPILOT_GATES - %w[carve_out_locked]))
    status, err = ask("override", "--reason", "a reason of twenty-plus characters")
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  def test_a_run_script_request_with_no_prior_receipt_under_a_run_script_window_is_covered
    id = record(attrs(scope: %w[run_script]))
    assert_equal 2, ask("run-script", "--script", __FILE__, "--title", "t").first
    assert_tap "covered", id
  end

  # The runner takes a recorded receipt for this script and commit first and
  # refuses a stale one without asking the window, so the window cannot run it.
  def test_a_run_script_request_with_a_stale_receipt_under_a_run_script_window_is_posted
    record(attrs(scope: %w[run_script]))
    ChangeRunScriptStore.new(root: File.join(@home, ".claude", "cf", "change", ChangeRunScriptStore::DIR))
                        .record(repo: @repo, script_sha256: Digest::SHA256.hexdigest(File.binread(__FILE__)), sha: SHA,
                                proof: { "kind" => "webauthn+totp", "body" => "{}" }, policy_sha: "x", recorded_by: "t")
    status, err = ask("run-script", "--script", __FILE__, "--title", "t")
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  # A window narrowed to spec waives spec tags and no other family, on both paths.
  def test_waive_and_the_request_path_agree_on_the_same_windows
    record(narrowed(%w[spec]))
    refute_nil autopilot.waive!("release", guard: "g", match: { release_tag: "spec" })
    assert_equal 2, ask("release", "--tag", "spec/v1.0.0").first
    assert_nil autopilot.waive!("release", guard: "g", match: { release_tag: "skills" })
    assert_equal 0, ask("release", "--tag", "skills/v1.0.0").first
  end

  def test_an_unreadable_autopilot_store_posts_the_request
    record(attrs(scope: %w[release]))
    broken = Object.new
    broken.define_singleton_method(:all) { raise Errno::EACCES, "nope" }
    status, err = ask("release", "--tag", "skills/v1.0.0", io: { autopilot: autopilot(autopilots: broken) })
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  def test_a_blank_release_tag_is_refused_for_the_tag_not_as_covered
    record(attrs(scope: %w[release]))
    status, err = ask("release", "--tag", " ")
    assert_equal 2, status
    assert_includes err, "release needs --tag"
    assert_tap "refused", nil
  end

  def test_an_autopilot_request_with_empty_scopes_is_refused_not_covered
    record(attrs(scope: %w[review]))
    status, err = ask("autopilot", "--summary", "x", "--scope", ",", "--expires", "90m")
    assert_equal 2, status
    assert_includes err, "autopilot needs --scope"
    assert_tap "refused", nil
  end

  def test_an_expired_window_does_not_cover
    record(attrs(scope: %w[release], ends: T0 + 7200))
    @now = T0 + 7200
    status, err = ask("release", "--tag", "skills/v1.0.0")
    assert_equal 0, status, err
    assert_tap "requested", nil
  end

  def test_renew_check_with_no_window_exits_zero
    code, out = renew_check
    assert_equal 0, code
    assert_includes out, "no autopilot is active"
  end
end
