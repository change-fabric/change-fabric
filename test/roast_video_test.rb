# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require_relative "../scripts/roast_video"
require_relative "imagegen_helpers"
require_relative "enroll_helpers"
require_relative "key_project_helpers"
require_relative "../scripts/key_project"

# These tests drive the API path; the default backend would try the host's real codex.
ENV["CF_ROAST_BACKEND"] = "api"

class RoastVideoTest < Minitest::Test
  include EnrollHelpers
  include KeyProjectHelpers

  CRITIC = {
    "score" => 6, "summary" => "Narration runs ahead of the picture.",
    "issues" => [ { "priority" => "P1", "timestamp" => "00:42", "where" => "inquiry", "problem" => "Says sent before the click",
                    "fix" => "Move the cue after the click", "evidence" => { "kind" => "none", "quote" => "", "ref" => nil } } ],
    "thirty_second_test" => { "verdict" => "partial", "reason" => "Buyer path unclear" },
    "purpose_test" => [ { "outcome" => "Buyer can name the next step", "verdict" => "partial", "reason" => "Cue lands early" } ]
  }.freeze

  def test_video_p2s_go_to_the_ledger_with_source_video
    Dir.mktmpdir do |dir|
      p2 = { "priority" => "P2", "timestamp" => "00:03", "where" => "intro", "problem" => "Slow cut", "fix" => "Trim" }
      RoastVideo.write_round(dir, 1, CRITIC.merge("issues" => [ p2 ]))
      line = JSON.parse(File.read(File.join(dir, "p2-ledger.jsonl")))
      assert_equal [ "video", "Slow cut" ], line.values_at("source", "problem")
    end
  end

  def test_issue_schema_declares_every_required_field
    item = RoastVideo::SCHEMA["properties"]["issues"]["items"]
    assert_equal false, item["additionalProperties"]
    assert_empty item["required"] - item["properties"].keys
    assert_includes item["required"], "timestamp"
    assert_includes item["required"], "saving"
  end

  class Http < ImagegenHelpers::FakeHttp
    def initialize(critic = CRITIC) = super("200").tap { @critic = critic }

    def request(req)
      @requests << req
      body = { "output" => [ { "content" => [ { "type" => "output_text", "text" => JSON.generate(@critic) } ] } ],
               "usage" => { "input_tokens" => 10, "output_tokens" => 5 } }
      ImagegenHelpers::FakeResponse.new("200", JSON.generate(body))
    end
  end

  # Stands in for the ffmpeg container: writes three frames into the /work mount.
  def fake_docker
    calls = []
    lambda do |argv|
      calls << argv
      work = argv.find { |a| a.to_s.end_with?("target=/work") }[/source=([^"]+)"/, 1]
      3.times { |i| File.write(File.join(work, format("%05d.jpg", i + 1)), "jpg#{i}") }
      [ "", Struct.new(:success?).new(true) ]
    end.tap { |l| l.define_singleton_method(:calls) { calls } }
  end

  def setup
    @dir = Dir.mktmpdir
    @mp4 = File.join(@dir, "walkthrough.mp4").tap { |p| File.write(p, "mp4") }
    File.write(File.join(@dir, "walkthrough.vtt"), "WEBVTT\n\n00:00.000 --> 00:02.000\nHello")
    @brief = File.join(@dir, "brief.md").tap { |p| File.write(p, "Label buyer") }
    @roast = File.join(@dir, "roast")
    FileUtils.mkdir_p(@roast)
    File.write(File.join(@roast, "round-2.json"), JSON.generate(CRITIC.merge("issues" => [])))
    enroll_home!("openai")
    @terms = File.join(@dir, "terms.txt").tap { |p| File.write(p, "zorblax\n") }
    ENV["CF_SENSITIVE_TERMS_FILE"] = @terms
  end

  def teardown
    restore_home!
    ENV.delete("CF_SENSITIVE_TERMS_FILE")
    FileUtils.remove_entry(@dir)
  end


  def test_a_video_round_is_not_told_to_downgrade_findings_without_evidence
    http = Http.new
    code = RoastVideo::Cli.run([ "--video", @mp4, "--brief", @brief, "--out-dir", @roast, "--cache", File.join(@dir, ".cache") ],
                               out: StringIO.new, http: http, docker: fake_docker)
    assert_equal 0, code
    system_text = JSON.parse(http.requests.first.body)["input"][0]["content"]
    refute_includes system_text, "a finding blocks only with evidence"
    refute_includes system_text, "An unverifiable claim is a P2 advisory"
    assert_includes system_text, "It never changes the priority."
  end

  def test_one_request_with_labelled_frames_transcript_and_timestamped_round
    docker = fake_docker
    out = StringIO.new
    http = Http.new
    code = RoastVideo::Cli.run([ "--video", @mp4, "--brief", @brief, "--out-dir", @roast, "--cache", File.join(@dir, ".cache") ],
                               out: out, http: http, docker: docker)
    assert_equal 0, code, out.string
    assert_match(/roast estimate: 1 call to gpt-6\.1-sol, 3 frame/, out.string)
    assert_equal 1, http.requests.size
    body = JSON.parse(http.requests.first.body)
    content = body["input"][1]["content"]
    assert_equal %w[[00:00] [00:00] [00:01]], content.select { |c| c["text"]&.start_with?("[") }.map { |c| c["text"] }
    assert_equal 3, content.count { |c| c["type"] == "input_image" }
    assert_includes content.first["text"], "Hello"
    assert_includes content.first["text"], "Round 2 (stills) critic"
    assert_includes body["text"]["format"]["schema"]["properties"]["issues"]["items"]["required"], "timestamp"
    refute_includes http.requests.first.body, "sk-test-secret"
    assert_match(/\[00:42\]/, File.read(File.join(@roast, "round-2.video.md")))
    assert_match(/^Score \(advisory\): /, File.read(File.join(@roast, "round-2.video.md")))
    assert File.file?(File.join(@roast, "round-2.video.json"))
    assert_equal [ 2 ], Roast.load_history(@roast).map { |h| h[:round] }

    again = StringIO.new
    RoastVideo::Cli.run([ "--video", @mp4, "--brief", @brief, "--out-dir", @roast, "--cache", File.join(@dir, ".cache"), "--round", "2" ],
                        out: again, http: Http.new, docker: docker)
    refute_match(/cached/, again.string) # history now includes the video round, so a new key
    assert_equal 1, docker.calls.size, "frames are cached by MP4 digest"
  end

  # Video shares the stills store, so a legacy critic the stills CLI moved out
  # of <repo>/.cache/roasts is still found, and nothing lands in the repo.
  def test_default_video_cache_is_the_shared_store_outside_the_repo
    repo = File.join(@dir, "repo")
    FileUtils.mkdir_p(repo)
    args = [ "--repo", repo, "--video", @mp4, "--brief", @brief, "--out-dir", @roast ]
    assert_equal 0, RoastVideo::Cli.run(args, out: StringIO.new, http: Http.new, docker: fake_docker)
    refute File.exist?(File.join(repo, ".cache"))
    refute_empty Dir.glob(File.join(Roast.default_cache(repo), "roasts", "*.json"))
  end

  # A request fully cached under the old in-repo layout (critic and frames)
  # stays free after the move: no Docker resample and no request.
  def test_fully_cached_legacy_video_roast_makes_no_docker_call
    repo = File.join(@dir, "repo")
    FileUtils.mkdir_p(repo)
    pristine = File.join(@dir, "roast-again")
    FileUtils.cp_r(@roast, pristine)
    args = [ "--video", @mp4, "--brief", @brief, "--round", "2" ]
    assert_equal 0, RoastVideo::Cli.run(args + [ "--out-dir", @roast, "--cache", File.join(repo, ".cache") ], out: StringIO.new, http: Http.new, docker: fake_docker)
    docker = fake_docker
    http = Http.new
    out = StringIO.new
    assert_equal 0, RoastVideo::Cli.run(args + [ "--out-dir", pristine, "--repo", repo ], out: out, http: http, docker: docker), out.string
    assert_empty docker.calls
    assert_empty http.requests
    refute File.exist?(File.join(repo, ".cache"))
    refute_empty Dir.glob(File.join(Roast.default_cache(repo), "roast-video-frames", "*", ".done"))
  end

  def video_args = [ "--video", @mp4, "--brief", @brief, "--out-dir", @roast, "--cache", File.join(@dir, ".cache"), "--round", "2" ]

  def test_video_roast_provider_failures_use_the_shared_exit_contract
    { "401" => 4, "402" => 1, "400" => 1 }.each do |status, exit_code|
      http = ImagegenHelpers::FakeHttp.new(status)
      out = StringIO.new
      code = RoastVideo::Cli.run(video_args + [ "--cache", File.join(@dir, "c#{status}") ], out: out, http: http, docker: fake_docker)
      assert_equal exit_code, code, out.string
      refute_includes out.string, "sk-test-secret"
      assert_includes out.string, status == "401" ? '"reason":"revoked"' : '"cf_key_error"'
    end
  end

  def test_unenrolled_uncached_video_roast_exits_4_with_one_enroll_line
    unenroll!("openai")
    out = StringIO.new
    http = Http.new
    code = with_enrolled { RoastVideo::Cli.run(video_args, out: out, http: http, docker: fake_docker) }
    assert_equal 4, code
    assert_one_enroll_line(out.string, "openai")
    assert_empty http.requests
  end

  def test_unenrolled_cached_video_roast_exits_0_without_asking
    docker = fake_docker
    assert_equal 0, RoastVideo::Cli.run(video_args, out: StringIO.new, http: Http.new, docker: docker)
    FileUtils.rm_f(Dir[File.join(@roast, "round-2.video.*")])
    unenroll!("openai")
    out = StringIO.new
    http = Http.new
    code = with_enrolled { RoastVideo::Cli.run(video_args, out: out, http: http, docker: docker) }
    assert_equal 0, code, out.string
    assert_empty enroll_lines(out.string)
    assert_empty http.requests
  end

  def test_ceiling_refuses_before_any_request
    http = Http.new
    out = StringIO.new
    code = RoastVideo::Cli.run([ "--video", @mp4, "--brief", @brief, "--out-dir", @roast, "--cache", File.join(@dir, ".cache"),
                                 "--max-usd", "0.001" ], out: out, http: http, docker: fake_docker)
    assert_equal 1, code
    assert_match(/ceiling/, out.string)
    assert_empty http.requests
  end

  def test_sensitive_term_in_any_input_refuses_before_request
    cases = {
      "brief" => -> { File.write(@brief, "Label zorblax buyer") },
      "transcript" => -> { File.write(File.join(@dir, "walkthrough.vtt"), "WEBVTT\n\n00:00.000 --> 00:02.000\nzorblax") },
      "stills history" => -> { File.write(File.join(@roast, "round-2.json"), JSON.generate(CRITIC.merge("summary" => "zorblax"))) },
      "video history" => -> { File.write(File.join(@roast, "round-2.video.json"), JSON.generate(CRITIC.merge("summary" => "zorblax"))) }
    }
    cases.each do |name, plant|
      teardown
      setup
      plant.call
      args = [ "--video", @mp4, "--brief", @brief, "--out-dir", @roast, "--cache", File.join(@dir, ".cache") ]
      http = Http.new
      out = StringIO.new
      assert_equal 1, RoastVideo::Cli.run(args, out: out, http: http, docker: fake_docker), name
      assert_match(/sensitive term/, out.string, name)
      refute_includes out.string, "zorblax", name
      assert_empty http.requests, name
      http = Http.new
      out = StringIO.new
      assert_equal 0, RoastVideo::Cli.run(args + [ "--allow-sensitive" ], out: out, http: http, docker: fake_docker), "#{name}: #{out.string}"
      assert_equal 1, http.requests.size, name
    end
  end

  def test_bad_timestamp_is_rejected
    body = { "output" => [ { "content" => [ { "type" => "output_text",
                                              "text" => JSON.generate(CRITIC.merge("issues" => [ CRITIC["issues"][0].merge("timestamp" => "soon") ])) } ] } ] }
    assert_raises(Roast::RequestError) { RoastVideo.parse_critic(body) }
  end

  def test_roast_cli_routes_video_flag
    assert_equal 2, Roast::Cli.run([ "--video", @mp4 ], out: StringIO.new)
  end

  def test_estimate_is_priced_by_the_video_model
    est = RoastVideo.estimate(brief: "b", transcript: nil, history: [], frame_count: 3)
    assert_equal Roast.priced_usd("gpt-6.1-sol", est[:tokens], RoastVideo::MAX_OUTPUT_TOKENS)[:usd], est[:usd]
    assert_operator est[:usd], :>, 0
    refute est[:unknown_price]
  end

  def test_video_model_chain_precedence
    assert_equal "gpt-6.1-sol", RoastVideo.model_for(env: {})
    assert_equal "gpt-6.1-terra", RoastVideo.model_for(config: "terra", env: {})
    assert_equal "gpt-6.1-terra", RoastVideo.model_for(config: "sol", env: { "CF_ROAST_MODEL" => "terra" })
    assert_equal "gpt-6.1-sol", RoastVideo.model_for(env: { "CF_ROAST_MODEL" => "terra", "CF_ROAST_VIDEO_MODEL" => "sol" })
    assert_equal "gpt-6.1-terra", RoastVideo.model_for(flag: "terra", env: { "CF_ROAST_VIDEO_MODEL" => "sol" })
  end

  def test_video_flag_model_and_effort_reach_the_request
    out = StringIO.new
    http = Http.new
    code = RoastVideo::Cli.run([ "--video", @mp4, "--brief", @brief, "--out-dir", @roast, "--cache", File.join(@dir, ".cache"),
                                 "--model", "terra", "--effort", "low" ], out: out, http: http, docker: fake_docker)
    assert_equal 0, code, out.string
    assert_includes out.string, "1 call to gpt-6.1-terra"
    body = JSON.parse(http.requests.first.body)
    assert_equal "gpt-6.1-terra", body["model"]
    assert_equal "low", body["reasoning"]["effort"]
    code = RoastVideo::Cli.run([ "--video", @mp4, "--brief", @brief, "--model", "sol", "--effort", "none" ], out: StringIO.new, docker: fake_docker)
    assert_equal 2, code
  end

  def test_video_medium_effort_keeps_the_pre_effort_cache_key
    args = { brief: "b", video_sha: "abc", transcript: nil, history: [], round: 1, fps: 1.5, width: 1280 }
    legacy = WalkthroughCache.key({ mode: "video", model: "gpt-6.1-sol", **args.slice(:brief), video: "abc", transcript: nil,
                                    history: [], round: 1, fps: 1.5, width: 1280, craft: RoastVideo::CRAFT_VERSION, contract: RoastVideo::CONTRACT_DIGEST })
    assert_equal legacy, RoastVideo.request_key(**args, model: "gpt-6.1-sol")
    refute_equal legacy, RoastVideo.request_key(**args, model: "gpt-6.1-sol", effort: "high")
  end

  def test_the_video_cache_key_changes_when_the_answer_schema_changes
    args = { brief: "b", video_sha: "abc", transcript: nil, history: [], round: 1, fps: 1.5, width: 1280, model: "gpt-6.1-sol" }
    before_evidence = WalkthroughCache.key({ mode: "video", model: "gpt-6.1-sol", brief: "b", video: "abc", transcript: nil,
                                             history: [], round: 1, fps: 1.5, width: 1280, craft: RoastVideo::CRAFT_VERSION })
    refute_equal before_evidence, RoastVideo.request_key(**args)
    assert_equal Digest::SHA256.hexdigest(RoastVideo::SYSTEM_PROMPT + JSON.generate(RoastVideo::SCHEMA))[0, 16], RoastVideo::CONTRACT_DIGEST
  end

  def with_skills
    prior = ENV.fetch("CF_SKILLS_DIR", nil)
    ENV["CF_SKILLS_DIR"] = File.expand_path("../skills", __dir__)
    yield
  ensure
    prior ? ENV["CF_SKILLS_DIR"] = prior : ENV.delete("CF_SKILLS_DIR")
  end

  def test_system_prompt_carries_the_craft_rubric
    [ "composition", "type", "density", "motion grammar", "hook and close" ].each do |area|
      assert_includes RoastVideo::SYSTEM_PROMPT, "- #{area}:"
    end
    assert_includes RoastVideo::SYSTEM_PROMPT, "craft:"
  end

  def test_lenses_change_the_cache_key_and_estimate
    args = { brief: "b", video_sha: "abc", transcript: nil, history: [], round: 1, fps: 1.5, width: 1280, model: "gpt-6.1-sol" }
    lens = RoastLens::Lens.new("cf:usability", "heuristics " * 400)
    refute_equal RoastVideo.request_key(**args), RoastVideo.request_key(**args, lenses: [ lens ])
    assert_operator RoastVideo.estimate(brief: "b", transcript: nil, history: [], frame_count: 3, lenses: [ lens ])[:tokens], :>,
                    RoastVideo.estimate(brief: "b", transcript: nil, history: [], frame_count: 3)[:tokens]
  end

  def test_lens_reaches_the_video_request_and_round_binds_the_master
    http = Http.new
    out = StringIO.new
    code = with_skills { RoastVideo::Cli.run(video_args + [ "--lens", "cf:usability" ], out: out, http: http, docker: fake_docker) }
    assert_equal 0, code, out.string
    assert_match(/1 lens\(es\)/, out.string)
    text = JSON.parse(http.requests.first.body)["input"][1]["content"].first["text"]
    assert_includes text, "Lens cf:usability:"
    craft = JSON.parse(File.read(File.join(@roast, "round-2.video.json")))["craft"]
    assert_equal({ "version" => RoastVideo::CRAFT_VERSION, "master_sha256" => Digest::SHA256.file(@mp4).hexdigest }, craft)
  end

  def test_estimate_only_with_lens_makes_no_request
    http = Http.new
    out = StringIO.new
    code = with_skills { RoastVideo::Cli.run(video_args + [ "--lens", "cf:usability", "--estimate-only" ], out: out, http: http, docker: fake_docker) }
    assert_equal 0, code, out.string
    assert_empty http.requests
    refute File.file?(File.join(@roast, "round-2.video.json"))
  end

  # The cwd's own project has no key; only the --project repo does.
  def enroll_only_a_project_repo
    unenroll!("openai")
    repo = make_repo!(File.join(@dir, "app"))
    CfSecretStore.write_key(CfProjectIdentity.for(repo).slug, "openai", "sk-project-key")
    repo
  end

  def test_project_flag_forwards_the_project_key_to_the_paid_call
    repo = enroll_only_a_project_repo
    FileUtils.rm_f(Dir[File.join(@roast, "round-2.video.*")])
    http = Http.new
    out = StringIO.new
    assert_equal 0, RoastVideo::Cli.run(video_args + [ "--project", repo ], out: out, http: http, docker: fake_docker), out.string
    assert_equal "Bearer sk-project-key", http.requests.first["Authorization"]
  end

  def test_without_project_the_cwd_project_has_no_key_so_the_call_stops
    enroll_only_a_project_repo
    http = Http.new
    out = StringIO.new
    assert_equal 4, RoastVideo::Cli.run(video_args, out: out, http: http, docker: fake_docker)
    assert_empty http.requests
  end

  def test_project_naming_a_scratchpad_exits_2_before_any_call
    scratch = make_scratchpad!
    http = Http.new
    out = StringIO.new
    assert_equal 2, RoastVideo::Cli.run(video_args + [ "--project", scratch ], out: out, http: http, docker: fake_docker)
    assert_includes out.string, "is a Claude Code session scratchpad"
    assert_empty enroll_lines(out.string)
    assert_empty http.requests
  ensure
    remove_scratchpad!
  end
end
