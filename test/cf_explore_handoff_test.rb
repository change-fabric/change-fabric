# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "open3"
require "fileutils"
require "rbconfig"
require_relative "support/bounded_command"
require_relative "../scripts/cf_explore"

# The handoff bundle without a browser or a container: the markdown sections
# (tested and passed, acceptance criteria with one verdict each, findings with
# repro steps, gaps that are never empty), the evidence policy applied to every
# line (secrets, console errors, failed requests, off-limits pages), the file
# modes, the retention sweep, and the media steps with their runners swapped.
# The real encoder and PDF renderer run in cf_explore_handoff_docker_test.rb.
class CfExploreHandoffTest < Minitest::Test
  SECRET_BEARER = "abcDEF123456789secret"
  SLOP = [ 0x2014, 0x2022, 0x2026 ].pack("U*")

  def test_a_failed_navigation_is_not_passed_and_is_a_gap
    steps = [ { "n" => 1, "op" => "goto", "url" => "http://localhost:3000/", "ok" => false, "start" => true } ]
    text = handoff(make_session(steps: steps))
    refute_includes section(text, "Tested and passed"), "action completed"
    assert_includes section(text, "Gaps and risks for the human"), "1 step failed (goto x1)"
  end

  def test_the_encoder_is_killed_and_reaped_at_the_deadline
    skip "no sleep binary" unless File.executable?("/bin/sleep")
    old = CfExploreMedia::VIDEO_TIMEOUT_S
    CfExploreMedia.send(:remove_const, :VIDEO_TIMEOUT_S)
    CfExploreMedia.const_set(:VIDEO_TIMEOUT_S, 1)
    started = Time.now
    assert_raises(Timeout::Error) { CfExploreMedia.send(:run_docker, [ "/bin/sleep", "30" ]) }
    assert_operator Time.now - started, :<, 10
  ensure
    CfExploreMedia.send(:remove_const, :VIDEO_TIMEOUT_S)
    CfExploreMedia.const_set(:VIDEO_TIMEOUT_S, old)
  end

  # The in-page marker uses the accessible name: for/wrapping labels,
  # aria-label and aria-labelledby, not only name, id and placeholder.
  def test_cf_mark_redacts_fields_named_by_labels
    skip "node not available" unless system("node", "-e", "0", out: File::NULL, err: File::NULL)
    src = File.read(File.expand_path("../scripts/cf_explore_cdp.js", __dir__))
    body = src[/window\.__cfIsSensitive = .*?window\.__cfMark = \(\) => \{.*?\n  \}\n/m]
    refute_nil body
    refute_match(/FIELD_NAME_RE/, src, "one sensitivity check, no second copy")
    driver = <<~JS
      const mk = (attrs, labels = [], type = "text") => ({ name: "", id: "", type, value: "", labels, set: [], getAttribute(k) { return attrs[k] ?? null }, hasAttribute(k) { return this.set.includes(k) }, setAttribute(k) { this.set.push(k) } })
      const named = /(pass|secret|token|card|ssn|cvv|cvc)/i
      const shaped = /\\b\\d{3}-\\d{2}-\\d{4}\\b/
      const els = [
        mk({}, [{ textContent: "Access token" }]),
        mk({ "aria-labelledby": "lbl" }),
        mk({ "aria-label": "Card number" }),
        mk({}, [{ textContent: "Nickname" }]),
        mk({ autocomplete: "current-password" }),
        mk({}, [], "password")
      ]
      globalThis.document = { querySelectorAll: () => els, getElementById: (id) => (id === "lbl" ? { textContent: "API secret" } : null) }
      globalThis.window = globalThis
      #{body}
      window.__cfMark()
      console.log(JSON.stringify(els.map((e) => e.set.length)))
    JS
    out, status = BoundedCommand.capture([ "node", "-e", driver ], seconds: 10)
    assert status.success?, out
    assert_equal [ 1, 1, 1, 0, 1, 1 ], JSON.parse(out)
  end

  # Screencast frames: the URL is bound on arrival and secret fields are
  # blurred by CSS and a mutation observer, not only the 400 ms tick.
  def test_screencast_binds_frame_url_and_blurs_prefilled_secrets_early
    src = File.read(File.expand_path("../scripts/cf_explore_cdp.js", __dir__))
    assert_match(/function writeFrame\(data, frameUrl\)/, src)
    assert_match(/pendingFrame = \{ data: params\.data, url: currentUrl \}/, src)
    assert_match(/if \(matchesOffLimits\(currentUrl\)\) \{ pendingFrame = null; return \}/, src)
    assert_includes src, "new MutationObserver(() => window.__cfMark())"
    assert_includes src, "namedSelectors"
  end

  def setup
    @root = Dir.mktmpdir("cf-handoff")
    @old = ENV.to_h.slice("CF_QA_SESSIONS_DIR", "CF_EXPLORE_MEDIA", "CF_QA_RETENTION_DAYS")
    ENV["CF_QA_SESSIONS_DIR"] = @root
    ENV["CF_EXPLORE_MEDIA"] = "0"
    ENV.delete("CF_QA_RETENTION_DAYS")
  end

  def teardown
    %w[CF_QA_SESSIONS_DIR CF_EXPLORE_MEDIA CF_QA_RETENTION_DAYS].each { |name| @old.key?(name) ? ENV[name] = @old[name] : ENV.delete(name) }
    FileUtils.rm_rf(@root)
  end

  def charter(overrides = {})
    { "lens" => "qa", "mission" => "Probe checkout", "persona" => "an engineer", "area" => "/checkout",
      "timebox_min" => 20, "step_budget" => 5, "off_limits" => [], "environment" => "local", "allow_writes" => false,
      "allowed_origins" => [ "http://localhost:3000" ] }.merge(overrides)
  end

  def uat_charter(overrides = {})
    charter({ "lens" => "uat", "persona" => "a returning shopper", "criteria" => [ "A shopper can apply a coupon", "The total updates", "An expired coupon is rejected" ] }.merge(overrides))
  end

  def make_session(charter: self.charter, steps: [], findings: [], state: "closed", reason: "stop", id: "20260101-000000-abc123", finished_at: Time.now.utc.iso8601)
    dir = File.join(@root, "proj", "repo", id)
    FileUtils.mkdir_p(dir, mode: 0o700)
    File.write(File.join(dir, "charter.json"), JSON.generate(charter))
    File.write(File.join(dir, "steps.jsonl"), steps.map { |row| "#{JSON.generate(row)}\n" }.join)
    File.write(File.join(dir, "findings.jsonl"), findings.map { |row| "#{JSON.generate(row)}\n" }.join)
    terminal = { "reason" => reason, "finished_at" => finished_at }
    File.write(File.join(dir, "session.json"), JSON.generate({ "id" => id, "state" => state, "terminal" => terminal, "started_at" => finished_at }))
    dir
  end

  def handoff(dir) = File.read(CfExploreHandoff.build(dir))

  def section(text, heading) = text[/## #{Regexp.escape(heading)}\n\n(.*?)(?=\n## |\z)/m, 1].to_s

  # ---- the markdown ----

  def test_the_qa_bundle_has_every_section_and_says_what_passed
    steps = [ { "n" => 1, "op" => "goto", "url" => "http://localhost:3000/cart", "start" => true },
              { "n" => 2, "op" => "click", "target" => { "role" => "button", "name" => "Apply" }, "url" => "http://localhost:3000/cart" },
              { "n" => 3, "op" => "click", "target" => { "role" => "link", "name" => "Help" }, "url" => "http://localhost:3000/help" },
              { "n" => 4, "op" => "observe", "url" => "http://localhost:3000/help" } ]
    findings = [ { "id" => "F-001", "title" => "Cart crashes", "triage" => "bug", "repro_steps" => [ "Open /cart", "Click Apply" ], "url" => "http://localhost:3000/cart", "step_numbers" => [ 2 ] },
                 { "id" => "F-002", "title" => "Help opens in place", "triage" => "by-design", "repro_steps" => [ "Click Help" ] } ]
    text = handoff(make_session(steps: steps, findings: findings))
    [ "# Exploratory QA handoff", "## Charter", "## What was tested", "## Tested and passed", "## Findings",
      "## Gaps and risks for the human", "## Evidence", "Repro steps:", "1. Open /cart", "### F-001 [bug] Cart crashes" ].each { |part| assert_includes text, part }
    passed = section(text, "Tested and passed")
    assert_includes passed, "/help: 1 action completed with no open finding."
    refute_includes passed, "/cart:", "a page with a bug against it is not passed"
    assert_includes passed, "F-002 behaves as designed"
    assert_includes passed, "not proof"
    refute_includes text, "## Acceptance criteria", "the qa lens has no criteria section"
    refute_match(/[#{SLOP}]/, text)
  end

  def test_a_bundle_with_nothing_exercised_claims_nothing_and_still_lists_gaps
    text = handoff(make_session(reason: "idle"))
    assert_includes section(text, "Tested and passed"), "nothing is claimed as passed"
    gaps = section(text, "Gaps and risks for the human")
    refute_empty gaps.strip
    assert_includes gaps, "ended early (idle)"
    assert_includes gaps, "not a regression suite"
  end

  def test_the_gaps_section_is_never_empty_even_for_a_clean_stop
    steps = Array.new(5) { |i| { "n" => i + 1, "op" => "click", "url" => "http://localhost:3000/", "target" => { "role" => "button", "name" => "Go" } } }
    gaps = section(handoff(make_session(steps: steps)), "Gaps and risks for the human")
    assert_match(/^- /, gaps)
    assert_includes gaps, "not a regression suite"
    assert_includes gaps, "blurred and removed"
  end

  # ---- the uat lens ----

  def test_the_uat_bundle_has_one_verdict_per_criterion_and_gaps_for_the_rest
    dir = make_session(charter: uat_charter, steps: [ { "n" => 1, "op" => "click", "url" => "http://localhost:3000/cart", "target" => { "role" => "button", "name" => "Apply" } } ])
    assert_equal "met", CfExploreHandoff.add_verdict(dir, { "criterion" => 1, "verdict" => "met", "evidence" => [ "screenshots/001-observe.png" ] })["verdict"]
    CfExploreHandoff.add_verdict(dir, { "criterion" => 3, "verdict" => "unclear", "step_numbers" => [ 1 ], "notes" => "No expired coupon exists on staging" })
    CfExploreHandoff.add_verdict(dir, { "criterion" => 1, "verdict" => "not-met", "evidence" => [ "screenshots/002-observe.png" ] })
    text = handoff(dir)
    table = section(text, "Acceptance criteria")
    assert_match(/\| 1 \| A shopper can apply a coupon \| not-met \| screenshots\/002-observe.png \|/, table, "the latest verdict wins")
    assert_match(/\| 2 \| The total updates \| not walked \| none \|/, table)
    assert_match(/\| 3 \| An expired coupon is rejected \| unclear \| step 1 \|/, table)
    assert_includes table, "No expired coupon exists on staging"
    gaps = section(text, "Gaps and risks for the human")
    assert_includes gaps, "Criterion 1 is not met"
    assert_includes gaps, "Criterion 2 was never walked"
    assert_includes gaps, "Criterion 3 is unclear"
    refute_includes section(text, "Tested and passed"), "Criterion 1 met"
  end

  def test_a_met_criterion_is_listed_as_passed
    dir = make_session(charter: uat_charter)
    CfExploreHandoff.add_verdict(dir, { "criterion" => 2, "verdict" => "met", "evidence" => [ "screenshots/001-observe.png" ] })
    assert_includes section(handoff(dir), "Tested and passed"), "Criterion 2 met: The total updates"
  end

  def test_a_verdict_needs_a_real_criterion_a_state_and_evidence
    dir = make_session(charter: uat_charter)
    bad = CfExploreHandoff.add_verdict(dir, { "criterion" => 9, "verdict" => "maybe" })
    assert_kind_of Array, bad
    assert_equal 3, bad.size
    assert_includes bad.join, "evidence"
    assert_kind_of Array, CfExploreHandoff.add_verdict(dir, { "criterion" => 1, "verdict" => "met", "evidence" => "shot.png" })
    refute File.exist?(File.join(dir, "verdicts.jsonl")), "an invalid verdict is never written"
    error = assert_raises(CfExplore::Error) { CfExplore.add_verdict(dir, { "criterion" => 0, "verdict" => "met" }) }
    assert_equal "bad_verdict", error.code
  end

  def test_the_uat_charter_needs_criteria_and_the_draft_asks_for_them
    draft = CfExplore.draft_charter("Walk http://localhost:3000/cart as a new shopper", lens: "uat")
    assert_equal [], draft["criteria"]
    assert_includes draft["notes"].join, "acceptance criterion"
    errors = CfExplore.validate_charter(draft.reject { |key, _| key == "notes" })
    assert_includes errors.join, "at least one acceptance criterion"
    assert_empty CfExplore.validate_charter(draft.reject { |key, _| key == "notes" }.merge("criteria" => [ "A shopper can pay" ]))
    assert_includes CfExplore.validate_charter(charter("criteria" => [ "", 3 ])).join, "non-empty strings"
    assert_empty CfExplore.validate_charter(charter), "the qa lens needs no criteria"
    assert_includes CfExplore.validate_charter(charter("redact_params" => "token")).join, "redact_params"
  end

  # ---- the evidence policy ----

  def test_secrets_never_reach_handoff_markdown
    steps = [ { "n" => 1, "op" => "fill", "value" => "[redacted]", "target" => { "role" => "textbox", "name" => "Password" }, "url" => "http://localhost:3000/login?token=tok123&next=%2Fcart" },
              { "n" => 2, "op" => "fill", "value" => "123-45-6789", "target" => { "role" => "textbox", "name" => "Tax id" }, "url" => "http://localhost:3000/tax" },
              { "n" => 3, "op" => "goto", "value" => "http://localhost:3000/p?sig=abc&mytrack=zz", "url" => "http://localhost:3000/p?sig=abc&mytrack=zz" } ]
    findings = [ { "id" => "F-001", "title" => "Leaks", "triage" => "bug", "repro_steps" => [ "Send Authorization: Bearer #{SECRET_BEARER}", "Card 4242 4242 4242 4242 is shown" ],
                   "actual" => "Cookie: sid=hunter2", "url" => "http://localhost:3000/x?code=999" } ]
    text = handoff(make_session(charter: charter("redact_params" => [ "mytrack" ]), steps: steps, findings: findings))
    [ SECRET_BEARER, "tok123", "123-45-6789", "4242 4242", "hunter2", "code=999", "sig=abc", "mytrack=zz" ].each { |secret| refute_includes text, secret }
    assert_includes text, "token=redacted"
    assert_includes text, "mytrack=redacted"
    assert_includes text, "next=%2Fcart", "an ordinary parameter is kept"
  end

  def test_console_errors_and_failed_requests_are_kept_without_headers_cookies_or_tokens
    steps = [ { "n" => 1, "op" => "observe", "url" => "http://localhost:3000/", "console_errors" => 1, "failed_requests" => 2,
                "console_error_records" => [ { "kind" => "console", "text" => "fetch failed Authorization: Bearer #{SECRET_BEARER} for http://localhost:3000/api?token=tt1" } ],
                "failed_request_records" => [ { "url" => "http://localhost:3000/api/pay?session=s1&x=1", "status" => 500, "headers" => { "Cookie" => "sid=hunter2" }, "body" => "secret" },
                                              { "error" => "net::ERR_CONNECTION_REFUSED", "request_id" => "9" } ] } ]
    text = handoff(make_session(steps: steps))
    records = section(text, "Console errors and failed requests")
    assert_includes records, "console console:"
    assert_includes records, "request 500"
    assert_includes records, "net::ERR_CONNECTION_REFUSED"
    [ SECRET_BEARER, "tt1", "s1&", "hunter2", "Cookie", "\"body\"" ].each { |secret| refute_includes text, secret }
    assert_includes records, "x=1"
  end

  def test_a_record_keeps_only_known_keys_and_truncates_to_512_bytes
    record = CfExploreRedact.record({ "kind" => "console", "text" => "x" * 900, "headers" => { "Authorization" => "Bearer #{SECRET_BEARER}" }, "response_body" => "y" * 900, "status" => 404 })
    assert_equal %w[kind text status].sort, record.keys.sort
    assert_operator record["text"].bytesize, :<=, 515
    assert_equal 404, record["status"]
  end

  def test_the_redactor_handles_urls_that_do_not_parse
    assert_equal "http://[bad", CfExploreRedact.url("http://[bad")
    assert_includes CfExploreRedact.text("see http://[bad?token=zzz here"), "token=redacted"
    assert_equal "api_key=redacted", CfExploreRedact.text(" api_key=abc123").strip
    assert_includes CfExploreRedact.text("password reset ok"), "password reset ok"
  end

  def test_nothing_captured_on_an_off_limits_page_reaches_the_bundle
    dir = make_session(charter: charter("off_limits" => [ "url:*/admin/*" ]), steps: [
                         { "n" => 1, "op" => "observe", "url" => "http://host.docker.internal:3000/admin/users", "screenshot" => "screenshots/001-observe.png", "console_error_records" => [ { "kind" => "console", "text" => "admin boom" } ] },
                         { "n" => 2, "op" => "click", "url" => "http://host.docker.internal:3000/admin/users", "target" => { "role" => "button", "name" => "Hidden action" } },
                         { "n" => 3, "op" => "click", "url" => "http://host.docker.internal:3000/shop", "target" => { "role" => "button", "name" => "Visible action" } },
                         { "n" => 4, "op" => "observe", "url" => "http://host.docker.internal:3000/shop", "screenshot" => "screenshots/002-observe.png" } ])
    FileUtils.mkdir_p(File.join(dir, "screenshots"))
    %w[001 002].each { |n| File.write(File.join(dir, "screenshots", "#{n}-observe.png"), "png") }
    text = handoff(dir)
    refute_includes text, "Hidden action"
    refute_includes text, "admin boom"
    refute_includes text, "001-observe.png"
    assert_includes text, "Visible action"
    assert_includes text, "002-observe.png"
    assert_includes text, "were not captured"
  end

  def test_frames_taken_on_an_off_limits_page_are_not_used_for_the_video
    ENV["CF_EXPLORE_MEDIA"] = "1"
    dir = make_session(charter: charter("off_limits" => [ "url:*/admin/*" ]))
    FileUtils.mkdir_p(File.join(dir, "frames"))
    rows = [ { "n" => 1, "t" => 0, "file" => "frames/000001.jpg", "url" => "http://localhost:3000/shop" },
             { "n" => 2, "t" => 500, "file" => "frames/000002.jpg", "url" => "http://localhost:3000/admin/x" } ]
    rows.each { |row| File.write(File.join(dir, row["file"]), "jpg") }
    File.write(File.join(dir, "frames.jsonl"), rows.map { |row| "#{JSON.generate(row)}\n" }.join)
    seen = nil
    with_singleton(CfExploreMedia, :video, lambda { |_dir, frames:, shots:|
      seen = frames
      [ nil, "No video: stubbed." ]
    }) do
      with_singleton(CfExploreMedia, :pdf, ->(_dir, _md, _shots) { [ nil, "No PDF: stubbed." ] }) { CfExploreHandoff.build(dir, media: true) }
    end
    assert_equal [ "frames/000001.jpg" ], seen.map { |row| row["file"] }
  end

  # ---- modes ----

  def test_the_bundle_is_private_to_the_user
    dir = make_session
    FileUtils.mkdir_p(File.join(dir, "screenshots"), mode: 0o755)
    File.write(File.join(dir, "screenshots", "001-observe.png"), "png", perm: 0o644)
    FileUtils.chmod(0o755, dir)
    CfExploreHandoff.build(dir)
    assert_equal 0o700, File.stat(dir).mode & 0o777
    assert_equal 0o700, File.stat(File.join(dir, "screenshots")).mode & 0o777
    Dir.glob(File.join(dir, "**", "*")).select { |path| File.file?(path) }.each do |path|
      assert_equal 0o600, File.stat(path).mode & 0o777, path
    end
  end

  # ---- retention ----

  def test_start_sweeps_bundles_older_than_thirty_days_and_never_an_active_session
    now = Time.now
    old = (now - (31 * 86_400)).utc.iso8601
    fresh = (now - (2 * 86_400)).utc.iso8601
    gone = make_session(id: "20250101-000000-old111", finished_at: old)
    kept = make_session(id: "20260101-000000-new222", finished_at: fresh)
    active = make_session(id: "20250101-000000-act333", state: "ready", finished_at: old)
    removed = CfExplore.prune_expired(now: now)
    assert_equal [ "20250101-000000-old111" ], removed
    refute File.exist?(gone)
    assert File.exist?(kept)
    assert File.exist?(active), "a session still running is never removed"
  end

  def test_the_retention_window_can_be_overridden_and_a_bad_value_is_ignored
    now = Time.now
    dir = make_session(id: "20260101-000000-mid444", finished_at: (now - (10 * 86_400)).utc.iso8601)
    ENV["CF_QA_RETENTION_DAYS"] = "x"
    assert_equal 30, CfExplore.retention_days
    ENV["CF_QA_RETENTION_DAYS"] = "0"
    assert_equal 30, CfExplore.retention_days
    assert_empty CfExplore.prune_expired(now: now)
    ENV["CF_QA_RETENTION_DAYS"] = "7"
    assert_equal 7, CfExplore.retention_days
    assert_equal [ "20260101-000000-mid444" ], CfExplore.prune_expired(now: now)
    refute File.exist?(dir)
  end

  def test_retention_leaves_directories_that_are_not_sessions_alone
    stray = File.join(@root, "proj", "repo", "notes")
    FileUtils.mkdir_p(stray)
    File.write(File.join(stray, "keep.txt"), "x")
    assert_empty CfExplore.prune_expired(now: Time.now + (400 * 86_400))
    assert File.exist?(File.join(stray, "keep.txt"))
  end

  # ---- media, with the runners swapped ----

  def test_the_video_timeline_uses_frame_gaps_clamped_and_falls_back_to_screenshots
    frames = [ { "t" => 0, "file" => "frames/000001.jpg" }, { "t" => 10, "file" => "frames/000002.jpg" }, { "t" => 9000, "file" => "frames/000003.jpg" } ]
    timeline = CfExploreMedia.timeline(frames, [])
    assert_equal [ 0.05, 3.0, 1.5 ], timeline.map(&:last)
    assert_equal [ [ "screenshots/001-observe.png", 1.5 ] ], CfExploreMedia.timeline([], [ "screenshots/001-observe.png" ])
    list = CfExploreMedia.concat_list(timeline)
    assert_match(/\Affconcat version 1.0\nfile 'frames\/000001.jpg'\nduration 0.050\n/, list)
    assert_equal "file 'frames/000003.jpg'", list.lines.last.strip, "the last frame is repeated so its duration counts"
  end

  # A fake docker whose encode hangs: the bounded path kills it at the
  # injected limit, run_docker raises, and no video is produced even though
  # a partial output file was already on disk.
  def test_a_hung_encode_is_killed_and_never_yields_a_video
    dir = make_session
    FileUtils.mkdir_p(File.join(dir, "frames"))
    File.write(File.join(dir, "frames", "000001.jpg"), "jpg")
    File.write(File.join(dir, ".session-tmp.webm"), "partial")
    bin = Dir.mktmpdir("cf-fake-docker")
    File.write(File.join(bin, "docker"), "#!/bin/sh\n[ \"$1\" = run ] && exec sleep 30\nexit 0\n")
    File.chmod(0o755, File.join(bin, "docker"))
    old_path = ENV.fetch("PATH")
    ENV["PATH"] = "#{bin}:#{old_path}"
    old = CfExploreMedia::VIDEO_TIMEOUT_S
    CfExploreMedia.send(:remove_const, :VIDEO_TIMEOUT_S)
    CfExploreMedia.const_set(:VIDEO_TIMEOUT_S, 1)
    started = Time.now
    path, note = CfExploreMedia.video(dir, frames: [ { "t" => 0, "file" => "frames/000001.jpg" } ], shots: [])
    assert_operator Time.now - started, :<, 15
    assert_nil path
    assert_match(/\ANo video: INFRA_FAILURE: deadline 1s/, note)
    refute_path_exists File.join(dir, "session.webm")
  ensure
    ENV["PATH"] = old_path
    CfExploreMedia.send(:remove_const, :VIDEO_TIMEOUT_S)
    CfExploreMedia.const_set(:VIDEO_TIMEOUT_S, old)
    FileUtils.rm_rf(bin)
  end

  def test_the_video_runs_in_the_pinned_ffmpeg_container_with_no_network
    dir = make_session
    FileUtils.mkdir_p(File.join(dir, "frames"))
    File.write(File.join(dir, "frames", "000001.jpg"), "jpg")
    argv = nil
    runner = lambda { |command|
      argv = command
      File.write(File.join(dir, ".session-tmp.webm"), "webm")
      [ "", Struct.new(:success?).new(true) ]
    }
    path, note = CfExploreMedia.video(dir, frames: [ { "t" => 0, "file" => "frames/000001.jpg" } ], shots: [], runner: runner)
    assert_nil note
    assert_equal File.join(dir, "session.webm"), path
    assert_equal 0o600, File.stat(path).mode & 0o777
    assert_includes argv, ChangeDocker::FFMPEG_IMAGE
    assert_equal "none", argv[argv.index("--network") + 1]
    assert_includes argv, "libvpx-vp9"
    refute File.exist?(File.join(dir, ".video.ffconcat")), "the working files are removed"
  end

  def test_a_failed_encode_is_a_note_not_an_error_and_the_markdown_still_ships
    ENV["CF_EXPLORE_MEDIA"] = "1"
    dir = make_session
    FileUtils.mkdir_p(File.join(dir, "screenshots"))
    File.write(File.join(dir, "screenshots", "001-observe.png"), "png")
    failing = ->(_argv) { [ "boom: no encoder", Struct.new(:success?).new(false) ] }
    path, note = CfExploreMedia.video(dir, frames: [], shots: [ "screenshots/001-observe.png" ], runner: failing)
    assert_nil path
    assert_includes note, "encoder failed"
    with_singleton(CfExploreMedia, :video, ->(_dir, frames:, shots:) { [ nil, note ] }) do
      with_singleton(CfExploreMedia, :pdf, ->(_dir, _md, _shots) { [ nil, "No PDF: the renderer returned nothing." ] }) do
        text = File.read(CfExploreHandoff.build(dir, media: true))
        assert_includes section(text, "Bundle notes"), "No video"
        assert_includes section(text, "Bundle notes"), "No PDF"
        assert_includes text, "## Findings"
      end
    end
  end

  def test_media_can_be_switched_off
    dir = make_session
    called = false
    with_singleton(CfExploreMedia, :video, ->(*_args, **_kw) { called = true }) do
      CfExploreHandoff.build(dir, media: true)
    end
    refute called, "CF_EXPLORE_MEDIA=0 skips the renderers"
  end

  def test_a_failed_pdf_rebuild_removes_the_previous_pdf
    dir = make_session
    require "base64"
    path, = CfExploreMedia.pdf(dir, "# Old\n", [], renderer: ->(_source) { Base64.strict_encode64("%PDF old") })
    assert File.exist?(path)
    _none, note = CfExploreMedia.pdf(dir, "# New\n", [], renderer: ->(_source) { raise "no docker" })
    assert_includes note, "no docker"
    refute File.exist?(path), "a stale handoff.pdf must not stay behind"
  end

  def test_url_fragments_are_scrubbed_with_or_without_a_query_string
    refute_includes CfExploreRedact.url("https://example.com/callback#access_token=SECRET123"), "SECRET123"
    refute_includes CfExploreRedact.text("landed on https://example.com/callback#access_token=SECRET123 ok"), "SECRET123"
    assert_equal "https://e.com/p#state=ok", CfExploreRedact.url("https://e.com/p#state=ok")
  end

  def test_the_pdf_is_written_from_the_renderers_base64_and_lists_itself_as_evidence
    dir = make_session
    require "base64"
    renderer = ->(source) { Base64.strict_encode64("%PDF-1.7 fake") if source.include?("page.pdf") }
    path, note = CfExploreMedia.pdf(dir, "# Title\n", [], renderer: renderer)
    assert_nil note
    assert_equal "%PDF-1.7 fake", File.read(path)
    assert_equal 0o600, File.stat(path).mode & 0o777
    _none, note = CfExploreMedia.pdf(dir, "# Title\n", [], renderer: ->(_source) { "" })
    assert_includes note, "returned nothing"
    _raised, note = CfExploreMedia.pdf(dir, "# Title\n", [], renderer: ->(_source) { raise "no docker" })
    assert_includes note, "no docker"
  end

  def test_the_pdf_html_escapes_content_inlines_screenshots_and_blocks_all_other_requests
    dir = make_session
    FileUtils.mkdir_p(File.join(dir, "screenshots"))
    File.binwrite(File.join(dir, "screenshots", "001-observe.png"), "\x89PNG fake")
    md = "# Title <b>x</b>\n\n## Findings\n\n- one `code` item\n1. first\n\n| A | B |\n| --- | --- |\n| 1 \\| 2 | <script>alert(1)</script> |\n"
    html = CfExploreMedia.html(dir, md, [ "screenshots/001-observe.png" ])
    assert_includes html, "&lt;b&gt;x&lt;/b&gt;"
    assert_includes html, "<code>code</code>"
    assert_includes html, "<th>A</th>"
    assert_includes html, "1 | 2"
    refute_includes html, "<script>alert"
    assert_match(%r{<img alt="screenshots/001-observe.png" src="data:image/png;base64,}, html)
    source = CfExploreMedia.pdf_module(html)
    assert_includes source, "req.abort()"
    assert_includes source, "page.pdf("
  end

  # ---- CLI ----

  def test_the_cli_records_a_verdict_and_refuses_in_ci
    dir = make_session(charter: uat_charter)
    file = File.join(@root, "verdict.json")
    File.write(file, JSON.generate({ "criterion" => 1, "verdict" => "met", "evidence" => [ "screenshots/001-observe.png" ] }))
    script = File.expand_path("../scripts/cf_explore_handoff.rb", __dir__)
    env = { "CI" => nil, "GITHUB_ACTIONS" => nil, "CF_EXPLORE_MEDIA" => "0" }
    out, status = Open3.capture2(env, RbConfig.ruby, script, "verdict", dir, "--json", file)
    assert status.success?, out
    assert_equal "met", JSON.parse(out)["verdict"]
    assert_includes File.read(File.join(dir, "handoff.md")), "| 1 | A shopper can apply a coupon | met |"
    File.write(file, JSON.generate({ "criterion" => 7, "verdict" => "met", "evidence" => [ "x" ] }))
    out, status = Open3.capture2(env, RbConfig.ruby, script, "verdict", dir, "--json", file)
    assert_equal 1, status.exitstatus
    assert_equal "bad_verdict", JSON.parse(out).dig("error", "code")
    _out, _err, status = Open3.capture3({ "CI" => "1" }, RbConfig.ruby, script, "verdict", dir, "--json", file)
    assert_equal 2, status.exitstatus
    out, status = Open3.capture2(env, RbConfig.ruby, File.expand_path("../scripts/cf_explore.rb", __dir__), "verdict", dir, "--json", file)
    assert_equal 1, status.exitstatus
    assert_equal "bad_verdict", JSON.parse(out).dig("error", "code")
  end

  # minitest/mock is not bundled; swap a singleton method for one block.
  def with_singleton(object, name, impl)
    original = object.method(name)
    object.singleton_class.send(:define_method, name, &impl)
    yield
  ensure
    object.singleton_class.send(:define_method, name, &original)
  end
end
