# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"
require "stringio"
require "tmpdir"
require_relative "../scripts/walkthrough_render"
require_relative "support/png_fixture"

ENV["CF_ROAST_BACKEND"] = "api"

# The render box split (plan phase 3): --generate-only, --remote-task and
# --roast-only on WalkthroughRender::Run, the resource-gate refusal, and the
# atomic deliverables. Every provider is a fake; no network, no docker.
class WalkthroughRenderSplitTest < Minitest::Test
  SPLIT = WalkthroughRenderSplit
  LOUDNORM_OUT = "{\n \"input_i\" : \"-20.0\", \"input_tp\" : \"-2.0\", \"input_lra\" : \"5.0\",\n" \
                 " \"input_thresh\" : \"-30.0\", \"target_offset\" : \"0.1\"\n}\n"
  EBUR128_OUT = File.read(File.join(__dir__, "fixtures", "walkthrough", "loudness", "compliant.txt"))
  Status = Struct.new(:ok) do
    def success? = ok
  end
  GateResult = Struct.new(:json, :exit_code)

  def setup
    @root = Dir.mktmpdir
    FileUtils.mkdir_p(File.join(@root, "screens"))
    %w[list detail hero].each { |n| File.write(File.join(@root, "screens", "#{n}.html"), "<html><body>#{n}</body></html>") }
    write_board(board)
    @calls = Hash.new { |h, k| h[k] = [] }
    @critic = { "score" => 9, "summary" => "s", "issues" => [], "thirty_second_test" => { "verdict" => "pass", "reason" => "r" }, "purpose_test" => [] }
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def write_board(b) = File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(b))

  def scene(id, order, html, extra = {})
    { "id" => id, "order" => order, "title" => id, "screen" => { "html" => "screens/#{html}.html" },
      "narration" => { "text" => "Scene #{id} speaks.", "measured_ms" => 0 },
      "assumptions" => [ { "id" => "A-0#{order}", "text" => "x" } ],
      "interactions" => [ { "t_ms" => 0, "op" => "move", "target" => "#a", "duration_ms" => 100 } ],
      "timing" => { "min_ms" => 1000, "pad_ms" => 200, "transition" => { "type" => "cut", "ms" => 0 } } }.merge(extra)
  end

  def live_scene(id, order)
    { "id" => id, "order" => order, "title" => id, "screen" => { "url" => "https://app.localhost/#{id}" },
      "narration" => { "text" => "Scene #{id} speaks.", "measured_ms" => 0 },
      "assumptions" => [ { "id" => "A-0#{order}", "text" => "x" } ],
      "wait" => { "until" => "domcontentloaded", "selector" => "main", "settle_ms" => 200 },
      "timing" => { "min_ms" => 1000, "pad_ms" => 200 } }
  end

  # No from_scene: every frames key is computable before any capture.
  def board(scenes = nil)
    scenes ||= [ scene("list", 1, "list"), scene("detail", 2, "detail"), scene("hero", 3, "hero", "hero_still" => true) ]
    ids = scenes.map { |s| s["id"] }
    { "schema_version" => 1, "slug" => "demo", "title" => "Demo", "fps" => 30,
      "review" => { "kind" => "explainer", "audience" => "Engineers", "purpose" => [ "State what the demo shows" ] },
      "story" => { "hero" => "an engineer", "audience" => "Engineers",
                   "before" => { "state" => "slow", "scenes" => ids.first(1) },
                   "turn" => { "moment" => "opens the detail", "scenes" => ids[1, 1] },
                   "after" => { "outcomes" => [ "sees the hero" ], "scenes" => ids.drop(2) } },
      "viewport" => { "w" => 640, "h" => 360, "dpr" => 1 },
      "voice" => { "voice_id" => "v1", "model" => "eleven_multilingual_v2", "output_format" => "mp3_44100_128" },
      "music" => { "model" => "music_v1", "prompt" => "calm", "gain_db" => -18 },
      "scenes" => scenes }
  end

  def alignment(text)
    chars = text.chars
    { "characters" => chars, "character_start_times_seconds" => chars.each_index.map { |i| i * 0.05 },
      "character_end_times_seconds" => chars.each_index.map { |i| (i + 1) * 0.05 } }
  end

  def providers
    {
      tts: lambda do |**kw|
        @calls[:tts] << kw[:text]
        key = ElevenLabs.audio_key(**kw.slice(:text, :voice_id, :model, :output_format, :settings))
        path = WalkthroughCache.fetch(kw[:cache_root], :audio, key, "mp3") do |tmp|
          File.binwrite(tmp, "mp3")
          File.write(WalkthroughCache.path(kw[:cache_root], :audio, key, "alignment.json"), JSON.generate(alignment(kw[:text])))
        end
        { key: key, audio: path, measured_ms: kw[:text].length * 50 }
      end,
      music: lambda do |**kw|
        @calls[:music] << kw[:length_ms]
        key = ElevenLabs.music_key(kw.slice(:prompt, :composition_plan, :model), kw[:length_ms])
        WalkthroughCache.fetch(kw[:cache_root], :music, key, "mp3") { |tmp| File.binwrite(tmp, "music") }
      end,
      image: ->(**kw) { @calls[:image] << kw[:prompt] },
      browser: lambda do |&blk|
        @calls[:browser] << true
        blk.call(:session)
      end,
      live_browser: lambda do |_opts, &blk|
        @calls[:live_browser] << true
        blk.call(:live)
      end,
      capture: lambda do |**kw|
        @calls[:capture] << kw[:label]
        write_frames(kw[:out_dir], kw[:state].merge("seen" => kw[:label]), label: kw[:label])
      end,
      lint: lambda do |**kw|
        @calls[:lint] << kw[:label]
        PrototypeUxLint.scene_report(kw[:label], []).tap { |r| PrototypeUxLint.write(kw[:out_dir], r) }
      end,
      roast: lambda do |**kw|
        @calls[:roast] << kw[:shots].map { |s| File.basename(s) }
        @critic
      end,
      free_bytes: ->(_root) { 1 << 50 },
      vm_free_bytes: -> { 1 << 50 },
      docker: ->(argv) { fake_docker(argv) }
    }
  end

  def write_frames(dir, state, label: "x")
    FileUtils.mkdir_p(dir)
    File.binwrite(File.join(dir, "000001.png"), "png")
    File.write(File.join(dir, "cursor.json"), JSON.generate([ { "frame" => 1, "x" => 3, "y" => 4, "down" => false } ]))
    File.write(File.join(dir, "end-state.json"), JSON.generate(state))
    PrototypeUxLint.write(dir, PrototypeUxLint.scene_report(label, []))
  end

  def fake_docker(argv)
    if argv.last.end_with?("-share.mp4")
      File.binwrite(argv.last.sub(%r{\A/work/}, "#{@root}/"), "share")
      return [ "", Status.new(true) ]
    end
    @calls[:docker] << argv
    if argv.include?("-buildconf")
      [ "--enable-libass --enable-libx264", Status.new(true) ]
    elsif argv.include?("ebur128=peak=true")
      [ EBUR128_OUT, Status.new(true) ]
    elsif argv.include?("null")
      [ LOUDNORM_OUT, Status.new(true) ]
    elsif argv.last.end_with?("%03d.jpg")
      dir = File.dirname(argv.last.sub(%r{\A/work/}, "#{@root}/"))
      argv.join(" ").scan("eq(n").size.times { |i| File.binwrite(File.join(dir, format("%03d.jpg", i + 1)), "jpg#{i}") }
      [ "", Status.new(true) ]
    elsif argv.last.end_with?("%06d.png")
      File.binwrite(File.join(File.dirname(argv.last.sub(%r{\A/work/}, "#{@root}/")), "000001.png"), "png")
      [ "", Status.new(true) ]
    elsif argv.last.include?("ffprobe")
      [ "", Status.new(true) ]
    else
      File.binwrite(argv.last.sub(%r{\A/work/}, "#{@root}/"), "mp4")
      [ "", Status.new(true) ]
    end
  end

  def run_split(**opts)
    WalkthroughRender::Run.new(@root, **{ providers: providers, out: StringIO.new, gates: { roast: false } }.merge(opts)).call
  end

  def generate_only(**opts) = run_split(generate_only: true, **opts)

  def inputs = JSON.parse(File.read(File.join(@root, ".cache", "remote-inputs.json")))

  def paid_calls = %i[tts music image roast].sum { |k| @calls[k].size }

  # -- --generate-only ----------------------------------------------------------

  def test_generate_only_stops_after_music_and_writes_remote_inputs
    generate_only
    assert_equal 3, @calls[:tts].size
    assert_equal 1, @calls[:music].size
    %i[capture browser lint docker].each { |k| assert_empty @calls[k], "#{k} is the task's, not generate-only's" }
    assert_empty Dir.glob(File.join(@root, "*.mp4")), "nothing is delivered"
    assert_equal 3, JSON.parse(File.read(File.join(@root, "storyboard.json")))["scenes"].count { |s| s.dig("narration", "measured_ms").to_i.positive? },
                 "the local writeback keeps measured narration for the task"
    assert File.file?(File.join(@root, "manifest.json"))
  end

  def test_remote_inputs_has_the_plans_shape
    generate_only
    doc = inputs
    assert_equal %w[cache live_frames scenes slug sources], doc.keys.sort
    assert_equal "demo", doc["slug"]
    assert_equal %w[list detail hero], doc["scenes"].map { |s| s["id"] }
    assert(doc["scenes"].all? { |s| s["kind"] == "screen" && s["frames_key"].to_s.match?(/\A\h+\z/) && s["live_cached"] == false })
    assert_includes doc["sources"], "storyboard.json"
    assert_includes doc["sources"], "screens/list.html"
    assert_equal %w[audio audio audio audio audio audio music], doc["cache"].map { |e| e["category"] }
    assert(doc["cache"].all? { |e| e.keys.sort == %w[category key path] && File.file?(File.join(@root, e["path"])) })
    assert_empty doc["live_frames"]
  end

  def test_generate_only_refuses_a_scene_whose_frames_key_waits_on_capture
    b = board
    b["scenes"][1]["store"] = { "from_scene" => "list" }
    write_board(b)
    err = assert_raises(SPLIT::Refused) { generate_only }
    assert_includes err.message, "detail"
    assert_equal SPLIT::REFUSED_EXIT, SPLIT.exit_code_for(err)
    refute File.file?(File.join(@root, ".cache", "remote-inputs.json"))
  end

  def test_generate_only_lists_cached_live_frames
    write_board(board([ scene("list", 1, "list"), live_scene("app", 2), scene("hero", 3, "hero") ]))
    generate_only
    assert_equal [ "live" ], inputs["scenes"].map { |s| s["kind"] }.grep("live")
    assert_empty inputs["live_frames"], "an unfilmed live scene is not listed"
    frames = live_frames_dir("app")
    write_frames(frames, { "seen" => "app" }, label: "app")
    generate_only
    assert_equal frames, live_frames_dir("app"), "narration is measured, so the key is stable across the second run"
    entry = inputs["live_frames"].fetch(0)
    assert_equal "app", entry["scene"]
    assert_equal frames.delete_prefix("#{@root}/"), entry["path"]
    assert_equal File.basename(frames), entry["frames_key"]
    assert_equal true, inputs["scenes"].find { |s| s["id"] == "app" }["live_cached"]
  end

  def live_frames_dir(id)
    run = WalkthroughRender::Run.new(@root, providers: providers, out: StringIO.new)
    run.send(:prep, run.scenes.find { |s| s["id"] == id }, {})[:out_dir]
  end

  # -- --remote-task ---------------------------------------------------------------

  def test_remote_task_with_a_missing_audio_key_exits_4_with_zero_provider_calls
    err = assert_raises(SPLIT::PaidMissOnTask) { run_split(remote_task: true) }
    assert_equal 4, SPLIT.exit_code_for(err)
    assert_equal 0, paid_calls
    assert_empty @calls[:capture]
  end

  def test_remote_task_refuses_a_paid_call_even_past_the_estimate
    %i[tts music image broll roast].each do |name|
      assert_raises(SPLIT::PaidMissOnTask, name.to_s) { SPLIT.task_providers.fetch(name).call(text: "x") }
    end
  end

  def test_remote_task_renders_from_the_cache_without_writing_the_authored_files_back
    generate_only
    manifest_before = File.read(File.join(@root, "manifest.json"))
    board_path = File.join(@root, "storyboard.json")
    File.utime(Time.at(1_000_000), Time.at(1_000_000), board_path)
    FileUtils.rm_f(File.join(@root, "manifest.json"))
    @calls.clear
    result = run_split(remote_task: true, gates: { roast: true })
    assert_equal 0, paid_calls
    assert_equal %w[list detail hero], @calls[:capture]
    assert_equal Time.at(1_000_000), File.mtime(board_path), "storyboard.json is not rewritten"
    refute File.file?(File.join(@root, "manifest.json")), "manifest.json is not written"
    assert_empty Dir.glob(File.join(@root, ".cache", "render", "*", PrototypeUxLint::REPORT)), "no ux-lint.json report"
    assert File.file?(result[:deliverable][:mp4])
    assert File.file?(File.join(@root, "demo-deliveries.json"))
    assert_equal JSON.parse(manifest_before)["manifest_hash"], result[:manifest]["manifest_hash"], "the task renders the manifest generate-only wrote"
  end

  def test_remote_task_refuses_an_uncached_live_scene_by_name
    write_board(board([ scene("list", 1, "list"), live_scene("app", 2), live_scene("pricing", 3) ]))
    generate_only
    @calls.clear
    err = assert_raises(SPLIT::Refused) { run_split(remote_task: true) }
    assert_includes err.message, "app, pricing"
    assert_equal 0, @calls.values.sum(&:size), "refused before any step"
  end

  def test_remote_task_consumes_a_cached_live_scene_without_a_live_session
    write_board(board([ scene("list", 1, "list"), live_scene("app", 2), scene("hero", 3, "hero") ]))
    generate_only
    write_frames(live_frames_dir("app"), { "seen" => "app" }, label: "app")
    @calls.clear
    result = run_split(remote_task: true)
    assert File.file?(result[:deliverable][:mp4])
    assert_empty @calls[:live_browser]
    assert_equal %w[list hero], @calls[:capture], "only the screen scenes were captured"
  end

  # -- --roast-only ----------------------------------------------------------------

  def test_roast_only_reads_the_delivered_mp4_and_spends_nothing_else
    generate_only
    run_split(remote_task: true)
    @calls.clear
    result = run_split(roast_only: true, gates: { roast: true })
    assert_equal File.join(@root, "demo-draft-01.mp4"), result[:mp4]
    assert_equal 1, @calls[:roast].size
    assert_equal [ 0, 0, 0 ], [ @calls[:tts].size, @calls[:music].size, @calls[:capture].size ]
    assert_equal [ File.join(@root, "demo-draft-01.mp4") ], Dir.glob(File.join(@root, "*.mp4")).reject { |f| f.end_with?("-share.mp4") }, "no new deliverable"
  end

  def test_roast_only_without_a_delivered_mp4_is_refused
    generate_only
    assert_raises(SPLIT::Refused) { run_split(roast_only: true, gates: { roast: true }) }
  end

  # -- deliverables -----------------------------------------------------------------

  def test_deliverables_take_their_final_name_only_by_rename_from_a_temp_name
    generate_only
    renames = []
    original = File.method(:rename)
    spy = lambda do |from, to|
      renames << [ from.to_s, to.to_s, File.exist?(to.to_s) ]
      original.call(from, to)
    end
    File.singleton_class.send(:define_method, :rename) { |from, to| spy.call(from, to) }
    begin
      run_split(remote_task: true)
    ensure
      File.singleton_class.send(:define_method, :rename) { |from, to| original.call(from, to) }
    end
    %w[demo-draft-01.mp4 demo-draft-01.vtt demo-deliveries.json].each do |name|
      from, to, existed = renames.find { |_, dest, _| File.basename(dest) == name }
      refute_nil from, "#{name} was renamed into place"
      assert_includes File.basename(from), ".tmp-"
      refute existed
    end
    assert_empty Dir.glob(File.join(@root, "**", "*.tmp-*"), File::FNM_DOTMATCH).reject { |f| f.include?("/.cache/") }
  end

  # -- resource gate ---------------------------------------------------------------

  def test_below_the_floor_the_render_refuses_and_names_remote
    gate = -> { GateResult.new({ ok: false, notes: [ "available RAM 900 MB below need 4096 MB" ] }, 3) }
    err = assert_raises(SPLIT::BelowResourceFloor) { run_split(resource_gate: gate) }
    assert_equal "below resource floor (available RAM 900 MB below need 4096 MB); rerun with --remote to render on the AWS render box", err.message
    assert_equal 3, SPLIT.exit_code_for(err)
    assert_equal 0, @calls.values.sum(&:size), "refused before any provider call"
  end

  def test_a_gate_measurement_error_refuses_too
    gate = -> { GateResult.new({ ok: false, error: "measurement", notes: [ "memory: sysctl exited 1" ] }, 4) }
    err = assert_raises(SPLIT::BelowResourceFloor) { run_split(resource_gate: gate) }
    assert_includes err.message, "--remote"
  end

  def test_the_split_modes_skip_the_gate
    gate = -> { raise "the gate must not run" }
    generate_only(resource_gate: gate)
    run_split(remote_task: true, resource_gate: gate)
  end

  def test_an_ok_gate_lets_the_render_through
    ran = false
    gate = -> { ran = true && GateResult.new({ ok: true, notes: [] }, 0) }
    run_split(resource_gate: gate)
    assert ran
  end

  def test_the_walkthrough_render_op_is_in_the_floors_file
    floors = ResourceGate::Floors.new(platform: "darwin", repo_file: File.expand_path("../config/resource_floors.yml", __dir__), user_file: nil, env: {})
    assert_equal({ ram_mb: 4096.0, disk_gb: 15.0 }, floors.op("walkthrough_render"))
    linux = ResourceGate::Floors.new(platform: "linux", repo_file: File.expand_path("../config/resource_floors.yml", __dir__), user_file: nil, env: {})
    assert_equal({ ram_mb: 4096.0, disk_gb: 10.0 }, linux.op("walkthrough_render"))
    assert_nil linux.op("unknown")
  end

  def test_the_gate_applies_the_op_floor_to_a_small_machine
    floors = ResourceGate::Floors.new(platform: "linux", repo_file: File.expand_path("../config/resource_floors.yml", __dir__), user_file: nil, env: {})
    mem = Struct.new(:mb) { def read = { available_mb: mb, total_mb: 16_384, pressure_normal: nil } }
    disk = Struct.new(:gb) { def free_gb(_path) = gb }
    gate = ->(mb, gb) { ResourceGate::Gate.new(project: @root, floors: floors, mem: mem.new(mb), disk: disk.new(gb), platform: "linux") }
    batch = [ [ { op: "walkthrough_render", count: 1 } ] ]
    refute gate.call(3000, 100.0).check(batches: batch).json[:ok]
    assert gate.call(8000, 100.0).check(batches: batch).json[:ok]
    refute gate.call(8000, 12.0).check(batches: batch).json[:ok]
  end

  # -- CLI ----------------------------------------------------------------------------

  def cli(*args, env: {})
    script = File.expand_path("../scripts/walkthrough_render.rb", __dir__)
    out, status = Open3.capture2e(env, RbConfig.ruby, script, @root, *args, chdir: File.expand_path("..", __dir__))
    [ out, status.exitstatus ]
  end

  def test_cli_below_the_floor_exits_3_naming_remote
    out, code = cli("--no-roast", env: { "CF_FLOOR_RAM_MB" => "100000000" })
    assert_equal 3, code, out
    assert_includes out, "--remote"
  end

  def test_cli_remote_without_a_launcher_exits_2
    skip "render_box.rb is installed" if File.file?(File.expand_path("../scripts/render_box.rb", __dir__))
    out, code = cli("--remote")
    assert_equal 2, code
    assert_includes out, "render box launcher not installed"
    refute File.file?(File.join(@root, ".cache", "remote-inputs.json")), "nothing was generated or spent"
  end

  def test_cli_split_flags_are_exclusive
    out, code = cli("--generate-only", "--remote-task")
    assert_equal 2, code
    assert_includes out, "exclusive"
  end

  def test_cli_remote_task_with_nothing_cached_exits_4
    out, code = cli("--remote-task")
    assert_equal 4, code, out
    assert_includes out, "paid"
  end
end
