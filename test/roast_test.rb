# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require_relative "../scripts/roast"
require_relative "../scripts/roast_video"
require_relative "../scripts/roast_audio"
require_relative "imagegen_helpers"
require_relative "enroll_helpers"
require_relative "key_project_helpers"
require_relative "../scripts/key_project"

# These tests drive the API path; the default backend would try the host's real codex.
ENV["CF_ROAST_BACKEND"] = "api"

class RoastTest < Minitest::Test
  include ImagegenHelpers
  include EnrollHelpers
  include KeyProjectHelpers

  # The P1 cites a policy line setup writes to DESIGN.md in the repo dir, so
  # a decide over this critic with --repo @dir finds its evidence.
  POLICY_LINE = "Every screen has one primary action."
  NO_EVIDENCE = { "kind" => "none", "quote" => "", "ref" => nil }.freeze
  CRITIC = {
    "score" => 6, "summary" => "Muddled hero.",
    "issues" => [
      { "priority" => "P1", "screen" => "home", "problem" => "No clear action", "fix" => "One primary button",
        "evidence" => { "kind" => "policy", "quote" => POLICY_LINE, "ref" => "DESIGN.md:1" } },
      { "priority" => "P2", "screen" => "home", "problem" => "Tight leading", "fix" => "Raise line height", "evidence" => NO_EVIDENCE }
    ],
    "thirty_second_test" => { "verdict" => "partial", "reason" => "Purpose unclear" },
    "purpose_test" => [ { "outcome" => "Say what the groomer app does", "verdict" => "partial", "reason" => "Hero is vague" } ]
  }.freeze

  # A Responses-API reply wrapping the critic JSON.
  class RoastHttp < ImagegenHelpers::FakeHttp
    def initialize(critic = CRITIC, code = "200")
      super(code)
      @critic = critic
    end

    def request(req)
      @requests << req
      body = { "output" => [ { "type" => "message", "content" => [ { "type" => "output_text", "text" => JSON.generate(@critic) } ] } ] }
      ImagegenHelpers::FakeResponse.new(@code, JSON.generate(body))
    end
  end

  def setup
    @dir = Dir.mktmpdir
    @cache = File.join(@dir, ".cache")
    @roast = File.join(@dir, "roast")
    @out = StringIO.new
    @brief = File.join(@dir, "brief.txt")
    File.write(@brief, "A booking site for dog groomers")
    File.write(File.join(@dir, "DESIGN.md"), "#{POLICY_LINE}\n")
    @shot = write_fixture(@dir, "home.png")
    enroll_home!("openai")
  end

  def teardown
    restore_home!
    FileUtils.remove_entry(@dir)
  end

  def run_cli(*args, cache: @cache, http: RoastHttp.new, runner: nil)
    review = args.include?("--no-default-review") ? [] : [ "--audience", "Dog groomers", "--purpose", "Book a slot" ]
    args -= [ "--no-default-review" ]
    code = Roast::Cli.run([ "--brief", @brief, "--shot", @shot, "--cache", cache, "--out-dir", @roast, *review, *args ], out: @out, http: http, codex_runner: runner)
    [ code, @out.string, http ]
  end

  def test_transcript_reaches_the_critic_only_when_given
    transcript = File.join(@dir, "transcript.txt")
    File.write(transcript, "a [0.0s to 2.0s, 120 wpm]: One two")
    code, _text, http = run_cli("--transcript", transcript)
    assert_equal 0, code
    assert_includes http.requests.first.body, "Narration transcript and captions"
    assert_includes http.requests.first.body, "One two"
    _code, _text, plain = run_cli("--round", "2")
    refute_includes plain.requests.first.body, "Narration transcript"
  end

  def test_review_contract_reaches_the_request_and_flags_win_over_storyboard_and_change_md
    write_change({ "kind" => "promo", "audience" => "From CHANGE.md" })
    board = File.join(@dir, "storyboard.json")
    File.write(board, JSON.generate("review" => { "kind" => "demo", "audience" => "From storyboard", "purpose" => [ "Story outcome" ] }))
    _code, _text, http = run_cli("--repo", @dir, "--storyboard", board, "--kind", "explainer", "--no-default-review",
                                 "--purpose", "Flag outcome one", "--purpose", "Flag outcome two")
    body = http.requests.first.body
    assert_includes body, "Kind: explainer"
    assert_includes body, "Audience: From storyboard"
    assert_includes body, "1. Flag outcome one"
    assert_includes body, "2. Flag outcome two"
    refute_includes body, "Story outcome"
    refute_includes body, "From CHANGE.md"
  end

  def test_storyboard_and_change_md_fill_in_when_no_flags
    write_change({ "kind" => "explainer", "audience" => "From CHANGE.md" })
    board = File.join(@dir, "storyboard.json")
    File.write(board, JSON.generate("review" => { "purpose" => [ "Story outcome" ] }))
    _code, _text, http = run_cli("--repo", @dir, "--storyboard", board, "--no-default-review")
    assert_includes http.requests.first.body, "Kind: explainer"
    assert_includes http.requests.first.body, "Audience: From CHANGE.md"
    assert_includes http.requests.first.body, "1. Story outcome"
  end

  def test_refuses_without_audience_or_purpose_before_any_call
    code, out, http = run_cli("--no-default-review", "--purpose", "Something")
    assert_equal 1, code
    assert_includes out, "no audience"
    assert_empty http.requests
    @out = StringIO.new
    code, out, http = run_cli("--no-default-review", "--audience", "Somebody")
    assert_equal 1, code
    assert_includes out, "no purpose"
    assert_empty http.requests
  end

  def test_unknown_kind_is_refused
    code, out, = run_cli("--kind", "trailer")
    assert_equal 1, code
    assert_includes out, "kind must be one of"
  end

  def test_prompt_carries_anchors_purpose_test_and_production_facts
    prompt = Roast::SYSTEM_PROMPT
    assert_match(/3 means it fails its audience/, prompt)
    assert_match(/5 means it has a\s+blocking flaw/, prompt)
    assert_match(/9 means ship\s+it to this audience/, prompt)
    assert_match(/sidecar srt or vtt/, prompt)
    assert_match(/explainer:.*no call to action/m, prompt)
    refute_match(/first-time\s+visitor/, prompt)
  end

  def test_schema_is_strict_and_requires_purpose_test
    assert_equal false, Roast::SCHEMA[:additionalProperties]
    assert_includes Roast::SCHEMA[:required], "purpose_test"
    item = Roast::SCHEMA.dig(:properties, :purpose_test, :items)
    assert_equal false, item[:additionalProperties]
    assert_equal %w[outcome verdict reason], item[:required]
  end

  def test_issue_saving_is_a_required_nullable_object_of_nullable_counts
    item = Roast::SCHEMA.dig(:properties, :issues, :items)
    assert_empty item[:required].map(&:to_sym) - item[:properties].keys, "strict mode needs every property required"
    assert_includes item[:required], "saving"
    saving = item[:properties][:saving]
    assert_equal %w[object null], saving[:type]
    assert_equal false, saving[:additionalProperties]
    assert_equal %w[lines files deps], saving[:required]
    saving[:properties].each_value { |v| assert_equal %w[integer null], v[:type] }
    assert_match(/saving: estimated lines, files, deps removed/, Roast::SYSTEM_PROMPT)
  end

  def test_saving_renders_as_an_estimate_only_when_present
    issues = [ CRITIC["issues"][0].merge("saving" => { "lines" => 40, "files" => 2, "deps" => nil }),
               CRITIC["issues"][1].merge("saving" => nil) ]
    code, = run_cli(http: RoastHttp.new(CRITIC.merge("issues" => issues)))
    assert_equal 0, code
    md = File.read(File.join(@roast, "round-1.md"))
    assert_includes md, "Saving: ~40 lines, ~2 files (estimate)"
    assert_equal 1, md.scan("Saving:").size
  end

  def test_legacy_round_without_saving_still_validates_and_renders
    Roast.validate_critic!(CRITIC)
    refute_includes Roast.render_markdown(CRITIC, 1), "Saving:"
  end

  def test_malformed_saving_is_rejected
    [ { "lines" => -1, "files" => 0, "deps" => 0 }, { "lines" => 1 }, { "lines" => "5", "files" => nil, "deps" => nil }, 3 ].each do |bad|
      critic = CRITIC.merge("issues" => [ CRITIC["issues"][0].merge("saving" => bad) ])
      err = assert_raises(Roast::RequestError) { Roast.validate_critic!(critic) }
      assert_includes err.message, "saving is invalid"
    end
  end

  def test_critic_without_a_valid_purpose_test_is_rejected
    bad = CRITIC.merge("purpose_test" => [ { "outcome" => "x", "verdict" => "maybe", "reason" => "r" } ])
    code, = run_cli(http: RoastHttp.new(bad))
    assert_equal 1, code
  end

  def test_markdown_lists_each_purpose_outcome
    run_cli
    md = File.read(File.join(@roast, "round-1.md"))
    assert_includes md, "- partial: Say what the groomer app does (Hero is vague)"
  end

  def test_round_one_logs_json_and_markdown_after_the_estimate
    code, text, http = run_cli
    assert_equal 0, code
    assert_operator text.index("estimate"), :<, text.index("roast:")
    assert_equal Roast.normalize_critic(CRITIC, 1), JSON.parse(File.read(File.join(@roast, "round-1.json")))
    assert_includes File.read(File.join(@roast, "round-1.md")), "P1 (home): No clear action"
    assert_equal 1, http.requests.size
  end

  def test_request_carries_image_brief_schema_and_never_the_key_in_output
    _, text, http = run_cli
    req = http.requests.first
    body = JSON.parse(req.body)
    user = body["input"].last["content"]
    assert_equal "input_image", user[1]["type"]
    assert user[1]["image_url"].start_with?("data:image/png;base64,")
    assert_includes user[0]["text"], "dog groomers"
    assert_equal "json_schema", body["text"]["format"]["type"]
    assert_equal "Bearer sk-test-secret", req["Authorization"]
    refute_includes text, "sk-test-secret"
  end

  def test_model_defaults_and_is_overridable
    assert_equal "gpt-x", Roast.build_request(brief: "b", shots: [ @shot ], history: [], round: 1, model: "gpt-x")[:body][:model]
    assert_equal Roast::MODEL, Roast.build_request(brief: "b", shots: [ @shot ], history: [], round: 1)[:body][:model]
  end

  def test_aliases_resolve_and_full_ids_pass_through
    assert_equal "gpt-6.1-terra", Roast.resolve_model("terra")
    assert_equal "gpt-6.1-sol", Roast.resolve_model("sol")
    assert_equal "gpt-9-custom", Roast.resolve_model("gpt-9-custom")
  end

  def test_default_model_is_terra_for_text_kinds_and_sol_for_visual
    %w[email doc pr post diff code arch infra].each { |k| assert_equal "gpt-6.1-terra", Roast.default_model(k), k }
    [ nil, "explainer", "promo", "demo" ].each { |k| assert_equal "gpt-6.1-sol", Roast.default_model(k), k.inspect }
  end

  def test_model_chain_is_flag_then_env_then_config_then_default
    env = { "CF_ROAST_MODEL" => "terra" }
    assert_equal "gpt-6.1-sol", Roast.model_for(kind: "doc", flag: "sol", config: "terra", env: env)
    assert_equal "gpt-6.1-terra", Roast.model_for(kind: "doc", config: "sol", env: env)
    assert_equal "gpt-6.1-terra", Roast.model_for(kind: "doc", config: "terra", env: {})
    assert_equal "gpt-6.1-terra", Roast.model_for(kind: "doc", env: { "CF_ROAST_MODEL" => " " })
    assert_equal "gpt-6.1-sol", Roast.model_for(env: { "CF_ROAST_MODEL" => " " })
  end

  def test_any_shot_defaults_to_sol_unless_flag_env_or_config_says_otherwise
    assert_equal "gpt-6.1-sol", Roast.model_for(kind: "doc", env: {}, shots: true)
    assert_equal "gpt-6.1-terra", Roast.model_for(kind: "doc", env: {}, shots: false)
    assert_equal "gpt-6.1-terra", Roast.model_for(kind: "doc", flag: "terra", env: {}, shots: true)
    assert_equal "gpt-6.1-terra", Roast.model_for(kind: "doc", env: { "CF_ROAST_MODEL" => "terra" }, shots: true)
    assert_equal "gpt-6.1-terra", Roast.model_for(kind: "doc", config: "terra", env: {}, shots: true)
  end

  def test_doc_kind_with_a_shot_estimates_at_sol_rates
    code, text, http = run_cli("--kind", "doc", "--estimate-only")
    assert_equal 0, code
    assert_includes text, "1 image(s)"
    assert_includes text, "to gpt-6.1-sol"
    assert_empty http.requests
  end

  def test_effort_defaults_to_medium_in_the_body
    assert_equal({ "effort" => "medium" }, JSON.parse(JSON.generate(Roast.build_request(brief: "b", shots: [ @shot ], history: [], round: 1)[:body]))["reasoning"])
    _, _, http = run_cli("--model", "terra", "--effort", "high")
    body = JSON.parse(http.requests.last.body)
    assert_equal "gpt-6.1-terra", body["model"]
    assert_equal "high", body["reasoning"]["effort"]
  end

  def test_effort_none_on_sol_and_unknown_effort_are_refused
    code, out, http = run_cli("--model", "sol", "--effort", "none")
    assert_equal 2, code
    assert_includes out, "effort none is not supported on gpt-6.1-sol"
    assert_empty http.requests
    code, out, = run_cli("--effort", "turbo")
    assert_equal 2, code
    assert_includes out, "unknown effort"
    assert_equal "none", Roast.check_effort!("none", "gpt-6.1-terra")
  end

  # The default cache lives in the cf store keyed by project, never inside
  # the repo, where untracked files trip format and pre-push checks.
  def test_default_cache_lives_in_the_cf_store_by_project
    home = File.join(@dir, "home")
    repo = File.join(@dir, "repo")
    FileUtils.mkdir_p(repo)
    root = Roast.default_cache(repo, home: home)
    assert_equal File.join(home, ".claude", "cf", "roasts", File.realpath(repo).tr("/", "-")), root
    refute root.start_with?(File.realpath(repo))
  end

  # Old in-repo entries move to the store under the same key, so a rerun
  # stays free, and the emptied .cache dir is removed.
  def test_legacy_in_repo_cache_moves_to_the_store_with_its_key
    repo = File.join(@dir, "repo")
    old = File.join(repo, ".cache", "roasts")
    FileUtils.mkdir_p(old)
    File.write(File.join(old, "abc.json"), "{}")
    store = File.join(@dir, "store")
    FileUtils.mkdir_p(File.join(store, "roasts"))
    File.write(File.join(store, "roasts", "kept.json"), "new")
    File.write(File.join(old, "kept.json"), "old")
    frames = File.join(repo, ".cache", "roast-video-frames", "k1")
    FileUtils.mkdir_p(frames)
    File.write(File.join(frames, ".done"), "")
    assert_equal 3, Roast.adopt_legacy_cache(repo, store)
    assert File.file?(File.join(store, "roast-video-frames", "k1", ".done"))
    assert_equal "{}", File.read(File.join(store, "roasts", "abc.json"))
    assert_equal "new", File.read(File.join(store, "roasts", "kept.json"))
    refute File.exist?(File.join(repo, ".cache"))
    assert_equal 0, Roast.adopt_legacy_cache(repo, store)
  end

  # A symlinked .cache is left in place (its target untouched) rather than
  # failing rmdir, so the CLI still runs.
  def test_symlinked_legacy_cache_root_is_kept
    repo = File.join(@dir, "repo")
    target = File.join(@dir, "external")
    FileUtils.mkdir_p([ repo, File.join(target, "roasts") ])
    File.write(File.join(target, "roasts", "abc.json"), "{}")
    File.symlink(target, File.join(repo, ".cache"))
    store = File.join(@dir, "store")
    assert_equal 1, Roast.adopt_legacy_cache(repo, store)
    assert File.symlink?(File.join(repo, ".cache"))
    assert Dir.exist?(target)
    assert_equal 0, Roast.adopt_legacy_cache(repo, store)
  end

  def test_cli_without_cache_writes_nothing_inside_the_repo
    repo = File.join(@dir, "repo")
    FileUtils.mkdir_p(repo)
    code = Roast::Cli.run([ "--repo", repo, "--brief", @brief, "--shot", @shot, "--out-dir", @roast,
                            "--audience", "Dog groomers", "--purpose", "Book a slot" ], out: @out, http: RoastHttp.new)
    assert_equal 0, code, @out.string
    refute File.exist?(File.join(repo, ".cache"))
    refute_empty Dir.glob(File.join(Roast.default_cache(repo), "roasts", "*.json"))
  end

  def test_medium_effort_keeps_the_pre_effort_cache_key
    base = { brief: "b", shots: [ @shot ], history: [], round: 1, model: "gpt-6.1-sol" }
    legacy = WalkthroughCache.key({ model: "gpt-6.1-sol", brief: "b", round: 1, history: [], prompt: Roast.prompt_digest(false),
                                    shots: [ Digest::SHA256.file(@shot).hexdigest ] })
    assert_equal legacy, Roast.request_key(**base)
    assert_equal legacy, Roast.request_key(**base, effort: "medium")
    refute_equal legacy, Roast.request_key(**base, effort: "high")
  end

  def test_second_round_sends_history_and_numbers_itself
    run_cli
    File.write(File.join(@roast, "round-1.response.json"), JSON.generate("accepted" => [ "home: One primary button" ]))
    _, _, http = run_cli(cache: File.join(@dir, ".cache2"))
    sent = JSON.parse(http.requests.first.body)["input"].last["content"][0]["text"]
    assert_includes sent, "Round 2."
    assert_includes sent, "No clear action"
    assert_includes sent, "One primary button"
    assert File.file?(File.join(@roast, "round-2.json"))
  end

  def test_rerun_of_same_inputs_is_cached_free_and_keyless
    run_cli("--round", "1", "--history", File.join(@dir, "none"))
    unenroll!("openai")
    @out.truncate(0)
    @out.rewind
    code, text, http = with_enrolled { run_cli("--round", "1", "--history", File.join(@dir, "none")) }
    assert_equal 0, code
    assert_empty http.requests
    assert_includes text, "$0.00"
    assert_empty enroll_lines(text)
  end

  def test_ceiling_refuses_before_any_call
    code, text, http = run_cli("--max-usd", "0.0001")
    assert_equal 1, code
    assert_includes text, "ceiling"
    assert_empty http.requests
  end

  def test_estimate_only_makes_no_call
    code, text, http = run_cli("--estimate-only")
    assert_equal 0, code
    assert_includes text, "roast estimate:"
    assert_empty http.requests
  end

  def test_unenrolled_uncached_roast_exits_4_with_one_enroll_line
    unenroll!("openai")
    code, text, http = with_enrolled { run_cli }
    assert_equal 4, code
    assert_one_enroll_line(text, "openai")
    assert_empty http.requests
  end

  class RaisingHttp
    def initialize(error) = @error = error
    def request(_req) = raise(@error)
  end

  def test_transport_failures_become_request_errors
    [ Net::ReadTimeout.new, Net::OpenTimeout.new, Errno::ECONNRESET.new, EOFError.new, SocketError.new("dns"),
      OpenSSL::SSL::SSLError.new("tls") ].each do |error|
      raised = assert_raises(Roast::RequestError) { Roast.post({ url: Roast::RESPONSES_URL, body: {} }, RaisingHttp.new(error)) }
      assert_includes raised.message, error.class.name
    end
  end

  def test_http_error_reports_status_only
    code, text, = run_cli(http: RoastHttp.new(CRITIC, "500"))
    assert_equal 1, code
    assert_includes text, "HTTP 500"
    refute_includes text, "sk-test-secret"
  end

  def test_malformed_critic_is_rejected_and_not_logged
    code, text, = run_cli(http: RoastHttp.new(CRITIC.merge("score" => 11)))
    assert_equal 1, code
    assert_includes text, "score must be 0 to 10"
    refute File.exist?(File.join(@roast, "round-1.json"))
  end

  def test_usage_errors_exit_two
    assert_equal 2, Roast::Cli.run([ "--shot", @shot ], out: @out)
    assert_equal 2, Roast::Cli.run([ "--brief", @brief ], out: @out)
    bad = write_fixture(@dir, "x.gif")
    assert_equal 2, Roast::Cli.run([ "--brief", @brief, "--shot", bad ], out: @out)
  end

  def hist(round, score, priorities)
    issues = priorities.map { |p| { "priority" => p, "screen" => "s", "problem" => "p", "fix" => "f" } }
    { round: round, critic: { "score" => score, "issues" => issues }, response: nil }
  end

  def test_decide_defaults_cap_is_twelve_and_no_target_constant
    assert_equal 12, Roast::DEFAULT_CAP
    refute Roast.const_defined?(:DEFAULT_TARGET)
    assert_equal Roast::DEFAULT_CAP, DesignConfig::DEFAULT_ROAST["rounds"]
  end

  # The stop rule reads findings only; the score never enters a condition.
  def test_p0_below_cap_continues_even_with_a_score_of_ten
    d = Roast.decide([ hist(1, 10, [ "P0" ]) ])
    refute d[:stop]
    refute d[:blocking]
    assert_equal "open P0 1, P1 0", d[:reason]
    assert_equal 10, d[:score_advisory]
  end

  def test_a_p1_alone_below_the_cap_continues
    d = Roast.decide([ hist(1, 9, [ "P1", "P2" ]) ])
    refute d[:stop]
    assert_equal 1, d[:p1_open]
    assert_equal 1, d[:p2_count]
  end

  def test_no_open_p0_or_p1_stops_and_passes_with_a_score_of_three
    d = Roast.decide([ hist(1, 3, [ "P2", "P2" ]) ])
    assert d[:stop]
    refute d[:blocking]
    assert_equal "no open P0/P1", d[:reason]
    assert_equal 2, d[:p2_count]
    assert_empty d[:followups]
  end

  def test_p0_at_the_cap_stops_blocking_without_pending_p1
    d = Roast.decide([ hist(Roast::DEFAULT_CAP, 9, [ "P0", "P1" ]) ])
    assert d[:stop]
    assert d[:blocking]
    refute d[:pending_p1]
    assert_equal "round cap #{Roast::DEFAULT_CAP} reached; open P0 blocks", d[:reason]
    assert_empty d[:followups]
  end

  def test_p1_only_at_the_cap_stops_pending_with_followups
    d = Roast.decide([ hist(Roast::DEFAULT_CAP, 7, [ "P1", "P2" ]) ])
    assert d[:stop]
    assert d[:blocking]
    assert d[:pending_p1]
    assert_equal "round cap #{Roast::DEFAULT_CAP} reached; open P1 needs the local follow-up pass", d[:reason]
    assert_equal 1, d[:followups].size
    assert_equal "P1", d[:followups].first["priority"]
    assert_equal "pending", d[:followups].first["outcome"]
  end

  def test_settled_followups_stop_without_blocking_and_an_unresolved_one_still_blocks
    entry = hist(Roast::DEFAULT_CAP, 7, [ "P1", "P1" ])
    ids = Roast.decide([ entry ])[:followups].map { |f| f["id"] }
    entry[:response] = { "responses" => [], "followups" => [ { "id" => ids[0], "outcome" => "mitigated" },
                                                             { "id" => ids[1], "outcome" => "escalated" } ] }
    d = Roast.decide([ entry ])
    assert d[:stop]
    refute d[:blocking]
    refute d[:pending_p1]
    assert_equal %w[mitigated escalated], d[:followups].map { |f| f["outcome"] }

    entry[:response]["followups"][1]["outcome"] = "unresolved"
    d = Roast.decide([ entry ])
    assert d[:blocking]
    assert d[:pending_p1]
  end

  def test_decide_with_no_rounds_continues
    refute Roast.decide([])[:stop]
  end

  def test_rebutted_p0_and_p1_do_not_count_as_open
    entry = hist(1, 4, [ "P0", "P1", "P1" ])
    entry[:response] = { "responses" => [ { "id" => "R1-P0-1", "verdict" => "rebut" }, { "id" => "R1-P1-2", "verdict" => "rebut" } ] }
    d = Roast.decide([ entry ])
    assert_equal 0, d[:p0_open]
    assert_equal 1, d[:p1_open]
    assert_equal [ "R1-P1-1" ], Roast.open_blockers(entry).map { |i| i["id"] }
  end

  def test_a_missing_response_file_rebuts_nothing
    assert_equal 2, Roast.open_blockers(hist(1, 9, [ "P0", "P1", "P2" ])).size
  end

  def test_issue_severity_falls_back_from_priority_to_severity
    entry = { round: 1, critic: { "score" => 5, "issues" => [ { "severity" => "P1", "where" => "s", "problem" => "p", "fix" => "f" } ] }, response: nil }
    assert_equal 1, Roast.open_blockers(entry).size
  end

  def test_an_issue_with_neither_field_is_a_p2_with_a_warning_and_never_a_blocker
    entry = { round: 1, critic: { "score" => 5, "issues" => [ { "where" => "s", "problem" => "p", "fix" => "f" } ] }, response: nil }
    _, err = capture_io { assert_empty Roast.open_blockers(entry) }
    assert_empty err
    _, err = capture_io { assert_equal 1, Roast.standing_p2s(entry).size }
    assert_includes err, "has no priority or severity"
  end

  def test_no_progress_fires_at_round_three_on_a_flat_count
    flat = [ hist(1, 5, %w[P1 P1]), hist(2, 5, %w[P1 P1]), hist(3, 5, %w[P1 P1]) ]
    d = Roast.decide(flat)
    assert d[:stop]
    assert d[:pending_p1]
    assert_equal "no progress: open P0/P1 2, 2, 2 over rounds 1-3; open P1 needs the local follow-up pass", d[:reason]
  end

  def test_a_dropping_count_is_progress
    refute Roast.decide([ hist(1, 5, %w[P1 P1 P1]), hist(2, 5, %w[P1 P1]), hist(3, 5, %w[P1 P1]) ])[:stop]
    refute Roast.no_progress?([ hist(1, 5, %w[P1 P1]), hist(2, 5, %w[P1 P1]) ])
  end

  def test_no_progress_with_an_open_p0_blocks
    d = Roast.decide([ hist(1, 5, %w[P0]), hist(2, 5, %w[P0]), hist(3, 5, %w[P0]) ])
    assert d[:stop]
    assert d[:blocking]
    refute d[:pending_p1]
  end

  # -- evidence bar ------------------------------------------------------------

  POLICY = "Every merge waits for a green CI run."
  SOURCE = "def gate\n  return false if head_moved?\n  true\nend\n"
  FILES = { "PRINCIPLES.md" => "# Rules\n#{POLICY}\n", "scripts/gate.rb" => SOURCE }.freeze
  READER = ->(path) { FILES[path] }

  def ev_round(round, priority, evidence, response: nil)
    issue = { "priority" => priority, "where" => "scripts/gate.rb:2", "problem" => "p", "fix" => "f", "evidence" => evidence }
    { round: round, critic: { "score" => 4, "issues" => [ issue ] }, response: response, checkable: true }
  end

  def test_an_unsupported_p1_does_not_block_and_becomes_an_advisory_followup
    d = Roast.decide([ ev_round(1, "P1", NO_EVIDENCE) ], reader: READER)
    assert_equal [ true, "no open P0/P1", false, 0 ], d.values_at(:stop, :reason, :blocking, :p1_open)
    advisory = d[:advisory].first
    assert_equal [ "P1", true, "pending" ], advisory.values_at("priority", "advisory", "outcome")
    assert_match(/\Ar1-i0-\h{8}\z/, advisory["id"])
  end

  def test_a_p1_whose_cited_test_reproduced_blocks
    evidence = { "kind" => "test", "quote" => "test_gate_refuses_a_moved_head fails on the base", "ref" => "test_gate_refuses_a_moved_head" }
    response = { "responses" => [ { "id" => "R1-P1-1", "verdict" => "accept", "change" => "c", "reproduced" => true } ] }
    d = Roast.decide([ ev_round(1, "P1", evidence, response: response) ], reader: READER)
    assert_equal [ false, "open P0 0, P1 1", [] ], d.values_at(:stop, :reason, :advisory)
  end

  def test_a_test_citation_the_author_never_reproduced_is_advisory
    evidence = { "kind" => "test", "quote" => "fails on the base", "ref" => "test_gate_refuses_a_moved_head" }
    d = Roast.decide([ ev_round(1, "P1", evidence) ], reader: READER)
    assert_equal [ true, 0, 1 ], [ d[:stop], d[:p1_open], d[:advisory].size ]
  end

  def test_a_policy_quote_found_in_the_cited_file_blocks
    d = Roast.decide([ ev_round(1, "P1", { "kind" => "policy", "quote" => POLICY, "ref" => "PRINCIPLES.md:2" }) ], reader: READER)
    assert_equal [ false, 1 ], d.values_at(:stop, :p1_open)
  end

  def test_a_policy_quote_not_in_the_cited_file_is_downgraded
    evidence = { "kind" => "policy", "quote" => "Every merge waits for two approvals.", "ref" => "PRINCIPLES.md:2" }
    d = Roast.decide([ ev_round(1, "P1", evidence) ], reader: READER)
    assert_equal [ true, 0, [ "P1" ] ], [ d[:stop], d[:p1_open], d[:advisory].map { |a| a["priority"] } ]
  end

  def test_a_policy_quote_citing_a_missing_file_is_downgraded
    d = Roast.decide([ ev_round(1, "P1", { "kind" => "policy", "quote" => POLICY, "ref" => "NOPE.md" }) ], reader: READER)
    assert_equal [ true, 0 ], d.values_at(:stop, :p1_open)
  end

  def test_an_invariant_quoted_at_its_cited_line_blocks
    evidence = { "kind" => "invariant", "quote" => "return false if head_moved?", "ref" => "scripts/gate.rb:2" }
    d = Roast.decide([ ev_round(1, "P0", evidence) ], reader: READER)
    assert_equal [ false, 1 ], d.values_at(:stop, :p0_open)
  end

  def test_an_invariant_whose_quoted_location_does_not_exist_is_downgraded
    [ "scripts/gate.rb:9", "scripts/gate.rb:1", "scripts/gate.rb", "scripts/missing.rb:2", nil ].each do |ref|
      evidence = { "kind" => "invariant", "quote" => "return false if head_moved?", "ref" => ref }
      d = Roast.decide([ ev_round(1, "P0", evidence) ], reader: READER)
      assert_equal [ true, 0, [ "P0" ] ], [ d[:stop], d[:p0_open], d[:advisory].map { |a| a["priority"] } ], ref.inspect
    end
  end

  def test_an_empty_quote_is_advisory_whatever_its_kind
    %w[policy invariant test].each do |kind|
      d = Roast.decide([ ev_round(1, "P1", { "kind" => kind, "quote" => " ", "ref" => "PRINCIPLES.md:2" }) ], reader: READER)
      assert_equal 0, d[:p1_open], kind
    end
  end

  def test_a_round_logged_before_the_evidence_field_is_advisory_under_the_bar
    d = Roast.decide([ hist(1, 5, %w[P0]).merge(checkable: true) ], reader: READER)
    assert_equal [ true, 0, [ "P0" ] ], [ d[:stop], d[:p0_open], d[:advisory].map { |a| a["priority"] } ]
  end

  def test_a_verified_p0_still_blocks_at_the_cap_after_three_rounds
    evidence = { "kind" => "invariant", "quote" => "return false if head_moved?", "ref" => "scripts/gate.rb:2" }
    history = (1..3).map { |r| ev_round(r, "P0", evidence) }
    d = Roast.decide(history, cap: 3, reader: READER)
    assert_equal [ true, true, "round cap 3 reached; open P0 blocks" ], d.values_at(:stop, :blocking, :reason)
  end

  def test_an_unsupported_p1_at_the_cap_leaves_no_pending_p1_followup
    d = Roast.decide([ ev_round(1, "P1", NO_EVIDENCE) ], cap: 1, reader: READER)
    assert_equal [ true, false, [], nil ], d.values_at(:stop, :blocking, :followups, :pending_p1)
  end

  def test_the_evidence_reader_reads_the_working_tree_and_nothing_outside_it
    File.write(File.join(@dir, "inside.md"), "here\n")
    reader = Roast.evidence_reader(@dir)
    assert_equal "here\n", reader.call("inside.md")
    assert_nil reader.call("../#{File.basename(@dir)}-outside.md")
    assert_nil reader.call("missing.md")
    assert_nil reader.call("")
    assert_nil reader.call(nil)
  end

  def test_the_evidence_reader_reads_a_file_at_the_reviewed_ref
    repo = File.join(@dir, "repo")
    FileUtils.mkdir_p(repo)
    system("git", "-C", repo, "init", "-q", exception: true)
    File.write(File.join(repo, "POLICY.md"), "old line\n")
    system("git", "-C", repo, "add", ".", exception: true)
    system("git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "base", exception: true)
    File.write(File.join(repo, "POLICY.md"), "new line\n")
    reader = Roast.evidence_reader(repo, ref: "HEAD")
    assert_equal "old line\n", reader.call("POLICY.md")
    assert_nil reader.call("missing.md")
  end

  def committed_repo
    repo = File.join(@dir, "repo")
    FileUtils.mkdir_p(repo)
    system("git", "-C", repo, "init", "-q", exception: true)
    File.write(File.join(repo, "POLICY.md"), "line\n")
    system("git", "-C", repo, "add", ".", exception: true)
    system("git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "base", exception: true)
    repo
  end

  def test_decide_refuses_a_dash_leading_ref_instead_of_passing_it_to_git_as_an_option
    repo = committed_repo
    err = assert_raises(Roast::UsageError) { Roast.evidence_reader(repo, ref: "--output=/tmp/x") }
    assert_includes err.message, "does not resolve to a commit"
  end

  def test_decide_cli_refuses_an_unresolvable_ref_instead_of_reading_nothing
    repo = committed_repo
    FileUtils.mkdir_p(@roast)
    Roast.write_round(@roast, 1, CRITIC)
    out = StringIO.new
    assert_equal 2, Roast::Cli.run([ "decide", "--repo", repo, "--out-dir", @roast, "--ref", "no-such-branch" ], out: out)
    assert_includes out.string, "error: decide --ref \"no-such-branch\" does not resolve to a commit"
  end

  def test_escaping_paths_read_as_nil_with_a_ref_and_without
    repo = committed_repo
    File.write(File.join(@dir, "outside.md"), "secret\n")
    [ Roast.evidence_reader(repo), Roast.evidence_reader(repo, ref: "HEAD") ].each do |reader|
      [ "../outside.md", File.join(@dir, "outside.md"), ":POLICY.md", "-POLICY.md", "a/../POLICY.md", "" ].each do |path|
        assert_nil reader.call(path), path
      end
      assert_equal "line\n", reader.call("POLICY.md")
    end
  end

  def test_an_invariant_whose_first_line_matches_but_whose_quote_is_elsewhere_is_advisory
    files = { "a.rb" => "def a\n  x\nend\ndef b\n  y\nend\n" }
    evidence = { "kind" => "invariant", "quote" => "end\ndef b", "ref" => "a.rb:6" }
    d = Roast.decide([ ev_round(1, "P0", evidence) ], reader: ->(p) { files[p] })
    assert_equal [ 0, [ "P0" ] ], [ d[:p0_open], d[:advisory].map { |a| a["priority"] } ]
  end

  def test_a_multi_line_invariant_starting_at_the_cited_line_verifies
    files = { "a.rb" => "def a\n  x\nend\ndef b\n  y\nend\n" }
    evidence = { "kind" => "invariant", "quote" => "\ndef b\n  y\nend\n\n", "ref" => "a.rb:4" }
    d = Roast.decide([ ev_round(1, "P0", evidence) ], reader: ->(p) { files[p] })
    assert_equal 1, d[:p0_open]
  end

  TEST_EVIDENCE = { "kind" => "test", "quote" => "fails on the base", "ref" => "test_gate" }.freeze

  def test_a_reproduced_flag_on_another_issues_row_does_not_verify
    response = { "responses" => [ { "id" => "R1-P1-2", "verdict" => "accept", "change" => "c", "reproduced" => true } ] }
    d = Roast.decide([ ev_round(1, "P1", TEST_EVIDENCE, response: response) ], reader: READER)
    assert_equal [ 0, 1 ], [ d[:p1_open], d[:advisory].size ]
  end

  def test_an_id_less_reproduced_row_does_not_verify
    response = { "responses" => [ { "verdict" => "accept", "change" => "c", "reproduced" => true } ] }
    d = Roast.decide([ ev_round(1, "P1", TEST_EVIDENCE, response: response) ], reader: READER)
    assert_equal [ 0, 1 ], [ d[:p1_open], d[:advisory].size ]
  end

  # -- which rounds the bar covers ----------------------------------------------

  def unverified(priority) = CRITIC.merge("issues" => [ CRITIC["issues"][0].merge("priority" => priority, "evidence" => NO_EVIDENCE) ])

  def text_round(text, critic)
    args = [ "--brief", @brief, "--text", text, "--repo", @dir, "--cache", @cache, "--out-dir", @roast, "--audience", "a", "--purpose", "p", "--kind", "code" ]
    assert_equal 0, Roast::Cli.run(args, out: @out, http: RoastHttp.new(critic)), @out.string
  end

  def decide_line
    out = StringIO.new
    Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast ], out: out)
    out.string.lines.first.chomp
  end

  def repo_text
    path = File.join(@dir, "change.diff")
    File.write(path, "+ x = 1\n")
    path
  end

  def test_a_screenshot_round_with_an_unverified_p1_still_blocks_through_decide
    code, = run_cli(http: RoastHttp.new(unverified("P1")))
    assert_equal 0, code
    assert_equal "roast decision: continue: open P0 0, P1 1", decide_line
  end

  def test_a_plan_document_outside_the_repo_with_an_unverified_p0_still_blocks
    Dir.mktmpdir do |elsewhere|
      plan = File.join(elsewhere, "plan.md")
      File.write(plan, "# Plan\n")
      text_round(plan, unverified("P0"))
    end
    assert_equal "roast decision: continue: open P0 1, P1 0", decide_line
  end

  def test_a_repo_text_round_with_an_unverified_p1_is_advisory
    text_round(repo_text, unverified("P1"))
    assert_equal "roast decision: stop: no open P0/P1", decide_line
  end

  def test_a_repo_text_round_with_a_verified_p1_blocks
    text_round(repo_text, CRITIC)
    assert_equal "roast decision: continue: open P0 0, P1 1", decide_line
  end

  def test_a_mixed_history_is_judged_round_by_round
    image = ev_round(1, "P1", NO_EVIDENCE).merge(checkable: false)
    code = ev_round(2, "P1", NO_EVIDENCE)
    assert_equal [ 1, 0 ], [ image, code ].map { |h| Roast.blocking_count(h, READER) }
    assert_equal 0, Roast.decide([ image, code ], reader: READER)[:p1_open]
    assert_equal 1, Roast.decide([ code, image.merge(round: 3) ], reader: READER)[:p1_open]
  end

  def checked_round(round, verified)
    policy = { "kind" => "policy", "quote" => POLICY, "ref" => "PRINCIPLES.md" }
    issues = Array.new(3) do |i|
      { "priority" => "P1", "where" => "w#{i}", "problem" => "p#{i}", "fix" => "f", "evidence" => i < verified ? policy : NO_EVIDENCE }
    end
    { round: round, critic: { "score" => 4, "issues" => issues }, response: nil, checkable: true }
  end

  def test_repo_text_rounds_whose_verified_count_drops_are_not_a_stall
    history = [ checked_round(1, 3), checked_round(2, 2), checked_round(3, 1) ]
    refute Roast.stalled?(history, reader: READER)
    assert_equal "open P0 0, P1 1", Roast.decide(history, reader: READER)[:reason]
  end

  def system_text(http) = JSON.parse(http.requests.first.body)["input"][0]["content"]

  def test_a_screenshot_round_is_not_told_to_downgrade_findings_without_evidence
    code, _, http = run_cli(http: RoastHttp.new(unverified("P1")))
    assert_equal 0, code
    refute_includes system_text(http), "a finding blocks only with evidence"
    assert_includes system_text(http), "It never changes the priority."
  end

  def test_a_repo_text_round_is_told_the_evidence_bar
    http = RoastHttp.new(CRITIC)
    args = [ "--brief", @brief, "--text", repo_text, "--repo", @dir, "--cache", @cache, "--out-dir", @roast, "--audience", "a", "--purpose", "p", "--kind", "code" ]
    assert_equal 0, Roast::Cli.run(args, out: @out, http: http), @out.string
    assert_includes system_text(http), "a finding blocks only with evidence"
    assert_includes system_text(http), "scripts/fail_before_fix.rb"
  end

  def test_a_checkable_and_a_plain_round_never_share_a_cache_key
    inputs = { brief: "b", shots: [], texts: [ repo_text ], history: [], round: 1, model: "gpt-6.1-sol" }
    refute_equal Roast.request_key(**inputs, evidence_checkable: true), Roast.request_key(**inputs, evidence_checkable: false)
  end

  # Three repo-text rounds, three P1s each, every citation quoting a line the
  # current DESIGN.md no longer has except one in the newest round.
  def write_moved_rounds(recorded)
    FileUtils.mkdir_p(@roast)
    stale = { "kind" => "policy", "quote" => "A line the fixes rewrote.", "ref" => "DESIGN.md" }
    live = { "kind" => "policy", "quote" => POLICY_LINE, "ref" => "DESIGN.md" }
    1.upto(3) do |r|
      issues = Array.new(3) { |i| { "priority" => "P1", "where" => "w#{i}", "problem" => "p#{r}#{i}", "fix" => "f", "evidence" => r == 3 && i.zero? ? live : stale } }
      Roast.write_round(@roast, r, CRITIC.merge("issues" => issues))
      Roast.write_inputs(@roast, r, [ File.join(@dir, "DESIGN.md") ], evidence_checkable: true)
      Roast.record_verified(@roast, r, recorded[r - 1], "abc123") if recorded[r - 1]
    end
  end

  def test_recorded_verified_counts_three_two_one_are_not_a_stall_when_old_citations_moved
    write_moved_rounds([ 3, 2, nil ])
    assert_equal "roast decision: continue: open P0 0, P1 1", decide_line
    refute File.exist?(Roast.handoff_path(@roast))
    assert_equal [ 3, 2, 1 ], (1..3).map { |r| Roast.inputs_record(@roast, r)["verified_blockers"] }
    assert_equal "working tree", Roast.inputs_record(@roast, 3)["verified_at"]
  end

  def test_past_rounds_with_no_recorded_count_fall_back_to_their_raw_count
    write_moved_rounds([ nil, nil, nil ])
    assert_equal "roast decision: continue: open P0 0, P1 1", decide_line
    refute File.exist?(Roast.handoff_path(@roast))
  end

  def test_image_rounds_flat_at_three_are_a_stall_even_with_a_reader
    assert Roast.stalled?(counts_history(3, 3, 3), reader: READER)
  end

  def test_decide_cli_records_advisory_followups_in_the_round_response
    FileUtils.mkdir_p(@roast)
    critic = CRITIC.merge("issues" => [ CRITIC["issues"][0].merge("evidence" => NO_EVIDENCE) ])
    Roast.write_round(@roast, 1, critic)
    Roast.write_inputs(@roast, 1, [ File.join(@dir, "DESIGN.md") ], evidence_checkable: true)
    out = StringIO.new
    assert_equal 0, Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast ], out: out)
    assert_includes out.string, "roast decision: stop: no open P0/P1"
    stored = RoastFollowups.followups(File.join(@roast, "round-1.response.json"))
    assert_equal [ [ "P1", true, "No clear action" ] ], stored.map { |f| f.values_at("priority", "advisory", "problem") }
    assert_match(/^advisory \(no verified evidence\): r1-i0-\h{8} P1$/, out.string)
  end

  def test_a_critic_answer_without_evidence_fails_the_round_instead_of_passing
    critic = CRITIC.merge("issues" => [ CRITIC["issues"][0].except("evidence") ])
    code, text, = run_cli(http: RoastHttp.new(critic))
    assert_equal 1, code
    assert_includes text, "roast issue evidence is missing or invalid"
    refute File.exist?(File.join(@roast, "round-1.json"))
  end

  def test_a_critic_answer_with_an_unknown_evidence_kind_fails_the_round
    bad = [ { "kind" => "vibes", "quote" => "q", "ref" => nil }, { "kind" => "none", "quote" => nil, "ref" => nil },
            { "kind" => "none", "quote" => "", "ref" => 3 }, { "kind" => "none", "quote" => "" }, "none" ]
    bad.each do |evidence|
      critic = CRITIC.merge("issues" => [ CRITIC["issues"][0].merge("evidence" => evidence) ])
      assert_raises(Roast::RequestError, evidence.inspect) { Roast.validate_critic!(critic) }
    end
  end

  def test_issue_evidence_is_a_required_strict_object_and_the_prompt_states_the_bar
    item = Roast::SCHEMA.dig(:properties, :issues, :items)
    assert_includes item[:required], "evidence"
    evidence = item[:properties][:evidence]
    assert_equal [ %w[kind quote ref], %w[test invariant policy none], %w[string null] ],
                 [ evidence[:required], evidence.dig(:properties, :kind, :enum), evidence.dig(:properties, :ref, :type) ]
    assert_includes RoastVideo::SCHEMA.dig("properties", "issues", "items", "required"), "evidence"
    assert_includes Roast::CODE_PROMPT, "scripts/fail_before_fix.rb"
    assert_includes Roast::CODE_PROMPT, "An unverifiable claim is a P2 advisory, never a reason to cap the score."
  end

  def test_a_round_cached_before_the_evidence_prompt_is_not_replayed
    inputs = { brief: "b", shots: [ @shot ], history: [], round: 1, model: "gpt-6.1-sol" }
    old_key = WalkthroughCache.key({ model: "gpt-6.1-sol", brief: "b", round: 1, history: [], shots: [ Digest::SHA256.file(@shot).hexdigest ] })
    refute_equal old_key, Roast.request_key(**inputs)
    assert_equal Digest::SHA256.hexdigest(Roast::SYSTEM_PROMPT)[0, 16], Roast.prompt_digest(false)
  end

  def counts_history(*counts) = counts.each_with_index.map { |n, i| hist(i + 1, 5, [ "P1" ] * n) }

  def test_two_flat_rounds_stall
    assert Roast.stalled?(counts_history(2, 2, 2))
    refute Roast.stalled?(counts_history(2, 2))
  end

  def test_a_drop_resets_the_stall_window
    refute Roast.stalled?(counts_history(3, 3, 2))
    refute Roast.stalled?(counts_history(3, 3, 2, 2))
    assert Roast.stalled?(counts_history(3, 3, 2, 2, 2))
  end

  def test_a_rise_counts_as_no_drop
    assert Roast.stalled?(counts_history(2, 3, 3))
    assert Roast.stalled?(counts_history(1, 1, 2))
  end

  def test_no_open_findings_is_never_a_stall
    refute Roast.stalled?(counts_history(0, 0, 0))
  end

  def write_flat_rounds(n)
    FileUtils.mkdir_p(@roast)
    1.upto(n) do |r|
      Roast.write_round(@roast, r, CRITIC)
      Roast.write_inputs(@roast, r, [ @shot ])
    end
  end

  def test_decide_first_names_the_real_artifact_in_the_handoff
    FileUtils.mkdir_p(@roast)
    1.upto(3) do |r|
      @out = StringIO.new
      code, = run_cli("--round", r.to_s, http: RoastHttp.new)
      assert_equal 0, code, @out.string
      assert_equal 0, Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast ], out: StringIO.new)
    end
    assert_equal [ @shot ], JSON.parse(File.read(Roast.handoff_path(@roast)))["artifact"]
  end

  # Counts calls into a paid path's own CLI while the stall guard decides.
  def dispatched(mod)
    calls = 0
    original = mod::Cli.method(:run)
    mod::Cli.define_singleton_method(:run) { |*, **| (calls += 1) && 0 }
    yield
    calls
  ensure
    mod::Cli.define_singleton_method(:run, original) if original
  end

  def test_video_refuses_after_a_stall_with_no_paid_call
    write_flat_rounds(3)
    Roast.write_handoff(Roast.load_history(@roast), dir: @roast)
    http = RoastHttp.new
    out = StringIO.new
    code = nil
    calls = dispatched(RoastVideo) { code = Roast::Cli.run([ "--video", File.join(@dir, "a.mp4"), "--brief", @brief, "--out-dir", @roast ], out: out, http: http) }
    assert_equal [ 1, 0, 0 ], [ code, calls, http.requests.size ]
    assert_includes out.string, "error: roast stalled; handoff at #{Roast.handoff_path(@roast)}"
  end

  def test_audio_refuses_after_a_stall_with_no_paid_call
    write_flat_rounds(3)
    Roast.write_handoff(Roast.load_history(@roast), dir: @roast)
    http = RoastHttp.new
    [ [ "--audio", File.join(@dir, "a.mp3"), "--brief", @brief, "--out-dir=#{@roast}" ], [ "--audio-regen", @roast, "--approve", "c1" ] ].each do |argv|
      code = nil
      calls = dispatched(RoastAudio) { code = Roast::Cli.run(argv, out: StringIO.new, http: http) }
      assert_equal [ 1, 0 ], [ code, calls ], argv.first
    end
    assert_empty http.requests
  end

  def write_flat_video_rounds(n)
    FileUtils.mkdir_p(@roast)
    1.upto(n) { |r| RoastVideo.write_round(@roast, r, CRITIC) }
  end

  def test_a_video_only_stall_can_be_resumed
    write_flat_video_rounds(3)
    out = StringIO.new
    assert_equal 0, Roast::Cli.run([ "resume", "--out-dir", @roast, "--reason", "new cut" ], out: out), out.string
    assert_includes out.string, "roast resumed at round 3"
  end

  def test_audio_regen_is_guarded_on_its_own_batch_dir
    write_flat_rounds(3)
    Roast.write_handoff(Roast.load_history(@roast), dir: @roast)
    code = nil
    calls = dispatched(RoastAudio) { code = Roast::Cli.run([ "--audio-regen", @roast, "--approve", "c1" ], out: StringIO.new) }
    assert_equal [ 1, 0 ], [ code, calls ]
  end

  def test_a_video_only_stall_blocks_stills_and_audio_on_the_same_dir
    write_flat_video_rounds(3)
    http = RoastHttp.new
    code, text, = run_cli(http: http)
    assert_equal 1, code, text
    assert_empty http.requests
    code = nil
    calls = dispatched(RoastAudio) { code = Roast::Cli.run([ "--audio", "a.mp3", "--brief", @brief, "--out-dir", @roast ], out: StringIO.new) }
    assert_equal [ 1, 0 ], [ code, calls ]
  end

  def test_video_runs_after_a_human_resume
    write_flat_rounds(3)
    Roast.write_handoff(Roast.load_history(@roast), dir: @roast)
    Roast.resume!(@roast, reason: "new brief")
    calls = dispatched(RoastVideo) { Roast::Cli.run([ "--video", "a.mp4", "--brief", @brief, "--out-dir", @roast ], out: StringIO.new) }
    assert_equal 1, calls
  end

  def test_decide_on_a_stall_prints_and_records_the_handoff
    write_flat_rounds(3)
    out = StringIO.new
    assert_equal 0, Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast ], out: out)
    assert_includes out.string, "roast handoff: stalled at round 3 (open P0/P1 1, 1, 1); no further paid round"
    assert_includes out.string, "handoff: Launch a background adversarial review agent (run_in_background, no paid calls)"
    assert_includes out.string, "open: R3-P1-1 P1 No clear action"
    handoff = JSON.parse(File.read(Roast.handoff_path(@roast)))
    assert_equal 3, handoff["stalled_at_round"]
    assert_equal [ "R3-P1-1" ], handoff["open_findings"].map { |f| f["id"] }
  end

  def test_decide_before_a_stall_writes_no_handoff
    write_flat_rounds(2)
    out = StringIO.new
    Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast ], out: out)
    refute_includes out.string, "roast handoff"
    refute File.exist?(Roast.handoff_path(@roast))
  end

  def test_no_paid_round_runs_after_a_stall
    write_flat_rounds(3)
    http = RoastHttp.new
    code, text, = run_cli(http: http)
    assert_equal 1, code
    assert_empty http.requests
    refute File.exist?(File.join(@roast, "round-4.json"))
    assert_includes text, "roast handoff: stalled at round 3"
    assert_includes text, "error: roast stalled; handoff at #{Roast.handoff_path(@roast)}"
    assert_equal [ @shot ], JSON.parse(File.read(Roast.handoff_path(@roast)))["artifact"]
  end

  def test_deleting_the_handoff_alone_does_not_resume
    write_flat_rounds(3)
    Roast.write_handoff(Roast.load_history(@roast), dir: @roast)
    File.delete(Roast.handoff_path(@roast))
    code, = run_cli(http: RoastHttp.new)
    assert_equal 1, code
  end

  def test_a_human_resume_sticks_until_a_new_stall
    write_flat_rounds(3)
    Roast.write_handoff(Roast.load_history(@roast), dir: @roast)
    out = StringIO.new
    assert_equal 0, Roast::Cli.run([ "resume", "--out-dir", @roast, "--reason", "fixed the brief" ], out: out)
    assert_includes out.string, "roast resumed at round 3"
    refute File.exist?(Roast.handoff_path(@roast))
    assert File.exist?(File.join(@roast, "round-3.json"))
    http = RoastHttp.new
    code, = run_cli(http: http)
    assert_equal 0, code
    assert_equal 1, http.requests.size
    decided = StringIO.new
    Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast ], out: decided)
    refute_includes decided.string, "roast handoff"
    @out = StringIO.new
    code, = run_cli(http: RoastHttp.new)
    assert_equal 0, code
    @out = StringIO.new
    code, text, = run_cli(http: RoastHttp.new)
    assert_equal 1, code
    assert_includes text, "roast handoff: stalled at round 5"
  end

  def test_resume_needs_a_reason
    write_flat_rounds(3)
    assert_equal 2, Roast::Cli.run([ "resume", "--out-dir", @roast ], out: StringIO.new)
  end

  def test_a_recorded_handoff_blocks_rounds_with_no_automatic_resume
    write_flat_rounds(3)
    Roast.write_handoff(Roast.load_history(@roast), dir: @roast)
    Roast.write_round(@roast, 4, CRITIC.merge("issues" => []))
    http = RoastHttp.new
    code, = run_cli(http: http)
    assert_equal 1, code
    assert_empty http.requests
  end

  def test_decide_cli_prints_and_upserts_followups_and_a_rerun_keeps_outcomes
    FileUtils.mkdir_p(@roast)
    Roast.write_round(@roast, 1, CRITIC.merge("score" => 8))
    out = StringIO.new
    cap_one = [ "decide", "--repo", @dir, "--out-dir", @roast, "--cap", "1" ]
    assert_equal 0, Roast::Cli.run(cap_one, out: out)
    assert_includes out.string, "roast decision: stop: round cap 1 reached; open P1 needs the local follow-up pass"
    assert_match(/^followups: r1-i0-/, out.string)
    assert_includes out.string, "p2: 1 logged to #{File.join(@roast, "p2-ledger.jsonl")}"
    path = File.join(@roast, "round-1.response.json")
    entry = RoastFollowups.followups(path).first
    assert_equal "pending", entry["outcome"]
    RoastFollowups.upsert(path, [ entry.merge("outcome" => "mitigated", "judge_verdict" => "resolved", "attempts" => 1) ])
    assert_equal 0, Roast::Cli.run(cap_one, out: StringIO.new)
    assert_equal [ "mitigated" ], RoastFollowups.followups(path).map { |f| f["outcome"] }
  end

  def test_decide_continue_prints_none_and_writes_no_ledger
    FileUtils.mkdir_p(@roast)
    Roast.write_round(@roast, 1, CRITIC)
    out = StringIO.new
    assert_equal 0, Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast ], out: out)
    assert_includes out.string, "roast decision: continue: open P0 0, P1 1"
    assert_includes out.string, "followups: none"
    refute File.exist?(File.join(@roast, "p2-ledger.jsonl"))
  end

  def test_decide_target_flag_warns_and_changes_nothing
    FileUtils.mkdir_p(@roast)
    Roast.write_round(@roast, 1, CRITIC)
    plain = StringIO.new
    Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast ], out: plain)
    out = StringIO.new
    _, err = capture_io { Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast, "--target", "1" ], out: out) }
    assert_includes err, "warning: --target is ignored; roast gates on open P0/P1 findings, the score is advisory"
    assert_equal plain.string, out.string
  end

  def test_the_p2_ledger_is_written_at_the_stop_upserted_by_id_and_skips_rebutted
    FileUtils.mkdir_p(@roast)
    critic = CRITIC.merge("issues" => [
      { "priority" => "P2", "screen" => "home", "problem" => "Tight leading", "fix" => "Raise line height" },
      { "priority" => "P2", "screen" => "home", "problem" => "Pale footer", "fix" => "Darken" }
    ])
    Roast.write_round(@roast, 1, critic)
    File.write(File.join(@roast, "round-1.response.json"), JSON.generate("responses" => [ { "id" => "R1-P2-2", "verdict" => "rebut" } ]))
    2.times { assert_equal 0, Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast ], out: StringIO.new) }
    lines = File.readlines(File.join(@roast, "p2-ledger.jsonl")).map { |l| JSON.parse(l) }
    assert_equal 1, lines.size
    line = lines.first
    assert_match(/\Ar1-i0-\h{8}\z/, line["id"])
    %w[schema id round severity kind where problem fix verdict source out_dir score_advisory recorded_at].each { |k| assert line.key?(k), k }
    assert_equal [ 1, "P2", "roast", 6 ], line.values_at("round", "severity", "source", "score_advisory")
    assert_equal "Tight leading", line["problem"]
    assert_equal @roast, line["out_dir"]
  end

  def test_decide_subcommand_reads_the_log
    run_cli
    out = StringIO.new
    assert_equal 0, Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast ], out: out)
    assert_includes out.string, "roast decision: continue: open P0 0, P1 1"
  end

  def test_round_markdown_labels_the_score_advisory_and_counts_p2s
    run_cli
    md = File.read(File.join(@roast, "round-1.md"))
    assert_includes md, "Score (advisory): 6/10"
    assert_includes md, "P2s: 1 (ledger)"
    refute_match(/^Score: /, md)
  end

  def write_change(roast)
    File.write(File.join(@dir, "CHANGE.md"), "---\n#{JSON.generate({ "change_config" => { "design" => { "roast" => roast } } })}\n---\n")
  end

  def test_change_md_sets_model_and_ceiling_and_flags_win
    write_change({ "model" => "m-cfg", "max_usd" => 0.0001 })
    code, out, = run_cli("--repo", @dir)
    assert_equal 1, code
    assert_includes out, "ceiling"
    code, _, http = run_cli("--repo", @dir, "--max-usd", "5", "--model", "m-flag")
    assert_equal 0, code
    assert_equal "m-flag", JSON.parse(http.requests.last.body)["model"]
  end

  def test_change_md_model_reaches_the_request
    write_change({ "model" => "m-cfg" })
    code, _, http = run_cli("--repo", @dir)
    assert_equal 0, code
    assert_equal "m-cfg", JSON.parse(http.requests.last.body)["model"]
  end

  def test_unset_keys_keep_script_defaults
    write_change({ "model" => "m-cfg" })
    out = StringIO.new
    assert_equal 0, Roast::Cli.run([ "settings", "--repo", @dir ], out: out)
    assert_includes out.string, "auto true, rounds #{Roast::DEFAULT_CAP}, max_usd 0.50, model m-cfg"
  end

  def test_config_alias_resolves_in_settings_and_request
    write_change({ "model" => "terra" })
    out = StringIO.new
    assert_equal 0, Roast::Cli.run([ "settings", "--repo", @dir ], out: out)
    assert_includes out.string, "model gpt-6.1-terra"
    _, text, http = run_cli("--repo", @dir)
    assert_equal "gpt-6.1-terra", JSON.parse(http.requests.last.body)["model"]
    assert_includes text, "to gpt-6.1-terra at medium effort"
  end

  def test_decide_reads_rounds_from_change_md_and_ignores_a_configured_target
    run_cli
    write_change({ "target" => 1, "rounds" => 1, "auto" => false })
    out = StringIO.new
    assert_equal 0, Roast::Cli.run([ "decide", "--repo", @dir, "--out-dir", @roast ], out: out)
    assert_includes out.string, "roast decision: stop: round cap 1 reached"
    out = StringIO.new
    Roast::Cli.run([ "settings", "--repo", @dir ], out: out)
    assert_includes out.string, "auto false, rounds 1"
    refute_includes out.string, "target"
  end

  # -- provider failures ------------------------------------------------------

  HeadResp = Struct.new(:code, :body, :headers) do
    def [](name) = (headers || {})[name]
  end

  # Answers each request with the next scripted response, then the critic.
  class ScriptedHttp
    attr_reader :requests

    def initialize(*responses)
      @responses = responses
      @requests = []
    end

    def request(req)
      @requests << req
      @responses.shift || HeadResp.new("200", JSON.generate("output" => [ { "type" => "message", "content" => [ { "type" => "output_text", "text" => JSON.generate(CRITIC) } ] } ]))
    end
  end

  def key_error_line(text)
    text.lines.map { |l| JSON.parse(l) rescue nil }.compact.find { |h| h.is_a?(Hash) && h.key?("cf_key_error") }
  end

  def with_sleeps
    sleeps = []
    CfProviderError.sleeper = ->(s) { sleeps << s }
    yield sleeps
  ensure
    CfProviderError.sleeper = ->(s) { sleep(s) }
  end

  def test_revoked_key_exits_4_with_reason_revoked
    code, text, http = run_cli(http: ScriptedHttp.new(HeadResp.new("401", %({"error":{"message":"Incorrect API key sk-test-secret"}}))))
    assert_equal 4, code
    assert_equal "revoked", enroll_lines(text).first.dig("cf_enroll", "reason")
    assert_equal 1, http.requests.size
    refute_includes text, "sk-test-secret"
  end

  def test_insufficient_quota_exits_1_and_is_never_retried
    with_sleeps do |sleeps|
      body = %({"error":{"code":"insufficient_quota","message":"You exceeded your current quota"}})
      code, text, http = run_cli(http: ScriptedHttp.new(HeadResp.new("429", body)))
      assert_equal 1, code
      assert_equal "quota_exhausted", key_error_line(text).dig("cf_key_error", "class")
      assert_equal 1, http.requests.size
      assert_empty sleeps
    end
  end

  def test_rate_limit_honours_retry_after_then_succeeds
    with_sleeps do |sleeps|
      http = ScriptedHttp.new(HeadResp.new("429", "{}", { "retry-after" => "7" }), HeadResp.new("429", "{}", { "retry-after" => "900" }))
      code, text, = run_cli(http: http)
      assert_equal 0, code, text
      assert_equal [ 7.0, 60 ], sleeps
      assert_equal 3, http.requests.size
    end
  end

  def test_rate_limit_after_three_attempts_exits_1
    with_sleeps do
      http = ScriptedHttp.new(*Array.new(3) { HeadResp.new("429", "{}") })
      code, text, = run_cli(http: http)
      assert_equal 1, code
      assert_equal "rate_limited", key_error_line(text).dig("cf_key_error", "class")
      assert_equal 3, http.requests.size
    end
  end

  def test_bad_request_carries_the_provider_message
    code, text, = run_cli(http: ScriptedHttp.new(HeadResp.new("400", %({"error":{"message":"Invalid image_url"}}))))
    assert_equal 1, code
    assert_includes text, "Invalid image_url"
    assert_equal "bad_request", key_error_line(text).dig("cf_key_error", "class")
  end

  def test_server_error_exits_1_with_next_step
    code, text, = run_cli(http: ScriptedHttp.new(HeadResp.new("503", "upstream down")))
    assert_equal 1, code
    line = key_error_line(text)
    assert_equal "server", line.dig("cf_key_error", "class")
    assert_includes line.dig("cf_key_error", "next_step"), "rerun later"
  end

  # -- image fit and truncated or refused answers -----------------------------

  def answer(text: nil, status: "completed", reason: nil, refusal: nil)
    content = refusal ? [ { "type" => "refusal", "refusal" => refusal } ] : [ { "type" => "output_text", "text" => text || JSON.generate(CRITIC) } ]
    body = { "status" => status, "output" => [ { "type" => "message", "content" => content } ] }
    body["incomplete_details"] = { "reason" => reason } if reason
    HeadResp.new("200", JSON.generate(body))
  end

  def truncated = answer(text: '{"score": 6, "summ', status: "incomplete", reason: "max_output_tokens")

  # A PNG whose header claims width x height; only the header is ever read.
  def big_png(name, width, height)
    File.join(@dir, name).tap do |path|
      File.binwrite(path, "\x89PNG\r\n\x1A\n".b + [ 13 ].pack("N") + "IHDR" + [ width, height ].pack("NN") + "\x08\x02\x00\x00\x00".b + name)
    end
  end

  # Stands in for docker: records argv and writes the file the container would.
  class FakeDocker
    Status = Struct.new(:ok) do
      def success? = ok
    end

    attr_reader :calls

    def initialize(ok: true)
      @ok = ok
      @calls = []
    end

    def call(argv)
      @calls << argv
      work = argv.join(" ")[%r{source=([^"]+)",target=/work}, 1]
      File.binwrite(File.join(work, File.basename(argv.last)), "small") if @ok
      [ @ok ? "" : "docker: daemon down", Status.new(@ok) ]
    end
  end

  def run_fit(shot, *extra, docker:, http: RoastHttp.new)
    out = StringIO.new
    code = Roast::Cli.run([ "--brief", @brief, "--shot", shot, "--cache", @cache, "--out-dir", @roast, "--audience", "Dog groomers", "--purpose", "Book a slot", *extra ],
                          out: out, http: http, docker: docker)
    [ code, out.string, http ]
  end

  def test_dimensions_read_png_jpeg_and_webp_headers
    assert_equal [ 3000, 1200 ], RoastImageFit.dimensions(big_png("a.png", 3000, 1200))
    jpg = File.join(@dir, "a.jpg")
    File.binwrite(jpg, "\xFF\xD8\xFF\xE0\x00\x04ab\xFF\xC0\x00\x11\x08\x05\xDC\x0F\xA0".b)
    assert_equal [ 4000, 1500 ], RoastImageFit.dimensions(jpg)
    webp = File.join(@dir, "a.webp")
    File.binwrite(webp, "RIFF\x00\x00\x00\x00WEBPVP8X\x0A\x00\x00\x00\x00\x00\x00\x00".b + [ 2999 ].pack("V")[0, 3] + [ 999 ].pack("V")[0, 3])
    assert_equal [ 3000, 1000 ], RoastImageFit.dimensions(webp)
    assert_nil RoastImageFit.dimensions(@shot)
    assert_equal [ 2048, 820 ], RoastImageFit.target(3000, 1200)
  end

  def test_oversized_shot_is_fitted_with_the_pinned_ffmpeg_and_keeps_its_cache_key
    shot = big_png("wide.png", 4096, 1024)
    docker = FakeDocker.new
    code, text, http = run_fit(shot, docker: docker)
    assert_equal 0, code, text
    assert_includes text, "wide.png is 4096x1024, sending a 2048x512 copy"
    argv = docker.calls.first
    assert_includes argv, ChangeDocker::FFMPEG_IMAGE
    assert_includes argv, "scale=2048:512:flags=lanczos"
    sent = JSON.parse(http.requests.first.body).dig("input", 1, "content", 1, "image_url")
    assert_equal "data:image/png;base64,#{Base64.strict_encode64('small')}", sent
    _code, again, = run_fit(shot, "--out-dir", File.join(@dir, "again"), docker: docker)
    assert_includes again, "1 call (cached)"
    assert_equal 1, docker.calls.size, "a cache hit keyed on the original never refits"
  end

  def test_small_shot_never_calls_docker
    docker = FakeDocker.new
    code, _text, = run_fit(big_png("ok.png", 2048, 1500), docker: docker)
    assert_equal 0, code
    assert_empty docker.calls
  end

  def test_failed_fit_is_named_and_nothing_is_sent
    code, text, http = run_fit(big_png("huge.png", 5000, 5000), docker: FakeDocker.new(ok: false))
    assert_equal 1, code
    assert_includes text, "roast image fit failed for huge.png (5000x5000)"
    assert_empty http.requests
  end

  def test_truncated_answer_retries_once_at_16000_then_succeeds
    code, text, http = run_cli(http: ScriptedHttp.new(truncated))
    assert_equal 0, code, text
    assert_equal [ 4000, 16_000 ], http.requests.map { |r| JSON.parse(r.body)["max_output_tokens"] }
    assert_match(/truncated at max_output_tokens \(4000\), retrying once at 16000: about \$\d+\.\d\d more/, text)
    assert_operator text.index("retrying once"), :>, text.index("roast estimate:")
    assert File.file?(File.join(@roast, "raw-1.json"))
  end

  def test_second_truncation_fails_with_the_named_message
    code, text, http = run_cli(http: ScriptedHttp.new(truncated, truncated))
    assert_equal 1, code
    assert_equal 2, http.requests.size
    assert_includes text, "roast response truncated at max_output_tokens"
    assert_includes text, "raw response at #{File.join(@roast, 'raw-1.json')}"
    refute File.file?(File.join(@roast, "round-1.json"))
  end

  def test_retry_is_held_to_the_ceiling
    code, text, http = run_cli("--max-usd", "0.10", http: ScriptedHttp.new(truncated))
    assert_equal 1, code, text
    assert_equal 1, http.requests.size
    assert_includes text, "ceiling"
  end

  def test_refusal_is_named_and_its_raw_answer_saved_scrubbed
    leaked = "sk-proj-#{'A' * 30}"
    code, text, = run_cli(http: ScriptedHttp.new(answer(refusal: "I cannot help with that #{leaked}")))
    assert_equal 1, code
    assert_includes text, "roast critic refused: I cannot help with that"
    raw = File.read(File.join(@roast, "raw-1.json"))
    assert_includes raw, "refusal"
    refute_includes raw, leaked
    refute_includes text, leaked
  end

  def test_invalid_json_saves_the_raw_answer
    code, text, = run_cli(http: ScriptedHttp.new(answer(text: "{not json")))
    assert_equal 1, code
    assert_includes text, "roast response was not valid JSON; raw response at"
    assert_includes File.read(File.join(@roast, "raw-1.json")), "{not json"
  end

  # -- codex backend resolution ------------------------------------------

  CODEX_FX = File.expand_path("fixtures/roast_codex", __dir__)

  def fx(name) = File.read(File.join(CODEX_FX, name))

  def codex_result(stdout, code = 0)
    RoastCodex::Result.new(stdout: stdout, stderr: "", exit_code: code, timed_out: false)
  end

  def status_fx(name)
    text = fx(name)
    codex_result(text.sub(/^exit=\d+\s*\z/, ""), text[/^exit=(\d+)/, 1].to_i)
  end

  # A scripted codex: login and model list from fixtures; `exec` maps a model
  # to [result, answer-or-nil] and may raise. `tried` records the models run.
  def fake_codex(login: "login_status_chatgpt.txt", models: fx("models.json"), stdins: [], &exec)
    tried = []
    runner = lambda do |argv, **kw|
      stdins << kw[:stdin] unless kw[:stdin].to_s.empty?
      next status_fx(login) if argv.include?("login")
      next codex_result(models) if argv.include?("debug")

      model = argv[argv.index("-m") + 1]
      tried << { model: model, effort: argv[argv.index("-c") + 1], argv: argv }
      result, answer = exec.call(model)
      File.write(argv[argv.index("-o") + 1], answer) if answer
      result
    end
    [ runner, tried ]
  end

  def codex_ok = [ codex_result(fx("exec_ok.jsonl")), fx("exec_ok_last.json") ]

  def codex_rejected = [ codex_result(fx("exec_model_rejected.jsonl"), 1), nil ]

  def test_default_backend_is_auto_and_flag_beats_env
    assert_equal "auto", Roast.backend_for(env: {})
    assert_equal "codex", Roast.backend_for(env: { "CF_ROAST_BACKEND" => "codex" })
    assert_equal "api", Roast.backend_for(flag: "api", env: { "CF_ROAST_BACKEND" => "codex" })
  end

  # The system text the fake codex runner received (the prompt before the delimiter).
  def codex_system_text(stdins) = stdins.first.split(RoastCodex::PROMPT_DELIMITER).first

  def test_a_codex_screenshot_round_is_not_told_to_downgrade_findings_without_evidence
    runner, = fake_codex(stdins: stdins = []) { codex_ok }
    assert_equal 0, run_cli("--backend", "codex", runner: runner).first
    refute_includes codex_system_text(stdins), "a finding blocks only with evidence"
  end

  def test_a_codex_repo_text_round_is_told_the_evidence_bar
    runner, = fake_codex(stdins: stdins = []) { codex_ok }
    args = [ "--brief", @brief, "--text", repo_text, "--repo", @dir, "--cache", @cache, "--out-dir", @roast, "--audience", "a", "--purpose", "p", "--kind", "code", "--backend", "codex" ]
    assert_equal 0, Roast::Cli.run(args, out: @out, codex_runner: runner), @out.string
    assert_includes codex_system_text(stdins), "a finding blocks only with evidence"
  end

  def test_auto_answers_from_codex_with_the_best_ranked_model_and_never_posts
    runner, tried = fake_codex { codex_ok }
    code, text, http = run_cli("--backend", "auto", runner: runner)
    assert_equal 0, code, text
    assert_empty http.requests
    assert_equal [ "gpt-6.2-sol" ], tried.map { |a| a[:model] }
    assert_includes text, "subscription (codex, best sol-tier vision model), no USD"
    assert_includes text, "roast: codex answered with gpt-6.2-sol"
    assert_equal 3, JSON.parse(File.read(File.join(@roast, "round-1.json")))["score"]
  end

  def test_tiers_set_effort_and_rank_the_whole_live_list
    sol = Roast.codex_inputs({ model: "gpt-6.1-sol", effort: "medium" })
    terra = Roast.codex_inputs({ model: "gpt-6.1-terra", effort: "medium" })
    assert_equal "high", sol[:effort]
    assert_equal "medium", terra[:effort]
    live = %w[gpt-5.5 gpt-6.2-astra gpt-6.2-sol gpt-6.1-terra]
    assert_equal "gpt-6.2-sol", RoastCodex.rank(live, tier: "terra").first
    assert_equal %w[gpt-6.2-sol gpt-6.2-astra gpt-6.1-terra gpt-5.5], RoastCodex.rank(live, tier: "sol")
    assert_equal "low", Roast.codex_inputs({ model: "gpt-6.1-sol", effort: "none" }, pin: { effort: true })[:effort]
    assert_equal "gpt-5.5", Roast.codex_inputs({ model: "gpt-5.5", effort: "medium" }, pin: { model: true })[:model]
  end

  def test_pinned_model_and_effort_pass_through
    runner, tried = fake_codex { codex_ok }
    code, text, = run_cli("--backend", "codex", "--model", "gpt-5.6-terra", "--effort", "max", runner: runner)
    assert_equal 0, code, text
    assert_equal [ "gpt-5.6-terra" ], tried.map { |a| a[:model] }
    assert_equal "model_reasoning_effort=xhigh", tried.first[:effort]
  end

  def test_unranked_vision_model_prints_one_warning
    models = JSON.generate("models" => [ { "slug" => "gpt-9-new", "visibility" => "list", "input_modalities" => %w[text image] },
                                          { "slug" => "gpt-5.5", "visibility" => "list", "input_modalities" => %w[text image] } ])
    runner, tried = fake_codex(models: models) { codex_ok }
    _code, text, = run_cli("--backend", "codex", runner: runner)
    assert_includes text, "roast: codex lists gpt-9-new, not in CODEX_MODEL_RANK; update the table or pass --model"
    assert_equal "gpt-5.5", tried.first[:model]
  end

  def test_rejected_model_tries_the_next_then_answers
    runner, tried = fake_codex { |m| m == "gpt-6.2-sol" ? codex_rejected : codex_ok }
    code, text, http = run_cli("--backend", "auto", runner: runner)
    assert_equal 0, code, text
    assert_equal %w[gpt-6.2-sol gpt-6.2-astra], tried.map { |a| a[:model] }
    assert_empty http.requests
  end

  def test_three_rejections_fall_back_to_the_api_under_auto_and_fail_under_codex
    runner, tried = fake_codex { codex_rejected }
    code, text, http = run_cli("--backend", "auto", runner: runner)
    assert_equal 0, code, text
    assert_equal 3, tried.size
    assert_equal 1, http.requests.size
    assert_includes text, "roast: codex unavailable (model_rejected), falling back to API"
    @out = StringIO.new
    runner, = fake_codex { codex_rejected }
    code, text, = run_cli("--backend", "codex", "--round", "2", runner: runner)
    assert_equal 1, code
    assert_includes text, "model rejected"
  end

  def test_each_unavailable_reason_falls_back_under_auto
    cases = { "missing" => ->(*, **) { raise Errno::ENOENT }, "not_logged_in" => fake_codex(login: "login_status_logged_out.txt") { codex_ok }.first,
              "limit" => fake_codex { [ codex_result(fx("exec_usage_limit.jsonl"), 1), nil ] }.first,
              "no_vision_model" => fake_codex(models: JSON.generate("models" => [])) { codex_ok }.first }
    cases.each_with_index do |(reason, runner), i|
      @out = StringIO.new
      FileUtils.rm_rf(@roast) # distinct rounds for the cache key, never a stalled history
      code, text, http = run_cli("--backend", "auto", "--round", (i + 1).to_s, runner: runner)
      assert_equal 0, code, "#{reason}: #{text}"
      assert_includes text, "roast: codex unavailable (#{reason}), falling back to API"
      assert_equal 1, http.requests.size, reason
    end
  end

  def test_forced_codex_never_falls_back
    runner, = fake_codex(login: "login_status_logged_out.txt") { codex_ok }
    code, text, http = run_cli("--backend", "codex", runner: runner)
    assert_equal 1, code
    assert_includes text, "not logged in"
    assert_empty http.requests
  end

  def test_failed_codex_rounds_never_fall_back_under_auto
    crash = [ codex_result(fx("exec_ok.jsonl"), 2), fx("exec_ok_last.json") ]
    schema = [ codex_result(fx("exec_ok.jsonl")), JSON.generate("score" => 99) ]
    { "crash" => crash, "schema" => schema }.each_with_index do |(reason, answer), i|
      @out = StringIO.new
      runner, = fake_codex { answer }
      code, text, http = run_cli("--backend", "auto", "--round", (i + 1).to_s, runner: runner)
      assert_equal 1, code, reason
      assert_includes text, "codex #{reason}"
      assert_empty http.requests
    end
    @out = StringIO.new
    code, text, http = run_cli("--backend", "auto", "--round", "3", runner: ->(*, **) { raise "boom" })
    assert_equal 1, code
    assert_includes text, "codex probe"
    assert_empty http.requests
  end

  def test_an_api_cache_entry_never_stands_in_for_a_codex_failure
    run_cli("--backend", "api")
    @out = StringIO.new
    crash = [ codex_result(fx("exec_ok.jsonl"), 2), nil ]
    runner, = fake_codex { crash }
    code, text, http = run_cli("--backend", "auto", runner: runner)
    assert_equal 1, code, text
    assert_empty http.requests
    assert_includes text, "codex crash"
  end

  def test_codex_and_api_answers_cache_separately
    runner, tried = fake_codex { codex_ok }
    run_cli("--backend", "auto", "--round", "1", runner: runner)
    @out = StringIO.new
    FileUtils.rm_rf(@roast) # the logged round is part of the next key's history
    _code, text, http = run_cli("--backend", "auto", "--round", "1", runner: runner)
    assert_equal 1, tried.size
    assert_includes text, "1 call (cached)"
    assert_empty http.requests
    @out = StringIO.new
    FileUtils.rm_rf(@roast)
    _code, _text, http = run_cli("--backend", "api", "--round", "1")
    assert_equal 1, http.requests.size
  end

  def test_the_fallback_still_answers_to_the_ceiling
    runner, = fake_codex(login: "login_status_logged_out.txt") { codex_ok }
    code, text, http = run_cli("--backend", "auto", "--max-usd", "0.0001", runner: runner)
    assert_equal 1, code
    assert_includes text, "ceiling"
    assert_empty http.requests
  end

  def test_codex_rounds_ignore_the_api_ceiling
    runner, = fake_codex { codex_ok }
    code, text, = run_cli("--backend", "codex", "--max-usd", "0.0001", runner: runner)
    assert_equal 0, code, text
  end

  def test_video_routing_per_backend
    video = Roast::Cli.run([ "--video", "x.mp4", "--backend", "auto", "--brief", @brief ], out: @out = StringIO.new)
    assert_includes @out.string, "roast: --video is API-only, using API"
    refute_equal 0, video
    out = StringIO.new
    assert_equal 1, Roast::Cli.run([ "--video", "x.mp4", "--backend", "codex" ], out: out)
    assert_includes out.string, "roast: --video is API-only; --backend codex cannot film"
    out = StringIO.new
    Roast::Cli.run([ "--video", "x.mp4", "--backend", "api", "--brief", @brief ], out: out)
    refute_includes out.string, "using API"
  end

  # --- --project: scratchpad runs ---

  def enroll_only_a_project_repo
    unenroll!("openai")
    repo = make_repo!(File.join(@dir, "app"))
    CfSecretStore.write_key(CfProjectIdentity.for(repo).slug, "openai", "sk-project-key")
    repo
  end

  def test_scratchpad_run_with_project_uses_the_project_key
    scratch = make_scratchpad!
    repo = enroll_only_a_project_repo
    code, text, http = Dir.chdir(scratch) { run_cli("--project", repo) }
    assert_equal 0, code, text
    assert_equal "Bearer sk-project-key", http.requests.first["Authorization"]
  ensure
    remove_scratchpad!
  end

  def test_scratchpad_run_without_project_is_loud_and_makes_no_request
    scratch = make_scratchpad!
    enroll_only_a_project_repo
    code, text, http = Dir.chdir(scratch) { run_cli }
    assert_equal 4, code
    assert_empty http.requests
    assert_empty enroll_lines(text)
    assert_includes text, "Fix: re-run with --project <repo root>"
  ensure
    remove_scratchpad!
  end

  def test_project_naming_a_scratchpad_exits_2
    scratch = make_scratchpad!
    code, text, http = run_cli("--project", scratch)
    assert_equal 2, code
    assert_includes text, "is a Claude Code session scratchpad"
    assert_empty http.requests
  ensure
    remove_scratchpad!
  end

  def test_a_cached_codex_round_replays_from_a_scratchpad_under_auto_without_a_project
    runner, = fake_codex { codex_ok }
    code, text, = run_cli("--backend", "codex", runner: runner)
    assert_equal 0, code, text
    scratch = make_scratchpad!
    @out = StringIO.new
    runner, = fake_codex { codex_ok }
    code, text, http = Dir.chdir(scratch) { run_cli("--backend", "auto", runner: runner) }
    assert_equal 0, code, text
    assert_empty http.requests
  ensure
    remove_scratchpad!
  end
end
