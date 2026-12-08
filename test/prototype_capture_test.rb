# frozen_string_literal: true

require "minitest/autorun"
require "base64"
require "json"
require "tmpdir"
require_relative "../scripts/prototype_capture"

class PrototypeCaptureTest < Minitest::Test
  def write(dir, name, body)
    path = File.join(dir, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
    path
  end

  def test_unsupported_content_raises_naming_element
    {
      "<video src='a.mp4'></video>" => "<video>",
      "<canvas></canvas>" => "<canvas>",
      "<iframe src='x.html'></iframe>" => "<iframe>",
      "<lottie-player></lottie-player>" => "Lottie",
      "<img src='https://cdn.example.com/a.png'>" => "remote src",
      "<link rel='stylesheet' href='//fonts.example.com/a.css'>" => "remote href"
    }.each do |html, needle|
      err = assert_raises(PrototypeCapture::UnsupportedContentError) { PrototypeCapture.check_supported!(html) }
      assert_includes err.message, needle
    end
    assert PrototypeCapture.check_supported!("<a href='#top'>x</a><img src='data:image/png;base64,AA'>")
  end

  def test_unmatched_remap_lists_only_pairs_the_screen_never_references
    Dir.mktmpdir do |dir|
      File.binwrite(File.join(dir, "aaa.png"), "x")
      File.binwrite(File.join(dir, "bbb.png"), "y")
      File.write(File.join(dir, "s.html"), '<img src="aaa.png"><img src="stable.png">')
      File.binwrite(File.join(dir, "stable.png"), "z")
      remap = { "aaa" => "bbb", "ccc" => "ddd" }
      assert_equal [ "ccc" ], PrototypeCapture.unmatched_remap(File.join(dir, "s.html"), remap)
      assert_empty PrototypeCapture.unmatched_remap(File.join(dir, "s.html"), {})
    end
  end

  def test_unmatched_remap_never_requires_draft_assets_to_exist
    Dir.mktmpdir do |dir|
      File.binwrite(File.join(dir, "bbb.png"), "y")
      File.binwrite(File.join(dir, "fff.png"), "y")
      File.write(File.join(dir, "s.css"), ".h{background:url('eee.png')}")
      File.write(File.join(dir, "s.html"),
        '<link rel="stylesheet" href="s.css"><img src="aaa.png"><script src="ggg.js"></script><a href="#x">x</a>')
      remap = { "aaa" => "bbb", "eee" => "fff", "ggg" => "hhh", "ccc" => "ddd" }
      assert_equal [ "ccc" ], PrototypeCapture.unmatched_remap(File.join(dir, "s.html"), remap)
    end
  end

  def test_inline_screen_embeds_local_assets
    Dir.mktmpdir do |dir|
      write(dir, "tokens.css", ":root { --bg: #fff; } @font-face { src: url(fonts/a.woff2); }")
      write(dir, "fonts/a.woff2", "FONT")
      write(dir, "mock-store.js", "window.CFStore = {};")
      write(dir, "assets/i.svg", "<svg/>")
      html = write(dir, "s.html", <<~HTML)
        <link rel="stylesheet" href="tokens.css"><script src="mock-store.js"></script><img src="assets/i.svg">
      HTML
      out = PrototypeCapture.inline_screen(html)
      assert_includes out, "<style>:root { --bg: #fff; }"
      assert_includes out, "url(\"data:font/woff2;base64,#{Base64.strict_encode64('FONT')}\")"
      assert_includes out, "<script>window.CFStore = {};</script>"
      assert_includes out, "src=\"data:image/svg+xml;base64,"
      write(dir, "bad.css", "a { background: url(https://x.example.com/a.png); }")
      bad = write(dir, "bad.html", "<link rel='stylesheet' href='bad.css'>")
      assert_raises(PrototypeCapture::UnsupportedContentError) { PrototypeCapture.inline_screen(bad) }
    end
  end

  def test_inline_screen_resolves_urls_in_every_css_source
    Dir.mktmpdir do |dir|
      write(dir, "art.png", "PNG")
      b64 = Base64.strict_encode64("PNG")
      {
        "linked" => [ "<link rel='stylesheet' href='l.css'>", "l.css" ],
        "style block" => [ "<style>.hero { background-image: url(art.png) }</style>", nil ],
        "double-quoted style attr" => [ '<div style="background: url(art.png)"></div>', nil ],
        "single-quoted style attr" => [ "<div style='background: url(\"art.png\")'></div>", nil ]
      }.each do |name, (markup, css)|
        write(dir, css, ".a { background: url('art.png') }") if css
        out = PrototypeCapture.inline_screen(write(dir, "s.html", markup))
        assert_includes out, "data:image/png;base64,#{b64}", name
        refute_match(/url\(\s*["']?art\.png/, out, name)
      end
      bad = write(dir, "bad.html", "<style>a { background: url(https://x.example.com/a.png) }</style>")
      assert_raises(PrototypeCapture::UnsupportedContentError) { PrototypeCapture.inline_screen(bad) }
    end
  end

  def test_inline_screen_preserves_stylesheet_media_conditions
    Dir.mktmpdir do |dir|
      write(dir, "d.css", "body{}")
      {
        %(<link rel="stylesheet" href="d.css" media="(prefers-color-scheme: dark)">) => %(<style media="(prefers-color-scheme: dark)">),
        %(<link media='print' rel='stylesheet' href='d.css'>) => %(<style media="print">),
        %(<link rel="stylesheet" href="d.css" media="screen and (min-width: 600px)">) => %(<style media="screen and (min-width: 600px)">),
        %(<link rel="stylesheet" href="d.css" media="all">) => "<style>",
        %(<link rel="stylesheet" href="d.css">) => "<style>"
      }.each do |link, expected|
        out = PrototypeCapture.inline_screen(write(dir, "s.html", link))
        assert_includes out, "#{expected}body{}</style>", link
      end
    end
  end

  def test_inline_screen_embeds_srcset_candidates
    Dir.mktmpdir do |dir|
      write(dir, "hero.png", "A")
      write(dir, "hero2x.png", "B")
      png = ->(b) { "data:image/png;base64,#{Base64.strict_encode64(b)}" }
      variants = {
        %(<picture><source srcset="hero.png"><img alt="Hero"></picture>) => %(srcset="#{png.('A')}"),
        %(<img srcset='hero.png 1x, hero2x.png 2x' alt="h">) => %(srcset='#{png.('A')} 1x, #{png.('B')} 2x'),
        %(<img srcset="hero.png 480w,hero2x.png 960w" alt="h">) => %(srcset="#{png.('A')} 480w, #{png.('B')} 960w"),
        %(<link rel="preload" as="image" imagesrcset="hero2x.png 2x">) => %(imagesrcset="#{png.('B')} 2x"),
        %(<img srcset="data:image/png;base64,QQ==, hero.png 2x" alt="h">) => %(srcset="data:image/png;base64,QQ==, #{png.('A')} 2x")
      }
      variants.each_with_index do |(markup, expected), i|
        assert_includes PrototypeCapture.inline_screen(write(dir, "v#{i}.html", markup)), expected
      end
      first = PrototypeCapture.inline_screen(File.join(dir, "v0.html"))
      write(dir, "hero.png", "C")
      refute_equal first, PrototypeCapture.inline_screen(File.join(dir, "v0.html"))
      remote = write(dir, "r.html", %(<img srcset="hero.png 1x, https://x.example.com/a.png 2x" alt="h">))
      assert_raises(PrototypeCapture::UnsupportedContentError) { PrototypeCapture.inline_screen(remote) }
    end
  end

  def test_easing_and_frame_math
    assert_in_delta 0.5, PrototypeCapture.ease("easeInOutCubic", 0.5)
    assert_in_delta 1.0, PrototypeCapture.ease("easeInOutCubic", 1.0)
    assert_in_delta 0.0, PrototypeCapture.ease("linear", -1)
    assert_equal 30, PrototypeCapture.frame_count(1000)
    assert_equal 31, PrototypeCapture.frame_count(1001)
    assert_equal 0, PrototypeCapture.frame_at(33)
    assert_equal 1, PrototypeCapture.frame_at(34)
  end

  def test_batch_size_shrinks_with_viewport_pixels
    assert_equal 90, PrototypeCapture.batch_size({ "w" => 1280, "h" => 720, "dpr" => 1 })
    assert_equal 40, PrototypeCapture.batch_size(nil)
    assert_equal 10, PrototypeCapture.batch_size({ "w" => 3840, "h" => 2160, "dpr" => 2 })
  end

  def test_schedule_interpolates_move_to_frame_boundaries
    plan = PrototypeCapture.schedule([
      { "t_ms" => 0, "op" => "move", "target" => "#a", "duration_ms" => 100, "easing" => "linear" },
      { "t_ms" => 200, "op" => "click", "target" => "#a" },
      { "t_ms" => 300, "op" => "type", "target" => "#c", "text" => "abc", "cps" => 30 },
      { "t_ms" => 500, "op" => "wait", "duration_ms" => 100 }
    ], 20)
    moves = plan.filter_map { |f| f["move"] }
    assert_equal 3, moves.size
    assert_in_delta 1.0 / 3, moves[0]["p"]
    assert moves[0]["first"]
    assert_in_delta 1.0, moves[2]["p"]
    assert_equal "#a", plan[6]["click"]
    typed = plan.filter_map { |f| f["type"] }
    assert_equal "abc", typed.map { |t| t["text"] }.join
    assert typed.first["focus"]
    assert_raises(ArgumentError) { PrototypeCapture.schedule([ { "op" => "drag", "t_ms" => 0 } ], 1) }
  end

  def test_type_replace_is_scheduled_once_and_played_back
    [ [ true, true ], [ nil, false ] ].each do |flag, expected|
      op = { "t_ms" => 0, "op" => "type", "target" => "#c", "text" => "ab", "cps" => 1000 }
      op["replace"] = flag unless flag.nil?
      typed = PrototypeCapture.schedule([ op ], 20).filter_map { |f| f["type"] }
      assert_equal expected, typed.first.key?("replace")
    end
    mod = PrototypeCapture.function_module(html: "<p>hi</p>", events: [ [] ], range: 0...1,
                                           viewport: nil, prng_seed: 1, state: {})
    assert_match(/if \(ev\.replace\) await page\.\$eval\(ev\.target, \(el\) => el\.select\(\)\)/, mod)
    assert_operator mod.index("if (ev.focus)"), :<, mod.index("if (ev.replace)")
    assert_operator mod.index("if (ev.replace)"), :<, mod.index("page.keyboard.type(ev.char)")
  end

  def test_cursor_path_numbers_frames_from_one
    path = PrototypeCapture.cursor_path([ { "x" => 1.234, "y" => 2, "down" => false }, { "x" => 3, "y" => 4, "down" => true } ])
    assert_equal [ { "frame" => 1, "x" => 1.23, "y" => 2, "down" => false }, { "frame" => 2, "x" => 3, "y" => 4, "down" => true } ], path
  end

  def test_clock_script_overrides_every_global
    js = PrototypeCapture.clock_script(prng_seed: 42, state: { "invoices" => [] })
    [ "window.Date = FixedDate", "performance.now =", "window.requestAnimationFrame =", "window.setTimeout =",
      "window.setInterval =", "Math.random = rand", "randomUUID", "localStorage.clear()", "sessionStorage.clear()",
      "indexedDB", "window.__cfAdvance", "window.__CF_SEED__ = {\"invoices\":[]}", "__cfRealRaf" ].each do |needle|
      assert_includes js, needle
    end
    assert_operator js.index("__cfRealRaf"), :<, js.index("window.requestAnimationFrame = (fn)")
  end

  def test_function_module_uses_shared_primitives_and_real_input
    mod = PrototypeCapture.function_module(html: "<p>hi</p>", events: [ [] ], range: 0...1,
                                           viewport: nil, prng_seed: 1, state: {})
    [ "newBrowserContext", "setRequestInterception", "createCDPSession",
      "Animation.setPlaybackRate", "getAnimations", "anim.pause()", "page.mouse.move", "page.keyboard.type",
      "Page.captureScreenshot", "CFStore.dump", "width: 1920" ].each { |needle| assert_includes mod, needle }
    refute_match(/puppeteer\.launch|chromium\.launch|playwright|screencast/i, mod)
  end

  def test_clock_is_injected_ahead_of_screen_scripts
    mod = PrototypeCapture.function_module(html: "<html><head><script>app()</script></head><body></body></html>",
                                           events: [ [] ], range: 0...1, viewport: nil, prng_seed: 1, state: {})
    refute_match(/evaluateOnNewDocument\([^\n]*__cfAdvance/, mod)
    html = PrototypeCapture.with_clock("<html><head><script>app()</script></head></html>", "window.__cfAdvance = 1;")
    assert_operator html.index("__cfAdvance"), :<, html.index("app()")
    assert_equal "<script>x</script><p>hi</p>", PrototypeCapture.with_clock("<p>hi</p>", "x")
  end

  def test_check_result_rejects_network_and_indexeddb
    assert_raises(PrototypeCapture::UnsupportedContentError) do
      PrototypeCapture.check_result!({ "blockedRequests" => [ { "url" => "https://x.example.com" } ] }, "s")
    end
    assert_raises(PrototypeCapture::UnsupportedContentError) do
      PrototypeCapture.check_result!({ "pageErrors" => [ "indexedDB is not supported under the fixed clock" ] }, "s")
    end
  end

  def test_resolve_state_applies_patch_ops
    seed = { "invoices" => [ { "status" => "draft" } ] }
    state = PrototypeCapture.resolve_state(seed, patch: [
      { "op" => "set", "path" => "invoices.0.status", "value" => "paid" },
      { "op" => "push", "path" => "invoices", "value" => { "status" => "new" } },
      { "op" => "delete", "path" => "invoices.0" }
    ])
    assert_equal [ { "status" => "new" } ], state["invoices"]
    assert_equal "draft", seed["invoices"][0]["status"]
    assert_equal({ "a" => 1 }, PrototypeCapture.resolve_state(seed, from_end_state: { "a" => 1 }))
  end

  def test_frames_key_is_order_independent_and_pins_image
    a = PrototypeCapture.frames_key(html: "h", fps: 30)
    assert_equal a, PrototypeCapture.frames_key(fps: 30, html: "h")
    refute_equal a, PrototypeCapture.frames_key(html: "h", fps: 24)
    assert_equal ChangeDocker::BROWSERLESS_IMAGE.split("@").last, PrototypeCapture.browserless_digest
  end

  class FakeSession
    attr_reader :modules, :launches

    def initialize
      @modules = []
      @launches = []
    end

    def alive? = true

    def run_function(code, launch_args: nil)
      @launches << launch_args
      @modules << code
      first = code[/const first = (\d+);/, 1].to_i
      last = code[/const last = (\d+);/, 1].to_i
      n = last - first + 1
      { "frames" => Array.new(n) { Base64.strict_encode64("png") }, "cursor" => Array.new(n) { { "x" => 0, "y" => 0, "down" => false } },
        "endState" => { "done" => true }, "blockedRequests" => [], "pageErrors" => [] }
    end
  end

  # Each batch launches the browser with grayscale text and, above dpr 1, at
  # the viewport's scale (raw CDP screenshots ignore the emulated dpr); the
  # screen's document scripts hide the page's own cursor.
  def test_capture_launch_args_follow_the_viewport_dpr
    Dir.mktmpdir do |dir|
      session = FakeSession.new
      PrototypeCapture.capture(session: session, html: "<p/>", interactions: [], duration_ms: 100, out_dir: dir,
                               state: {}, prng_seed: 7, viewport: { "w" => 1280, "h" => 720, "dpr" => 2 })
      assert_equal [ [ "--disable-lcd-text", *BrowserlessJs::DETERMINISTIC_RASTER, "--force-device-scale-factor=2" ] ], session.launches.uniq
      assert_includes session.modules.first, "deviceScaleFactor: 2"
      assert_includes session.modules.first, "cursor: none !important"
    end
    assert_equal [ "--disable-lcd-text", *BrowserlessJs::DETERMINISTIC_RASTER ], BrowserlessJs.capture_launch_args(1)
    html = PrototypeCapture.with_document_scripts("<html><head></head><body></body></html>", prng_seed: 1, state: {})
    assert_includes html, BrowserlessJs::HIDE_CURSOR_SCRIPT
    assert_operator html.index("__cf_no_cursor"), :<, html.index("<body>")
  end

  def test_capture_batches_and_writes_outputs
    Dir.mktmpdir do |dir|
      session = FakeSession.new
      PrototypeCapture.capture(session: session, html: "<p/>", interactions: [], duration_ms: 4000, out_dir: dir,
                               state: {}, prng_seed: 7, viewport: { "w" => 1280, "h" => 720, "dpr" => 1 })
      assert_equal 2, session.modules.size
      assert_equal 120, Dir.glob(File.join(dir, "*.png")).size
      assert File.exist?(File.join(dir, "000120.png"))
      assert_equal 120, JSON.parse(File.read(File.join(dir, "cursor.json"))).size
      assert_equal({ "done" => true }, JSON.parse(File.read(File.join(dir, "end-state.json"))))
    end
  end

  class FlakySession < FakeSession
    def initialize(drops)
      super()
      @drops = drops
    end

    def run_function(code, **)
      if @drops.positive?
        @drops -= 1
        raise EOFError, "end of file reached"
      end
      super(code)
    end
  end

  def test_capture_retries_a_dropped_batch
    Dir.mktmpdir do |dir|
      PrototypeCapture.capture(session: FlakySession.new(2), html: "<p/>", interactions: [], duration_ms: 1000, out_dir: dir,
                               state: {}, prng_seed: 7)
      assert_equal 30, Dir.glob(File.join(dir, "*.png")).size
    end
    assert_raises(EOFError) { PrototypeCapture.run_with_retry(FlakySession.new(3), "const first = 0; const last = 0;") }
  end

  class GoneSession < FakeSession
    def initialize
      super
      @calls = 0
    end

    attr_reader :calls

    def run_function(_code)
      @calls += 1
      raise(@calls == 1 ? EOFError : Errno::ECONNREFUSED, "gone")
    end

    def alive? = false
  end

  def test_retry_after_a_lost_container_raises_a_clear_error
    session = GoneSession.new
    error = assert_raises(PrototypeCapture::BrowserlessGoneError) { PrototypeCapture.run_with_retry(session, "x") }
    assert_match(/container gone/, error.message)
    assert_equal 1, session.calls
  end

  def test_connection_refused_is_retried_when_the_container_is_alive
    session = Class.new(FlakySession) do
      def run_function(code)
        unless @refused
          @refused = true
          raise Errno::ECONNREFUSED
        end

        super
      end

      def alive? = true
    end.new(0)
    assert PrototypeCapture.run_with_retry(session, "const first = 0; const last = 0;")
  end

  # A browserless 408 returns no result, so a batch replay re-runs it.
  def test_a_browserless_timeout_is_retried
    session = Class.new(FlakySession) do
      def run_function(code)
        unless @timed_out
          @timed_out = true
          raise ChangeDocker::Browserless::TimedOut, "browserless /function failed: 408 Request has timed out"
        end

        super
      end

      def alive? = true
    end.new(0)
    assert PrototypeCapture.run_with_retry(session, "const first = 0; const last = 0;")
  end

  # A bare page event (browserless 400 "Event") returns no result either.
  def test_a_bare_page_event_is_retried
    session = Class.new(FlakySession) do
      def run_function(code)
        unless @failed
          @failed = true
          raise ChangeDocker::Browserless::PageEvent, "browserless /function failed: 400 Event"
        end

        super
      end

      def alive? = true
    end.new(0)
    assert PrototypeCapture.run_with_retry(session, "const first = 0; const last = 0;")
  end

  def test_batch_size_caps_by_measured_bytes
    vp = { "w" => 1280, "h" => 720, "dpr" => 1 }
    assert_equal 90, PrototypeCapture.batch_size(vp, bytes_per_frame: 1_000_000)
    assert_equal 26, PrototypeCapture.batch_size(vp, bytes_per_frame: 5_000_000)
    assert_operator PrototypeCapture.batch_size(vp, bytes_per_frame: 5_000_000) * 5_000_000, :<=, 128 * 1024 * 1024
    assert_equal 1, PrototypeCapture.batch_size(vp, bytes_per_frame: 500_000_000)
  end

  def test_ensure_parents_captures_missing_ancestors_root_first
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "screens"))
      File.write(File.join(root, "screens", "mock-store.js"), "")
      %w[a b c].each { |id| File.write(File.join(root, "screens", "#{id}.html"), "<p>#{id}</p>") }
      scene = ->(id, from) { { "id" => id, "screen" => { "html" => "screens/#{id}.html" }, "store" => (from ? { "from_scene" => from } : {}) } }
      board = { "viewport" => { "width" => 10, "height" => 10 }, "scenes" => [ scene.("a", nil), scene.("b", "a"), scene.("c", "b") ] }
      captured = []
      fake = lambda { |label:, out_dir:, **|
        captured << label
        FileUtils.mkdir_p(out_dir)
        File.write(File.join(out_dir, "end-state.json"), "{}")
      }
      original = PrototypeCapture.method(:capture)
      PrototypeCapture.define_singleton_method(:capture, &fake)
      begin
        PrototypeCapture.ensure_parents(board, board["scenes"][0], root, {}, nil)
        assert_empty captured, "a root scene has no ancestors"
        PrototypeCapture.ensure_parents(board, board["scenes"][2], root, {}, nil)
        assert_equal %w[a b], captured
        PrototypeCapture.ensure_parents(board, board["scenes"][2], root, {}, nil)
        assert_equal %w[a b], captured, "cached ancestors are not recaptured"
        PrototypeCapture.prepare(board, board["scenes"][2], root, {})
      ensure
        PrototypeCapture.define_singleton_method(:capture, original)
      end
    end
  end

  def test_scene_duration_is_derived
    assert_equal 3000, PrototypeCapture.scene_duration("timing" => { "min_ms" => 3000, "pad_ms" => 400 }, "narration" => { "measured_ms" => 1000 })
    assert_equal 5400, PrototypeCapture.scene_duration("timing" => { "min_ms" => 3000, "pad_ms" => 400 }, "narration" => { "measured_ms" => 5000 })
  end

  def test_inline_screen_keeps_deferred_and_async_script_timing
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "s.js"), "go()")
      %w[defer async].each do |attr|
        File.write(File.join(dir, "x.html"), %(<script #{attr} src="s.js"></script>))
        out = PrototypeCapture.inline_screen(File.join(dir, "x.html"))
        assert_includes out, %(<script #{attr} src="data:text/javascript;base64,#{Base64.strict_encode64('go()')}"></script>)
      end
      File.write(File.join(dir, "x.html"), %(<script src="s.js"></script>))
      assert_includes PrototypeCapture.inline_screen(File.join(dir, "x.html")), "<script>go()</script>"
    end
  end

  def test_skip_reason_covers_every_scene_without_a_screen_html
    assert_match(/ai-broll/, PrototypeCapture.skip_reason("id" => "b", "kind" => "ai-broll", "broll" => {}))
    assert_match(/ai-broll/, PrototypeCapture.skip_reason("id" => "b", "kind" => "ai-broll", "screen" => { "url" => "https://x" }))
    assert_match(/live/, PrototypeCapture.skip_reason("id" => "l", "screen" => { "url" => "https://x" }))
    assert_nil PrototypeCapture.skip_reason("id" => "p", "screen" => { "html" => "screens/a.html" })
  end

  def test_skip_reason_skips_compose_and_message_scenes_without_a_screen_html
    assert_match(/compose/, PrototypeCapture.skip_reason("id" => "c", "kind" => "compose", "screen" => { "html" => "screens/c.html" }))
    assert_match(/screen\.html/, PrototypeCapture.skip_reason("id" => "m", "kind" => "message", "screen" => {}))
    assert_match(/screen\.html/, PrototypeCapture.skip_reason("id" => "m", "kind" => "message"))
  end

  def test_inline_screen_keeps_svg_fragment_targets
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "sprite.svg"), "<svg><symbol id='save'/></svg>")
      File.write(File.join(dir, "x.html"), %(<svg><use href="sprite.svg#save"></use></svg><img srcset="sprite.svg#a 1x">))
      out = PrototypeCapture.inline_screen(File.join(dir, "x.html"))
      assert_match(%r{<use href="data:image/svg\+xml;base64,[A-Za-z0-9+/=]+#save">}, out)
      assert_match(/srcset="data:image\/svg\+xml;base64,[A-Za-z0-9+\/=]+#a 1x"/, out)
    end
  end

  def test_inline_screen_inlines_local_css_imports_and_keys_on_their_content
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "palette.css"), ":root{--a:#111}")
      File.write(File.join(dir, "print.css"), "p{color:red}")
      File.write(File.join(dir, "main.css"), %(@import "palette.css";\n@import url(print.css) print;\nbody{color:var(--a)}))
      File.write(File.join(dir, "x.html"), %(<link rel="stylesheet" href="main.css"><style>@import 'palette.css';</style>))
      out = PrototypeCapture.inline_screen(File.join(dir, "x.html"))
      refute_includes out, "@import"
      assert_includes out, ":root{--a:#111}"
      assert_includes out, "@media print {p{color:red}}"
      File.write(File.join(dir, "palette.css"), ":root{--a:#222}")
      refute_equal out, PrototypeCapture.inline_screen(File.join(dir, "x.html")), "an edit to the imported file changes the output"
    end
  end

  def test_inline_screen_ignores_commented_out_imports_and_urls
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "main.css"), %(/* @import "optional-theme.css"; */\nbody{color:red}))
      File.write(File.join(dir, "x.html"), %(<link rel="stylesheet" href="main.css"><style>/* a{background:url(gone.png)} */</style>))
      out = PrototypeCapture.inline_screen(File.join(dir, "x.html"))
      assert_includes out, "body{color:red}"
      refute_includes out, "optional-theme.css"
    end
  end

  def test_inline_screen_rejects_circular_and_remote_css_imports
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "a.css"), %(@import "b.css";))
      File.write(File.join(dir, "b.css"), %(@import "a.css";))
      File.write(File.join(dir, "x.html"), %(<link rel="stylesheet" href="a.css">))
      assert_raises(PrototypeCapture::UnsupportedContentError) { PrototypeCapture.inline_screen(File.join(dir, "x.html")) }
      File.write(File.join(dir, "x.html"), %(<style>@import url(https://cdn.example.test/a.css);</style>))
      assert_raises(PrototypeCapture::UnsupportedContentError) { PrototypeCapture.inline_screen(File.join(dir, "x.html")) }
    end
  end

  def test_inline_screen_rejects_module_scripts_importing_local_modules
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "dep.js"), "export const a = 1")
      File.write(File.join(dir, "app.js"), %[import { a } from "./dep.js";\nconsole.log(a)])
      File.write(File.join(dir, "x.html"), %(<script type="module" src="app.js"></script>))
      err = assert_raises(PrototypeCapture::UnsupportedContentError) { PrototypeCapture.inline_screen(File.join(dir, "x.html")) }
      assert_includes err.message, "./dep.js"
      File.write(File.join(dir, "app.js"), "console.log(1)")
      assert_includes PrototypeCapture.inline_screen(File.join(dir, "x.html")), "console.log(1)"
    end
  end

  def test_tel_and_sms_links_are_not_local_assets
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "x.html"), %(<a href="tel:+15550100">Call</a><a href="sms:+15550100">Text</a><a href="TEL:1">x</a>))
      out = PrototypeCapture.inline_screen(File.join(dir, "x.html"))
      assert_includes out, %(href="tel:+15550100")
      assert_includes out, %(href="sms:+15550100")
      assert_includes out, %(href="TEL:1")
    end
  end

  def test_stylesheet_links_with_a_query_or_fragment_are_inlined
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "a.css"), "p{color:red}")
      File.write(File.join(dir, "x.html"), %(<link rel="stylesheet" href="a.css?v=2"><link rel="stylesheet" href='a.css#x'>))
      out = PrototypeCapture.inline_screen(File.join(dir, "x.html"))
      refute_includes out, "<link"
      assert_equal 2, out.scan("<style>p{color:red}</style>").size
      assert_equal [ "a.css?v=2" ], PrototypeCapture.local_refs(File.join(dir, "x.html")).first(1)
    end
  end

  def target_fixture
    Dir.mktmpdir do |base|
      slug = File.join(base, "walkthrough", "s")
      kit_dist = File.join(base, "packages", "design-kit", "dist")
      write(kit_dist, "kit.css", ":root{--brand:#123456}")
      write(kit_dist, "components/Shell.html", "<nav>shell</nav>")
      write(base, "secret.css", "body{}")
      yield slug, kit_dist, base
    end
  end

  def test_allow_list_accepts_the_kit_dist_and_still_refuses_other_outside_paths
    target_fixture do |slug, kit_dist, _base|
      html = write(slug, "screens/a.html", %(<link rel="stylesheet" href="../../../packages/design-kit/dist/kit.css"><p>a</p>))
      error = assert_raises(PrototypeCapture::UnsupportedContentError) { PrototypeCapture.inline_screen(html) }
      assert_match(/resolves outside/, error.message)
      out = PrototypeCapture.inline_screen(html, root: PrototypeCapture.allowed_roots(slug, kit_dist))
      assert_includes out, "--brand:#123456"
      other = write(slug, "screens/b.html", %(<link rel="stylesheet" href="../../../secret.css">))
      assert_raises(PrototypeCapture::UnsupportedContentError) do
        PrototypeCapture.inline_screen(other, root: PrototypeCapture.allowed_roots(slug, kit_dist))
      end
    end
  end

  def test_no_target_keeps_the_plain_root_and_an_identical_frames_key
    Dir.mktmpdir do |root|
      assert_equal root, PrototypeCapture.allowed_roots(root)
      write(root, "screens/tokens.css", ":root{--a:#111}")
      write(root, "screens/a.html", %(<link rel="stylesheet" href="tokens.css"><p>a</p>))
      board = { "tokens_css_sha256" => "abc", "viewport" => { "w" => 10, "h" => 10, "dpr" => 1 },
                "scenes" => [ { "id" => "a", "screen" => { "html" => "screens/a.html" } } ] }
      plain = PrototypeCapture.prepare(board, board["scenes"][0], root, {})
      assert_equal plain[:key], PrototypeCapture.prepare(board, board["scenes"][0], root, {}, kit_dist: nil)[:key]
      assert_equal root, plain[:inline_root]
    end
  end

  def test_a_rebuilt_kit_changes_the_frames_key
    target_fixture do |slug, kit_dist, _base|
      write(slug, "screens/a.html", %(<link rel="stylesheet" href="../../../packages/design-kit/dist/kit.css"><p>a</p>))
      board = { "viewport" => { "w" => 10, "h" => 10, "dpr" => 1 }, "scenes" => [ { "id" => "a", "screen" => { "html" => "screens/a.html" } } ] }
      before = PrototypeCapture.prepare(board, board["scenes"][0], slug, {}, kit_dist: kit_dist)[:key]
      write(kit_dist, "kit.css", ":root{--brand:#654321}")
      refute_equal before, PrototypeCapture.prepare(board, board["scenes"][0], slug, {}, kit_dist: kit_dist)[:key]
    end
  end

  def test_prepare_target_refuses_a_stale_kit
    fake = Module.new do
      module_function

      def build(*) = nil
      def check(*) = [ "error: kit: --brand: expected \"#111\", got \"#222\"" ]
    end
    error = assert_raises(PrototypeCapture::UnsupportedContentError) { PrototypeCapture.prepare_target!("/repo", "portal", kit: fake) }
    assert_match(/stale.*--brand/m, error.message)
  end
end
