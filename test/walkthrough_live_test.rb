# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require_relative "../scripts/walkthrough_render"

# Live scenes (screen.url): schema validation, cache keying, browser option
# passthrough, session sourcing in the render, and env-value masking.
class WalkthroughLiveTest < Minitest::Test
  Status = Struct.new(:ok) do
    def success? = ok
  end
  SECRET = "s3cret-#{SecureRandom.hex(6)}".freeze
  LOUDNORM_OUT = "{\n \"input_i\" : \"-20.0\", \"input_tp\" : \"-2.0\", \"input_lra\" : \"5.0\",\n" \
                 " \"input_thresh\" : \"-30.0\", \"target_offset\" : \"0.1\"\n}\n"

  def setup
    @root = Dir.mktmpdir
    @old_env = ENV.to_h.slice("APP_PASSWORD", "APP_EMAIL")
    ENV["APP_PASSWORD"] = SECRET
    ENV["APP_EMAIL"] = "member@example.test"
    @calls = Hash.new { |h, k| h[k] = [] }
  end

  def teardown
    @old_env.each { |k, v| ENV[k] = v }
    %w[APP_PASSWORD APP_EMAIL].each { |k| ENV.delete(k) unless @old_env.key?(k) }
    FileUtils.rm_rf(@root)
  end

  def persona(url = "https://app.localhost/login")
    { "login" => { "url" => url, "success_selector" => "#dashboard",
                   "steps" => [ { "type" => "fill", "selector" => "#email", "env" => "APP_EMAIL" },
                                { "type" => "fill", "selector" => "#password", "env" => "APP_PASSWORD" },
                                { "type" => "click", "selector" => "button[type=submit]" },
                                { "type" => "wait", "selector" => "#dashboard" } ] } }
  end

  def live(id, order, extra = {})
    { "id" => id, "order" => order, "title" => id, "screen" => { "url" => "https://app.localhost/#{id}" },
      "narration" => { "text" => "Scene #{id} speaks.", "measured_ms" => 0 },
      "assumptions" => [ { "id" => "A-0#{order}", "text" => "x" } ],
      "wait" => { "until" => "domcontentloaded", "selector" => "main", "settle_ms" => 200 },
      "timing" => { "min_ms" => 1000, "pad_ms" => 200 } }.merge(extra)
  end

  def board(scenes = nil)
    b = { "schema_version" => 1, "slug" => "demo", "title" => "Demo", "fps" => 30,
      "viewport" => { "w" => 640, "h" => 360, "dpr" => 1 },
      "voice" => { "voice_id" => "v1", "model" => "eleven_multilingual_v2", "output_format" => "mp3_44100_128" },
      "music" => nil,
      "browser" => { "add_hosts" => [ "app.localhost:172.17.0.1" ], "network" => "app-net", "ignore_https_errors" => true },
      "personas" => { "member" => persona, "admin" => persona },
      "scenes" => scenes || [
        live("sign-in", 1, "interactions" => [
          { "t_ms" => 0, "op" => "type", "target" => "#email", "text" => "member@example.test" },
          { "t_ms" => 800, "op" => "type", "target" => "#password", "env" => "APP_PASSWORD" },
          { "t_ms" => 1600, "op" => "click", "target" => "button[type=submit]" }
        ]),
        live("dashboard", 2, "session_from_scene" => "sign-in",
                             "storage" => { "clear" => [ "sessionStorage" ], "set" => { "localStorage" => { "tour" => "on" } } }),
        live("inbox", 3, "persona" => "member", "interactions" => [ { "t_ms" => 0, "op" => "scroll", "target" => "#inbox" } ]),
        live("reports", 4, "persona" => "member"),
        live("admin", 5, "persona" => "admin"),
        live("landing", 6, "persona" => nil)
      ] }
    b.merge("story" => story_for(b["scenes"]))
  end

  # The first scene is the before, the second the turn, the rest the after.
  def story_for(scenes)
    ids = scenes.map { |sc| sc["id"] }
    { "hero" => "a member", "audience" => "members",
      "before" => { "state" => "signed out", "scenes" => ids.first(1) },
      "turn" => { "moment" => "signs in", "scenes" => ids[1, 1] },
      "after" => { "outcomes" => [ "sees the app" ], "scenes" => ids.drop(2) } }
  end

  def errors_for(b) = WalkthroughStoryboard.validate(b)

  MAILTO = "mailto:sales@example.test?cc=ops%40example.test&subject=Placement%20inquiry&body=Name%3A%0ANotes%3A%0A"

  def compose_scene(id, order, spec, extra = {})
    { "id" => id, "order" => order, "title" => id, "kind" => "compose", "compose" => spec,
      "narration" => { "text" => "Scene #{id} speaks.", "measured_ms" => 0 },
      "assumptions" => [ { "id" => "A-0#{order}", "text" => "x" } ], "timing" => { "min_ms" => 1000, "pad_ms" => 200 } }.merge(extra)
  end

  def device_board
    board([
      live("contact", 1, "persona" => "member", "devices" => %w[desktop phone], "layout" => "side_by_side",
                         "interactions" => { "desktop" => [ { "t_ms" => 0, "op" => "click", "target" => "#email-us" } ],
                                             "phone" => [ { "t_ms" => 0, "op" => "click", "target" => "#menu" } ] }),
      live("mobile", 2, "session_from_scene" => "contact", "devices" => [ "phone" ]),
      compose_scene("mail", 3, { "from_scene" => "contact" },
                    "interactions" => [ { "t_ms" => 0, "op" => "type", "target" => "#body", "text" => "Hi" },
                                        { "t_ms" => 600, "op" => "click", "target" => "#send" } ]),
      compose_scene("text", 4, { "channel" => "sms", "to" => "+15550100", "body" => "On my way" }, "devices" => [ "phone" ])
    ]).merge("phone" => { "w" => 390, "h" => 844, "dpr" => 2 })
  end

  def test_mask_deep_masks_strings_not_serialized_json
    [ 's3cr"et', 'back\\slash', "new\nline", "true", "1" ].each do |secret|
      secrets = WalkthroughLive::Secrets.new([ "S" ], env: { "S" => secret })
      out = secrets.mask_deep({ "detail" => "x #{secret} y", "live" => true, "n" => 1, "list" => [ secret ] })
      assert_equal({ "detail" => "x #{WalkthroughLive::MASK} y", "live" => true, "n" => 1, "list" => [ WalkthroughLive::MASK ] }, out, secret)
    end
  end

  def test_devices_layouts_and_compose_validate
    assert_empty errors_for(device_board)
    b = device_board
    b["scenes"][0]["interactions"]["tablet"] = []
    b["scenes"][1]["device"] = "phone"
    b["scenes"][2]["compose"] = { "from_scene" => "text" }
    b["scenes"][3]["layout"] = "side_by_side"
    errs = errors_for(b)
    [ "interactions name devices the scene does not film: tablet", "device is replaced by devices",
      "compose.from_scene text must be an earlier", "side_by_side needs" ].each { |want| assert(errs.any? { |e| e.include?(want) }, "#{want}: #{errs}") }
    proto = live("proto", 1, "screen" => { "html" => "screens/a.html" }, "devices" => [ "phone" ])
    assert(errors_for(board([ proto ])).any? { |e| e.include?("devices needs a screen.url") })
  end

  def test_after_line_types_at_a_template_line
    b = device_board
    mail = b["scenes"][2]
    mail["interactions"][0]["after_line"] = "Name:"
    assert_empty errors_for(b)
    step = jobs(b, mail).first["plan"].find { |st| st["type"] }
    assert_equal "Name:", step["type"]["after_line"]
    assert_includes WalkthroughLive.capture_module(b, mail, jobs: [], session: nil), "if (ev.after_line) await page.$eval(ev.target"
    mail["interactions"][1]["after_line"] = "x"
    assert(errors_for(b).any? { |e| e.include?("volatile apply only to a type op") })
    proto = live("proto", 1, "screen" => { "html" => "screens/a.html" },
                             "interactions" => [ { "t_ms" => 0, "op" => "type", "target" => "#b", "text" => "x", "after_line" => "A" } ])
    assert(errors_for(board([ proto ])).any? { |e| e.include?("after_line needs a live or compose scene") })
  end

  def test_side_by_side_runs_both_devices_in_parallel
    b = device_board
    js = WalkthroughLive.capture_module(b, b["scenes"][0], jobs: jobs(b, b["scenes"][0]), session: nil)
    assert_includes js, "Promise.all"
    assert_includes js, '"name":"phone"'
    assert_includes js, '"mobile":true'
    assert_includes js, "touchscreen.tap"
    assert_includes js, "isMobile: !!dev.mobile"
    phone = jobs(b, b["scenes"][0]).last
    assert_equal "#menu", phone["plan"].find { |st| st["click"] }["click"]
    assert_equal "phone side_by_side", phone["group"]
    mail = jobs(b, b["scenes"][3]).first
    assert_nil mail["url"]
  end

  def test_compose_keys_on_its_source_scene
    b = device_board
    base = key(b, "mail")
    b["scenes"][0]["screen"]["url"] = "https://app.localhost/other"
    refute_equal base, key(b, "mail")
    c = device_board
    c["scenes"][3]["compose"]["body"] = "Late"
    refute_equal key(device_board, "text"), key(c, "text")
  end

  def test_render_fills_compose_from_the_caught_link
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(device_board))
    render
    assert_equal %w[contact mobile mail text] * 2, shots, "the silent cut, then the narrated draft"
    mail, text = @calls[:compose]
    assert_equal [ "email", [ "ops@example.test" ], "Placement inquiry", "Name:\nNotes:\n" ], mail.values_at("channel", "cc", "subject", "body")
    assert_equal({ "channel" => "sms", "to" => [ "+15550100" ], "body" => "On my way" }, text)
    links = JSON.parse(File.read(Dir[File.join(@root, ".cache", "frames", "*", "links.json")].find { |f| File.read(f).include?("mailto") }))
    assert_equal MAILTO, links.first["href"]
  end

  # -- schema ---------------------------------------------------------------

  def test_good_live_board_validates
    assert_empty errors_for(board)
  end

  def test_login_is_never_required
    assert_empty errors_for(board([ live("landing", 1) ]).merge("personas" => nil))
  end

  def test_fill_step_without_env_is_rejected
    b = board
    b["personas"]["member"]["login"]["steps"][1].delete("env")
    assert(errors_for(b).any? { |e| e.include?("fill needs env") })
  end

  def test_literal_credential_is_rejected
    b = board
    b["personas"]["member"]["login"]["steps"][1]["password"] = "hunter2"
    b["personas"]["admin"]["login"]["steps"][0]["value"] = "a@example.test"
    errs = errors_for(b)
    assert(errs.any? { |e| e.include?("member") && e.include?("password is a literal credential") })
    assert(errs.any? { |e| e.include?("admin") && e.include?("value is a literal credential") })
  end

  def test_screen_with_both_url_and_html_is_rejected
    b = board
    b["scenes"][0]["screen"]["html"] = "screens/a.html"
    assert_includes errors_for(b), 'scene "sign-in": screen takes exactly one of html or url'
  end

  def test_type_takes_exactly_one_of_text_or_env
    b = board
    b["scenes"][0]["interactions"][1]["text"] = "x"
    assert(errors_for(b).any? { |e| e.include?("exactly one of text or env") })
  end

  def test_live_scene_rules
    b = board
    b["scenes"][1]["session_from_scene"] = "admin"
    b["scenes"][2]["persona"] = "nobody"
    b["scenes"][3]["wait"] = { "until" => "networkidle0" }
    b["scenes"][4]["store"] = { "seed" => "data/seed.json" }
    b["scenes"][5]["storage"] = { "set" => { "cookies" => {} } }
    b["browser"]["network"] = "none"
    errs = errors_for(b)
    [ "session_from_scene admin must be an earlier scene", "persona \"nobody\" is not in the top-level personas",
      "wait.until must be one of domcontentloaded, load", "a live scene has no store", "storage.set maps",
      "browser.network must not be none" ].each { |want| assert(errs.any? { |e| e.include?(want) }, want) }
  end

  def test_live_only_fields_on_a_prototype_scene_are_rejected
    proto = live("proto", 1, "screen" => { "html" => "screens/a.html" }, "persona" => "member",
                             "interactions" => [ { "t_ms" => 0, "op" => "type", "target" => "#p", "env" => "APP_PASSWORD" } ])
    errs = errors_for(board([ proto ]))
    assert(errs.any? { |e| e.include?("persona needs a screen.url") })
    assert(errs.any? { |e| e.include?("env typing needs a screen.url") })
  end

  # -- keys -----------------------------------------------------------------

  def key(b, id, memo = {}) = WalkthroughLive.prepare(b, b["scenes"].find { |s| s["id"] == id }, @root, memo)[:key]

  def test_cache_key_covers_url_persona_steps_viewport_and_parent
    base = key(board, "inbox")
    changes = {
      url: ->(b) { b["scenes"][2]["screen"]["url"] = "https://app.localhost/other" },
      persona: ->(b) { b["scenes"][2]["persona"] = "admin" },
      steps: ->(b) { b["scenes"][2]["interactions"][0]["target"] = "#archive" },
      viewport: ->(b) { b["viewport"]["w"] = 1280 },
      login: ->(b) { b["personas"]["member"]["login"]["success_selector"] = "#home" }
    }
    changes.each do |name, change|
      b = board
      change.call(b)
      refute_equal base, key(b, "inbox"), "#{name} re-keys the scene"
    end
    b = board
    b["scenes"][0]["screen"]["url"] = "https://app.localhost/sign-in-v2"
    refute_equal key(board, "dashboard"), key(b, "dashboard"), "a session parent re-keys its dependents"
  end

  def test_cache_key_ignores_env_values
    before = key(board, "sign-in")
    ENV["APP_PASSWORD"] = "another"
    assert_equal before, key(board, "sign-in")
    refute_includes JSON.generate(WalkthroughStoryboard.recompute_keys(board, @root)), SECRET
  end

  # A fresh signup email per take, typed as volatile text, re-keys neither
  # its own scene nor the scenes that start from its session.
  def test_volatile_typed_text_stays_out_of_the_key
    typed = ->(text, extra = {}) do
      b = board
      b["scenes"][0]["interactions"] = [ { "t_ms" => 0, "op" => "type", "target" => "#email", "text" => text }.merge(extra) ]
      b
    end
    a = typed.call("take1@example.com", "volatile" => true)
    b = typed.call("take2@example.com", "volatile" => true)
    assert_empty errors_for(a)
    assert_equal key(a, "sign-in"), key(b, "sign-in")
    assert_equal key(a, "dashboard"), key(b, "dashboard")
    refute_equal key(typed.call("take1@example.com"), "dashboard"), key(typed.call("take2@example.com"), "dashboard")
    bad = typed.call("x", "volatile" => "yes")
    assert(errors_for(bad).any? { |e| e.include?("volatile must be true") })
  end

  # -- passthrough ----------------------------------------------------------

  def test_add_hosts_reach_the_browserless_container
    argv = ChangeDocker.browserless_command("cf-change-bl-x", "app-net", 1234, "tok", [ "app.localhost:10.0.0.5" ])
    assert_includes argv.each_cons(2).to_a, [ "--network", "app-net" ]
    assert_includes argv.each_cons(2).to_a, [ "--add-host", "app.localhost:10.0.0.5" ]
  end

  def test_capture_module_waits_seeds_and_ignores_https_errors
    b = board
    js = WalkthroughLive.capture_module(b, b["scenes"][1], jobs: jobs(b, b["scenes"][1]), session: nil)
    assert_includes js, "Security.setIgnoreCertificateErrors"
    assert_includes js, 'waitUntil: "domcontentloaded"'
    assert_includes js, 'waitForSelector("main", { timeout: 10000 })'
    assert_includes js, "await sleep(200)"
    assert_includes js, '"tour":"on"'
    assert_operator js.index("evaluateOnNewDocument"), :<, js.index("page.goto")
    refute_includes js, "networkidle"
    assert_includes js, 'st.pos = await need(ev.target, "click")'
    assert_includes js, "if (!to) throw new Error(`${what} target not found: ${sel}`);"
    b["browser"]["ignore_https_errors"] = false
    refute_includes WalkthroughLive.capture_module(b, b["scenes"][1], jobs: [], session: nil), "setIgnoreCertificateErrors"
  end

  # Extra request headers: per board under browser.headers, per scene under
  # headers (the scene wins on a name, case-insensitively). They reach the
  # page before the first navigation and re-key the scene; values stay out of
  # every error and log line.
  def test_extra_headers_merge_and_reach_the_page_before_navigation
    b = board
    b["browser"]["headers"] = { "Accept-Encoding" => "gzip", "X-Board" => "b" }
    scene = b["scenes"][1].merge("headers" => { "accept-encoding" => "identity", "X-Scene" => "s" })
    assert_equal({ "X-Board" => "b", "accept-encoding" => "identity", "X-Scene" => "s" }, WalkthroughLive.headers(b, scene))
    js = WalkthroughLive.capture_module(b, scene, jobs: jobs(b, scene), session: nil)
    assert_includes js, "if (job.headers) await page.setExtraHTTPHeaders(job.headers);"
    assert_operator js.index("setExtraHTTPHeaders"), :<, js.index("page.goto(job.url")
    assert_includes js, '"headers":{"X-Board":"b","accept-encoding":"identity","X-Scene":"s"}'
    assert_includes WalkthroughLive.login_module(b, b["personas"]["member"], { "APP_EMAIL" => "e", "APP_PASSWORD" => "p" }),
                    'setExtraHTTPHeaders({"Accept-Encoding":"gzip","X-Board":"b"})'
    refute_equal WalkthroughLive.frames_key(b, b["scenes"][1]), WalkthroughLive.frames_key(b, scene), "headers re-key the scene"
    plain = board
    assert_equal WalkthroughLive.frames_key(plain, plain["scenes"][1]), WalkthroughLive.frames_key(plain, plain["scenes"][1].merge("headers" => {})),
                 "no headers keep the existing key"
  end

  def test_header_names_are_validated_and_values_never_echoed
    b = board
    b["browser"]["headers"] = { "Bad Name" => "hidden-board-value", "X-Ok" => "line\r\nbreak-hidden" }
    b["scenes"][1]["headers"] = { "X-Ok" => 7, "Host" => "hidden-host" }
    b["scenes"][2]["headers"] = "nope"
    errs = errors_for(b)
    assert(errs.any? { |e| e.include?("browser.headers name \"Bad Name\" is not a valid header name") }, errs.inspect)
    assert(errs.any? { |e| e.include?("browser.headers \"X-Ok\" value must be a single-line string") }, errs.inspect)
    assert(errs.any? { |e| e.include?("headers \"X-Ok\" value must be a single-line string") }, errs.inspect)
    assert(errs.any? { |e| e.include?("headers \"Host\" is managed by the browser") }, errs.inspect)
    assert(errs.any? { |e| e.include?("headers must be an object") }, errs.inspect)
    refute_match(/hidden/, errs.join("\n"))
    proto = { "id" => "p", "order" => 9, "title" => "p", "screen" => { "html" => "screens/p.html" }, "headers" => { "X-A" => "1" } }
    assert(errors_for(board([ proto ])).any? { |e| e.include?("headers needs a screen.url") })
  end

  # One navigate run is one page, so it cannot switch headers at the cut.
  def test_a_navigate_pair_needs_the_same_headers
    b = board
    b["scenes"][0]["interactions"] = [ { "t_ms" => 1600, "op" => "tap", "target" => "#go", "navigate" => true } ]
    b["scenes"][1]["headers"] = { "X-Next" => "hidden-next" }
    errs = errors_for(b)
    assert(errs.any? { |e| e.include?("a navigate pair films one page, so the next scene's headers must match") }, errs.inspect)
    refute_match(/hidden-next/, errs.join("\n"))
  end

  def test_header_values_are_masked_in_capture_errors
    b = board
    b["browser"]["headers"] = { "Authorization" => "Bearer hidden-token-123" }
    failing = Object.new
    def failing.run_function(*, **) = raise(StandardError, "upstream said Bearer hidden-token-123 was rejected")
    err = assert_raises(WalkthroughLive::CaptureError) do
      WalkthroughLive.capture(session: failing, board: b, scene: b["scenes"][1], out_dir: @root,
                              secrets: WalkthroughLive::Secrets.new([]))
    end
    refute_includes err.message, "hidden-token-123"
  end

  def test_live_scroll_keeps_the_shared_scroll_semantics
    variants = { { "target" => "#inbox" } => { "target" => "#inbox" },
                 { "target" => "#inbox", "dy" => 240 } => { "target" => "#inbox", "dy" => 240 },
                 { "target" => "#inbox", "dx" => -80 } => { "target" => "#inbox", "dx" => -80 },
                 { "target" => "#inbox", "dx" => 10, "dy" => 20 } => { "target" => "#inbox", "dx" => 10, "dy" => 20 } }
    variants.each do |op, want|
      b = board
      scene = b["scenes"][2]
      scene["interactions"] = [ { "t_ms" => 0, "op" => "scroll" }.merge(op) ]
      assert_empty errors_for(b)
      assert_equal want, jobs(b, scene).first["plan"].first["scroll"], op.inspect
    end
    js = WalkthroughLive.capture_module(board, board["scenes"][2], jobs: [], session: nil)
    assert_includes js, "el.scrollBy({ left: s.dx || 0, top: s.dy || 0"
  end

  def jobs(b, scene)
    secrets = WalkthroughLive::Secrets.new([])
    WalkthroughDevice.specs(b, scene).map { |spec| WalkthroughLive.job(b, scene, spec, secrets, compose: nil, shots: true) }
  end

  # -- render ---------------------------------------------------------------

  def providers
    { tts: lambda do |**kw|
      key = ElevenLabs.audio_key(**kw.slice(:text, :voice_id, :model, :output_format, :settings))
      WalkthroughCache.fetch(kw[:cache_root], :audio, key, "mp3") do |tmp|
        File.binwrite(tmp, "mp3")
        chars = kw[:text].chars
        File.write(WalkthroughCache.path(kw[:cache_root], :audio, key, "alignment.json"),
                   JSON.generate("characters" => chars, "character_start_times_seconds" => chars.each_index.map { |i| i * 0.05 },
                                 "character_end_times_seconds" => chars.each_index.map { |i| (i + 1) * 0.05 }))
      end
      { measured_ms: kw[:text].length * 50 }
    end,
      browser: ->(&_blk) { flunk "a live board opens no offline prototype browser" },
      live_browser: lambda do |opts, &blk|
        @calls[:live_browser] << opts
        blk.call(:session)
      end,
      live_login: lambda do |**kw|
        @calls[:login] << (kw[:persona].equal?(kw[:board]["personas"]["admin"]) ? "admin" : "member")
        { "cookies" => [ { "name" => "sid", "value" => "v" } ], "origins" => {} }
      end,
      live_capture: lambda do |**kw|
        @calls[:capture] << [ kw[:scene]["id"], kw[:out_dir] ? :shots : :replay, kw[:browser_session] && kw[:browser_session]["from"] ]
        @calls[:compose] << kw[:compose] if kw[:compose]
        typed = WalkthroughLive.resolve_interactions(WalkthroughLive.all_interactions(kw[:scene]), kw[:secrets]).filter_map { |op| op["text"] }.join
        if kw[:out_dir]
          result = { "frames" => [ Base64.strict_encode64("jpg#{@takes = @takes.to_i + 1}") ], "ticks" => [ 0 ], "cursor" => [ { "x" => 1, "y" => 2, "down" => false } ],
                     "lint" => [ { "rule" => "text-clipped", "target" => "#password", "detail" => "value #{typed}" } ],
                     "links" => kw[:scene]["id"] == "contact" ? [ MAILTO ] : [] }
          WalkthroughLive::SceneWriter.new(board: kw[:board], scene: kw[:scene], secrets: kw[:secrets], docker: kw[:docker], work: kw[:work])
                                      .write(WalkthroughDevice.devices(kw[:scene]).map { |d| result.merge("name" => d) }, kw[:out_dir])
        end
        { "cookies" => [], "origins" => {}, "from" => kw[:scene]["id"] }
      end,
      # The disk preflight never depends on the machine running the tests.
      free_bytes: ->(_root) { 1 << 50 },
      vm_free_bytes: -> { 1 << 50 },
      docker: lambda do |argv|
        @calls[:docker] << argv
        if argv.include?("-buildconf") then [ "--enable-libass --enable-libx264", Status.new(true) ]
        elsif argv.include?("null") then [ LOUDNORM_OUT, Status.new(true) ]
        elsif argv.last.end_with?("%06d.png")
          File.binwrite(File.join(File.dirname(argv.last.sub(%r{\A/work/}, "#{@root}/")), "000001.png"), "png#{@takes}")
          [ "", Status.new(true) ]
        else
          File.binwrite(argv.last.sub(%r{\A/work/}, "#{@root}/"), "mp4")
          [ "", Status.new(true) ]
        end
      end }
  end

  def render(**opts)
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(board)) unless File.file?(File.join(@root, "storyboard.json"))
    @log = StringIO.new
    WalkthroughRender::Run.new(@root, **{ providers: providers, out: @log, gates: { roast: false, allow_ux: true } }.merge(opts)).call
  end

  def pass2s = Array(@calls[:docker]).select { |a| !a.include?("ebur128=peak=true") && a.any? { |x| x.to_s.end_with?("walkthrough.mp4") } }

  def shots = @calls[:capture].select { |c| c[1] == :shots }.map(&:first)

  def test_a_scene_taking_its_session_from_a_pending_scene_is_a_placeholder_too
    b = board
    b["scenes"].find { |sc| sc["id"] == "sign-in" }["pending"] = { "reason" => "not deployed" }
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(b))
    cards = []
    card = lambda do |**kw|
      cards << kw[:label]
      FileUtils.mkdir_p(kw[:out_dir])
      File.binwrite(File.join(kw[:out_dir], "000001.png"), "png")
      File.write(File.join(kw[:out_dir], "cursor.json"), "[]")
    end
    result = render(providers: providers.merge(browser: ->(&blk) { blk.call(:session) }, capture: card,
                                               lint: ->(**kw) { PrototypeUxLint.scene_report(kw[:label], []) }))
    assert_equal %w[sign-in dashboard] * 2, cards, "both placeholder cards are prototype pages, in each cut"
    reasons = result[:deliverable][:entry]["placeholders"]
    assert_equal "not deployed", reasons["sign-in"]
    assert_equal "needs scene sign-in, not deployed", reasons["dashboard"]
    refute_includes shots, "dashboard"
    saved = JSON.parse(File.read(File.join(@root, "storyboard.json")))["scenes"].find { |sc| sc["id"] == "dashboard" }
    assert_equal "sign-in", saved["session_from_scene"], "a blocked scene is written back as authored"
    refute saved.key?("pending")
  end

  def test_render_sources_sessions_and_caches_live_scenes
    render
    assert_equal [ board["browser"] ] * 2, @calls[:live_browser], "browser options reach the live container (silent cut and draft)"
    assert_equal %w[member admin] * 2, @calls[:login], "one login per persona per cut, reused across its scenes"
    assert_equal %w[sign-in dashboard inbox reports admin landing] * 2, shots, "the silent cut, then the draft"
    assert_equal "sign-in", @calls[:capture].find { |c| c[0] == "dashboard" }[2], "session_from_scene hands the end session on"
    assert_nil @calls[:capture].find { |c| c[0] == "landing" }[2], "persona null starts logged out"
    refute(@calls[:docker].any? { |a| a.include?("%06d.jpg") && !a.each_cons(2).include?([ "--network", "none" ]) })

    @calls.clear
    render
    assert_empty @calls[:capture], "live scenes are cached by key"
    assert_empty pass2s, "an unchanged capture reuses the cached render"

    render(scene: "sign-in")
    assert_equal %w[sign-in dashboard], shots, "--scene recaptures the scene and its session dependents"
    assert_equal 1, pass2s.size, "new captured frames reassemble despite an unchanged manifest"

    @calls.clear
    render(scene: "dashboard")
    assert_equal [ [ "sign-in", :replay, nil ], [ "dashboard", :shots, "sign-in" ] ], @calls[:capture],
                 "a cached session parent is replayed without frames"

    @calls.clear
    render(recapture: true)
    assert_equal 6, shots.size
    assert_equal 1, pass2s.size, "--recapture reassembles despite an unchanged manifest"
    assert_includes @log.string, "narrated; scenes sign-in, dashboard, inbox, reports, admin and landing refilmed\n",
                    "the summary names every scene --recapture refilmed, not only re-keyed ones"
  end

  def ten_live = (1..10).map { |i| live("s#{i}", i, "persona" => "member") }

  # A same-length narration edit leaves every frames key as it was but makes
  # paid audio pending, so the silent cut films first.
  def reword_first_scene
    b = JSON.parse(File.read(File.join(@root, "storyboard.json")))
    b["scenes"].first["narration"]["text"] = "Scene s1 speaks!"
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(b))
  end

  # --recapture films every live scene again, changed or not, in the silent
  # cut too, and each key only once per run; no cached frame is reused.
  def test_recapture_refilms_every_unchanged_live_scene
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(board(ten_live)))
    render
    old = Dir[File.join(@root, ".cache", "frames", "*", "*.jpg")].to_h { |f| [ f, File.binread(f) ] }
    reword_first_scene
    @calls.clear
    render(recapture: true)
    ids = (1..10).map { |i| "s#{i}" }
    assert_equal ids, shots, "all 10 refilmed once: the silent cut films them and the draft reuses this run's frames"
    assert_includes @log.string, "draft-03: silent; scenes s1, s2, s3, s4, s5, s6, s7, s8, s9 and s10 refilmed",
                    "the silent cut films the live app again rather than reuse old frames"
    assert_includes @log.string, "live recapture: 10 scene(s)"
    ids.each { |id| assert_includes @log.string, "  #{id} (forced by --recapture)" }
    old.each { |f, bytes| refute_equal bytes, File.binread(f), "#{f.delete_prefix(@root)} reused a cached frame" if File.file?(f) }
  end

  # Without the flag only a changed scene films again.
  def test_without_recapture_only_changed_scenes_refilm
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(board(ten_live)))
    render
    b = JSON.parse(File.read(File.join(@root, "storyboard.json")))
    b["scenes"][2]["screen"]["url"] = "https://app.localhost/s3-v2"
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(b))
    reword_first_scene
    @calls.clear
    render
    assert_equal %w[s3], shots
    assert_includes @log.string, "live recapture: 1 scene(s)"
    assert_includes @log.string, "s3 (changed: live)"
  end

  # Before filming, the render names each live scene it will recapture and
  # the key input that moved; an unchanged film prints no notice.
  def test_recapture_notice_names_the_changed_input
    render
    assert_includes @log.string, "landing (no earlier capture on record)"
    render
    refute_includes @log.string, "live recapture:"
    b = JSON.parse(File.read(File.join(@root, "storyboard.json")))
    b["scenes"].find { |sc| sc["id"] == "sign-in" }["screen"]["url"] = "https://app.localhost/sign-in-v2"
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(b))
    render
    assert_includes @log.string, "sign-in (changed: live)"
    assert_includes @log.string, "dashboard (changed: session_from)"
    refute_includes @log.string, "inbox ("
  end

  # A narration edit can change a cached live scene's duration only once
  # audio is resolved; the recapture is still announced before filming.
  def test_recapture_notice_covers_a_timing_change_from_narration
    render
    b = JSON.parse(File.read(File.join(@root, "storyboard.json")))
    b["scenes"].find { |sc| sc["id"] == "landing" }["narration"]["text"] = "A much longer line for the landing scene, " * 8
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(b))
    render
    assert_includes @log.string, "landing: capturing"
    assert_match(/landing \(changed: [^)]*duration_ms/, @log.string)
  end

  def test_a_cached_word_anchored_scene_reports_no_recapture
    b = board
    b["scenes"].find { |sc| sc["id"] == "inbox" }["interactions"] << { "at" => { "word" => "inbox" }, "op" => "click", "target" => "#archive" }
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(b))
    render
    render
    refute_includes @log.string, "live recapture:"
  end

  def test_a_session_child_of_a_word_anchored_scene_reports_no_recapture
    b = board
    b["scenes"].find { |sc| sc["id"] == "inbox" }["interactions"] << { "at" => { "word" => "inbox" }, "op" => "click", "target" => "#archive" }
    reports = b["scenes"].find { |sc| sc["id"] == "reports" }
    reports.delete("persona")
    reports["session_from_scene"] = "inbox"
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(b))
    render
    render
    refute_includes @log.string, "live recapture:"
  end

  # The silent cut names an anchored scene before it films it.
  def test_the_silent_cut_announces_before_it_films
    b = board
    b["scenes"].find { |sc| sc["id"] == "inbox" }["interactions"] << { "at" => { "word" => "inbox" }, "op" => "click", "target" => "#archive" }
    File.write(File.join(@root, "storyboard.json"), JSON.pretty_generate(b))
    render
    log = @log.string
    assert_operator log.index("inbox (no earlier capture on record)"), :<, log.index("inbox: capturing")
  end

  def test_secret_never_reaches_a_written_artifact
    render
    files = Dir.glob(File.join(@root, "**", "*"), File::FNM_DOTMATCH).select { |f| File.file?(f) }
    assert(files.any? { |f| f.end_with?("ux-lint.json") })
    files.each { |f| refute_includes File.binread(f), SECRET.b, "#{f.delete_prefix(@root)} holds the secret" }
    refute_includes @log.string, SECRET
    lint = JSON.parse(File.read(Dir[File.join(@root, ".cache", "frames", "*", "ux-lint.json")].min))
    refute_nil lint
  end

  def test_logs_and_errors_are_masked
    run = WalkthroughRender::Run.new(@root, board: board, providers: providers, out: (log = StringIO.new))
    run.say("typed #{SECRET}")
    assert_equal "typed [masked]\n", log.string
    secrets = WalkthroughLive::Secrets.new(%w[APP_PASSWORD])
    err = assert_raises(WalkthroughLive::CaptureError) { WalkthroughLive.guard(secrets) { raise "page said #{SECRET}" } }
    refute_includes err.message, SECRET
    assert_raises(WalkthroughLive::MissingEnvError) { WalkthroughLive::Secrets.new(%w[UNSET_VAR_X]).fetch("UNSET_VAR_X") }
  end

  def test_scene_writer_feeds_composite_inputs_in_layout_rect_order
    secrets = Object.new.tap { |o| o.define_singleton_method(:mask_deep) { |v| v } }
    [ %w[desktop phone], %w[phone desktop], %w[phone], %w[desktop] ].each do |devices|
      Dir.mktmpdir do |work|
        argvs = []
        docker = ->(argv) { argvs << argv; [ "", Status.new(true) ] }
        scene = { "id" => "s", "devices" => devices, "layout" => devices.size > 1 ? "side-by-side" : "single" }
        runs = devices.map do |d|
          { "name" => d, "frames" => [ Base64.strict_encode64("j") ], "ticks" => [ 0 ], "links" => [], "lint" => [],
            "cursor" => [ { "x" => 1, "y" => 2, "down" => false } ] }
        end
        WalkthroughLive::SceneWriter.new(board: {}, scene: scene, secrets: secrets, docker: docker, work: work).write(runs, File.join(work, "out"))
        inputs = argvs.first.each_cons(2).select { |a, _| a == "-i" }.map { |_, v| v.split("/")[-2] }
        assert_equal WalkthroughDevice.layout({}, scene).rects.map(&:name), inputs, "order for #{devices.inspect}"
      end
    end
  end

  # A zoomed scene is composited on its 1.5x stage, so the camera crops it
  # without scaling up; the cursor track stays in canvas px.
  def test_scene_writer_composites_on_the_zoomed_stage
    secrets = Object.new.tap { |o| o.define_singleton_method(:mask_deep) { |v| v } }
    Dir.mktmpdir do |work|
      argvs = []
      docker = ->(argv) { argvs << argv; [ "", Status.new(true) ] }
      scene = { "id" => "s", "camera" => { "zoom" => 1.5 } }
      runs = [ { "name" => "desktop", "frames" => [ Base64.strict_encode64("j") ], "ticks" => [ 0 ], "links" => [], "lint" => [],
                 "cursor" => [ { "x" => 100, "y" => 200, "down" => false } ] } ]
      WalkthroughLive::SceneWriter.new(board: {}, scene: scene, secrets: secrets, docker: docker, work: work).write(runs, File.join(work, "out"))
      assert_includes argvs.first.join(" "), "scale=2880:1620:flags=lanczos"
      assert_equal [ 100.0, 200.0 ], JSON.parse(File.read(File.join(work, "out", "cursor.json"))).first.values_at("x", "y")
    end
  end

  # cursor: false never composites the arrow, not even at its canvas-centre
  # start: every cursor.json point is off canvas.
  def test_scene_writer_hides_the_cursor_when_the_scene_says_so
    secrets = Object.new.tap { |o| o.define_singleton_method(:mask_deep) { |v| v } }
    Dir.mktmpdir do |work|
      docker = ->(_argv) { [ "", Status.new(true) ] }
      scene = { "id" => "s", "cursor" => false }
      runs = [ { "name" => "desktop", "frames" => [ Base64.strict_encode64("j") ] * 2, "ticks" => [ 0, 1 ], "links" => [], "lint" => [],
                 "cursor" => [ { "x" => 640, "y" => 360, "down" => false }, { "x" => 640, "y" => 360, "down" => true } ] } ]
      WalkthroughLive::SceneWriter.new(board: {}, scene: scene, secrets: secrets, docker: docker, work: work).write(runs, File.join(work, "out"))
      track = JSON.parse(File.read(File.join(work, "out", "cursor.json")))
      assert_equal WalkthroughDevice.hidden_path(2), track
    end
  end

  # A frame-clock run hands back PNG frames, which reach FFmpeg as a .png sequence.
  def test_scene_writer_composites_png_frames_as_png
    secrets = Object.new.tap { |o| o.define_singleton_method(:mask_deep) { |v| v } }
    Dir.mktmpdir do |work|
      argvs = []
      docker = ->(argv) { argvs << argv; [ "", Status.new(true) ] }
      png = Base64.strict_encode64("\x89PNG\r\n\x1a\nimg".b)
      runs = [ { "name" => "desktop", "frames" => [ png ], "ticks" => [ 0, 0 ], "links" => [], "lint" => [],
                 "cursor" => [ { "x" => 1, "y" => 1, "down" => false } ] * 2 } ]
      WalkthroughLive::SceneWriter.new(board: {}, scene: { "id" => "s" }, secrets: secrets, docker: docker, work: work).write(runs, File.join(work, "out"))
      assert_includes argvs.first.join(" "), "%06d.png -filter_complex"
    end
  end

  def test_cursor_false_is_live_only_and_re_keys
    b = board
    b["scenes"][2]["cursor"] = true
    assert(errors_for(b).any? { |e| e.include?("cursor must be false") })
    b = board
    b["scenes"][2]["cursor"] = false
    refute_equal key(board, "inbox"), key(b, "inbox")
    proto = live("proto", 1, "screen" => { "html" => "screens/a.html" }, "cursor" => false)
    assert(errors_for(board([ proto ])).any? { |e| e.include?("cursor needs a screen.url") })
  end

  def test_frame_clock_is_live_only_true_only_and_re_keys
    b = board
    b["scenes"][2]["frame_clock"] = false
    assert(errors_for(b).any? { |e| e.include?("frame_clock must be true") })
    b = board
    b["scenes"][2]["frame_clock"] = true
    refute(errors_for(b).any? { |e| e.include?("frame_clock") })
    refute_equal key(board, "inbox"), key(b, "inbox"), "the frame clock recaptures the scene"
    assert_equal key(board, "reports"), key(b, "reports"), "other scenes keep their keys"
    proto = live("proto", 1, "screen" => { "html" => "screens/a.html" }, "frame_clock" => true)
    assert(errors_for(board([ proto ])).any? { |e| e.include?("frame_clock needs a screen.url") })
  end

  # Under the frame clock each tick steps rAF one frame and shoots its own
  # still; the screencast never starts. Without it the capture is unchanged.
  def test_frame_clock_steps_and_shoots_every_tick
    stepped = WalkthroughLive.run_device_js(board, live("a", 1, "frame_clock" => true))
    assert_includes stepped, "const frameClock = true;"
    assert_includes stepped, BrowserlessJs::FRAME_CLOCK_JS.lines.first.chomp
    assert_includes stepped, 'await frameCall("__cfFrameStep", stepMs);'
    assert_includes stepped, "if (!frameClock) await sampler.attach(client);"
    assert_operator stepped.index('frameCall("__cfFrameStep"'), :<, stepped.index("sampler.tick();")
    assert_includes stepped, 'client.send("Page.captureScreenshot", { format: "png" })'
    plain = WalkthroughLive.run_device_js(board, live("a", 1))
    assert_includes plain, "const frameClock = false;"
    assert_includes plain, "if (frameClock) await page.evaluateOnNewDocument(frameClockJs);"
  end

  # The browser launches at the scene's capture scale (its screencast ignores
  # the emulated dpr otherwise) with grayscale text, and the page's own
  # cursor is hidden on every document, so the sprite is the only cursor.
  def test_capture_launches_at_scale_and_hides_the_page_cursor
    launches = []
    session = Object.new
    session.define_singleton_method(:run_function) do |code, launch_args: nil|
      launches << [ code, launch_args ]
      { "devices" => [ { "name" => "desktop", "session" => { "url" => "u" } } ] }
    end
    scene = { "id" => "s", "screen" => { "url" => "http://app.example.test" }, "camera" => { "zoom" => 1.5 } }
    WalkthroughLive.capture(session: session, board: {}, scene: scene, out_dir: nil, secrets: WalkthroughLive::Secrets.new([]), shots: false)
    code, args = launches.first
    assert_equal [ "--disable-lcd-text", *BrowserlessJs::DETERMINISTIC_RASTER, "--force-device-scale-factor=2" ], args
    assert_includes code, "maxWidth: Math.ceil(dev.w * dev.dpr)"
    assert_includes code, '"dpr":2'
    assert_includes code, "await page.evaluateOnNewDocument(hideCursor);"
    assert_includes code, "await page.evaluate(hideCursor);"
    assert_includes code, JSON.generate(BrowserlessJs::HIDE_CURSOR_SCRIPT)
    WalkthroughLive.capture(session: session, board: {}, scene: scene.except("camera"), out_dir: nil,
                            secrets: WalkthroughLive::Secrets.new([]), shots: false)
    assert_equal [ "--disable-lcd-text", *BrowserlessJs::DETERMINISTIC_RASTER ], launches.last.last, "an unzoomed full-bleed scene stays at dpr 1"
  end
end

class WalkthroughLiveRetryTest < Minitest::Test
  # Every variant: live login, live capture job, and mixed jobs never replay;
  # only all-built-in jobs keep the batch retry.
  # A live scene longer than the default call budget gets a call timeout
  # sized to its run plus the setup margin; a short one keeps the default.
  def test_capture_timeout_scales_with_the_scene
    short = { "id" => "s", "timing" => { "min_ms" => 5_000 } }
    assert_equal ChangeDocker::Browserless::FUNCTION_TIMEOUT_MS, WalkthroughLive.capture_timeout_ms({}, short)
    long = { "id" => "l", "timing" => { "min_ms" => 150_000 } }
    assert_equal 150_000 + WalkthroughLive::CAPTURE_MARGIN_MS, WalkthroughLive.capture_timeout_ms({}, long)
    assert_equal 300_000 + WalkthroughLive::CAPTURE_MARGIN_MS, WalkthroughLive.capture_timeout_ms({}, long, long)
  end

  # Each frame-clock tick is a screenshot, so the budget is per frame, not per second.
  def test_frame_clock_capture_is_budgeted_per_frame
    stepped = { "id" => "s", "screen" => { "url" => "https://app.localhost/s" }, "frame_clock" => true, "timing" => { "min_ms" => 10_000 } }
    frames = (10_000 / PrototypeCapture.frame_ms(30)).ceil
    assert_equal (frames * WalkthroughLive::FRAME_SHOT_MS) + WalkthroughLive::CAPTURE_MARGIN_MS,
                 WalkthroughLive.capture_timeout_ms({ "fps" => 30 }, stepped)
  end

  def test_run_with_retry_passes_a_scene_timeout_to_the_call
    seen = nil
    session = Object.new
    session.define_singleton_method(:run_function) { |_c, **kw| seen = kw; {} }
    PrototypeCapture.run_with_retry(session, "x", retries: 0, timeout_ms: 200_000)
    assert_equal({ timeout_ms: 200_000 }, seen)
  end

  def test_function_url_and_read_timeout_follow_the_call_timeout
    session = ChangeDocker::Browserless.new(port: 4321, token: "tok")
    assert_includes session.function_url, "timeout=#{ChangeDocker::Browserless::FUNCTION_TIMEOUT_MS}"
    assert_includes session.function_url([], timeout_ms: 200_000), "timeout=200000"
    launch = ->(url) { JSON.parse(URI.decode_www_form(URI(url).query).to_h.fetch("launch", "{}")) }
    assert_equal({ "protocolTimeout" => 200_000 }, launch.call(session.function_url([], timeout_ms: 200_000)),
                 "a call past puppeteer's 180 s protocol default raises it to match")
    assert_equal({ "args" => [ "--x" ] }, launch.call(session.function_url([ "--x" ], timeout_ms: 170_000)))
    assert_equal 120, ChangeDocker::Browserless.read_timeout_s(ChangeDocker::Browserless::FUNCTION_TIMEOUT_MS)
    assert_equal 205, ChangeDocker::Browserless.read_timeout_s(200_000)
  end

  def test_live_work_is_never_replayed
    assert_equal 0, WalkthroughLive.retries_for([ { "html" => nil } ])
    assert_equal 0, WalkthroughLive.retries_for([ { "html" => "<p>" }, { "html" => nil } ])
    assert_equal PrototypeCapture::BATCH_RETRIES, WalkthroughLive.retries_for([ { "html" => "<p>" } ])
  end

  def test_dropped_live_call_surfaces_instead_of_retrying
    calls = 0
    session = Object.new
    session.define_singleton_method(:run_function) { |_c| calls += 1; raise EOFError }
    session.define_singleton_method(:alive?) { true }
    assert_raises(EOFError) { PrototypeCapture.run_with_retry(session, "x", retries: WalkthroughLive.retries_for([ { "html" => nil } ])) }
    assert_equal 1, calls
  end
end
