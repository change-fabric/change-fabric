# frozen_string_literal: true

require 'base64'
require 'digest'
require 'fileutils'
require 'json'
require_relative 'walkthrough_housekeeping'
require_relative 'browserless_js'
require_relative 'change_docker'
require_relative 'png_info'
require_relative 'prototype_imagegen'
require_relative 'prototype_ux_lint'
require_relative 'walkthrough_cache'
require_relative 'walkthrough_diagram'
require_relative 'walkthrough_element'
require_relative 'walkthrough_environment'
require_relative 'walkthrough_browser_frame'
require_relative 'walkthrough_sharpness'
require_relative 'walkthrough_timeline'
require_relative 'path_canon'
require_relative 'walkthrough_fonts'

# Records a cf:prototype mock screen as a PNG frame sequence under a fixed,
# controlled clock, in the pinned browserless container and nowhere else.
# Time only moves when the capture loop advances it, animations are paused
# and seeked to virtual time, and input is real mouse and keyboard events, so
# the same inputs give the same frames. There is no screencast fallback:
# content the clock cannot control fails loudly instead.
module PrototypeCapture
  class UnsupportedContentError < StandardError; end
  # The page laid out, or a frame came back, at a size other than the
  # scene's viewport. A batch that raises it is retried on a fresh
  # connection; nothing from it is written to the cache.
  class ViewportMismatchError < StandardError; end
  # A move, hover or wait target matched nothing, or a click, tap, move or
  # hover selector matched several elements, under strict targets.
  class TargetMissError < StandardError; end

  # Set to 1 to fail a capture on any missing move, hover or wait target
  # instead of warning (worth setting for the free silent cut, before any
  # paid narration).
  STRICT_ENV = 'CF_WALKTHROUGH_STRICT'

  FPS = 30
  # A board made only of motion kinds (camera moves, eased entrances)
  # defaults to 60 fps; a board with any screen scene keeps FPS, so screen
  # capture time is not doubled. board.fps overrides either way.
  MOTION_FPS = 60
  MOTION_KINDS = [ WalkthroughDiagram::KIND, WalkthroughElement::KIND ].freeze
  BATCH_FRAMES = 90
  # A diagram screen (scripts/vendor/xyflow/cf_diagram_runtime.js) sets
  # window.__cfDiagramReady = false on load and true once React Flow has
  # measured its nodes. Measurement runs on real time, so the capture waits
  # for it in real time before frame 0, and fails loudly past this bound
  # rather than capturing a blank frame.
  DIAGRAM_READY_TIMEOUT_MS = 15_000
  # 3: the viewport is asserted before capture and a wrong-size capture is
  # never cached, so frames from version 2 (possibly laid out at the
  # container's 800x600 window) are not reused.
  # 4: same-frame input runs in WalkthroughTimeline::SEQ order through one
  # dispatcher (a scroll now lands before a move on its frame, in both the
  # prototype and the live loop), so a version 3 frame may differ.
  # 5: full-raster launch flags (BrowserlessJs::DETERMINISTIC_RASTER), so a
  # version 4 frame may differ in anti-aliasing.
  CAPTURE_VERSION = 5
  START_MS = 1_767_225_600_000 # 2026-01-01T00:00:00Z
  LOCALE = 'en-US'
  DEFAULT_VIEWPORT = { 'w' => 1920, 'h' => 1080, 'dpr' => 1 }.freeze
  OPS = %w[move click dblclick type key hover scroll wait tap].freeze
  # A scroll op with `ms` glides: its dx/dy are reached over that many ms,
  # one eased scroll offset per frame. The CSS easing keywords are the real
  # CSS cubic-bezier curves.
  CSS_EASES = { 'ease' => [ 0.25, 0.1, 0.25, 1.0 ], 'ease-in' => [ 0.42, 0.0, 1.0, 1.0 ],
                'ease-out' => [ 0.0, 0.0, 0.58, 1.0 ], 'ease-in-out' => [ 0.42, 0.0, 0.58, 1.0 ] }.freeze
  SCROLL_EASES = ([ 'linear' ] + CSS_EASES.keys).freeze
  DEFAULT_SCROLL_EASE = 'ease-in-out'
  SCROLL_MS = (1..10_000)
  # A wait op with `selector` waits (live scenes) up to timeout_ms, default
  # this, for it to be visible before the ops after it.
  WAIT_FOR_MS = 3000
  WAIT_FOR_RANGE = (1..30_000)
  # A tap holds its pressed state this long before the real click lands.
  PRESS_MS = 120
  PRESS_RANGE = (1..1000)
  # The pressed look a tap's target wears for its press frames, injected
  # only into a page that taps, so pages without a tap op never change.
  # The `scale` property composes with the element's own transform instead
  # of replacing it.
  PRESS_SCALE = 0.96
  PRESS_CSS = ".__cf-pressed { scale: #{PRESS_SCALE} !important; opacity: 0.82 !important; transition: none !important; }".freeze
  # In-page helper (a JS function, passed to page.evaluate): toggles the
  # pressed class on a selector, adding the style sheet on first use. The
  # scale also shrinks the element's own transform offset (a centring
  # translate(-50%) would move by 2% of the width) and, about an off-centre
  # transform-origin, the box itself, so while pressed it translates that
  # difference back: the box's centre stays exactly put.
  # An element with an authored `translate` is left as it is.
  PRESS_JS = <<~JS.chomp
    (sel, on, css) => {
      const el = document.querySelector(sel);
      if (!el) return false;
      if (!document.getElementById("__cf-press")) {
        const s = document.createElement("style");
        s.id = "__cf-press";
        s.textContent = css;
        (document.head || document.documentElement).appendChild(s);
      }
      if (on && !el.classList.contains("__cf-pressed")) {
        const cs = getComputedStyle(el);
        if (cs.translate === "none" && el instanceof HTMLElement) {
          const m = new DOMMatrixReadOnly(cs.transform === "none" ? undefined : cs.transform);
          const [ox, oy] = cs.transformOrigin.split(" ").map(parseFloat);
          const cx = el.offsetWidth / 2 - ox, cy = el.offsetHeight / 2 - oy;
          const k = 1 - #{PRESS_SCALE};
          el.dataset.cfPressTranslate = el.style.translate;
          el.style.translate = `${k * (m.a * cx + m.c * cy + m.e)}px ${k * (m.b * cx + m.d * cy + m.f)}px`;
        }
      } else if (!on && "cfPressTranslate" in el.dataset) {
        el.style.translate = el.dataset.cfPressTranslate;
        delete el.dataset.cfPressTranslate;
      }
      el.classList.toggle("__cf-pressed", on);
      return true;
    }
  JS
  # An instant scroll with no dx/dy brings its target into view aligned by
  # `block` (start, center, end, nearest). Center is the default: it keeps
  # context above and below the target and clears a sticky header that
  # start would tuck it under, while nearest (the browser default) parks a
  # target coming from below at the bottom edge.
  SCROLL_BLOCKS = %w[start center end nearest].freeze
  DEFAULT_SCROLL_BLOCK = 'center'
  # In-page helper: one instant scroll. offset_px then moves the target that
  # many pixels further down the viewport (room above it for a sticky
  # header; negative lifts it), by scrolling its nearest scrollable ancestor.
  SCROLL_JS = <<~JS.chomp
    (s, dflt) => {
      const el = document.querySelector(s.target);
      if (!el) throw new Error(`scroll target not found: ${s.target}`);
      if (s.dx !== undefined || s.dy !== undefined) { el.scrollBy({ left: s.dx || 0, top: s.dy || 0, behavior: "instant" }); return; }
      el.scrollIntoView({ block: s.block || dflt, behavior: "instant" });
      if (!s.offset_px) return;
      let box = el.parentElement;
      while (box && !(box.scrollHeight > box.clientHeight && /(auto|scroll)/.test(getComputedStyle(box).overflowY))) box = box.parentElement;
      (box || document.scrollingElement || document.documentElement).scrollBy({ top: -s.offset_px, behavior: "instant" });
    }
  JS
  # In-page helper: one glide frame. The origin is read on the glide's first
  # frame, so each frame sets an absolute offset (origin plus the eased
  # delta) and never accumulates rounding.
  GLIDE_JS = <<~JS.chomp
    (g) => {
      const el = document.querySelector(g.target);
      if (!el) throw new Error(`scroll target not found: ${g.target}`);
      window.__cfGlide = window.__cfGlide || {};
      if (g.first || !window.__cfGlide[g.target]) window.__cfGlide[g.target] = { x: el.scrollLeft, y: el.scrollTop };
      const o = window.__cfGlide[g.target];
      el.scrollTo({ left: o.x + g.dx, top: o.y + g.dy, behavior: "instant" });
    }
  JS
  # The one input dispatcher both capture loops run, a JS factory taking
  # (page, io): io.aim(selector) gives a point (or null), io.mobile picks
  # touch over mouse, io.st holds the cursor state (pos, from, down,
  # resting), and io.onNavigate sees a navigate event. Each timeline event
  # runs through it in seq order, so a prototype scene and a live scene act
  # the same way on the same event; a missing click, tap, scroll or glide
  # target fails the capture in both, naming the op and its t_ms.
  #
  # A scroll, glide, move or hover target is polled for up to io.lazyMs
  # (0: one look) before it counts as missing, so a lazily rendered element
  # gets a moment to mount; a scroll also waits that long for its target to
  # be laid out and visible (a <details> opened by the frame before). A
  # move or hover that still finds nothing, a click, tap, move or hover
  # selector that matches more than one element, and a wait op whose
  # selector never becomes visible each go to io.miss once per op, which
  # the capture reports as a warning, or fails on under strict targets
  # (see report_misses!).
  DISPATCH_JS = <<~JS.chomp
    (page, io) => {
      const st = io.st;
      const lazy = io.lazyMs || 0;
      const lost = (ev) => new Error(`scroll target not found after ${lazy}ms: ${ev.target} (op ${ev.op}, t_ms ${ev.t_ms})`);
      const seen = (sel) => page.evaluate((s) => {
        const el = document.querySelector(s);
        if (!el) return 0;
        const r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0 && getComputedStyle(el).visibility !== "hidden" ? 2 : 1;
      }, sel);
      // Polls until the target exists (want 1) or is visible (want 2); the
      // last look's state comes back either way.
      const poll = async (sel, want, ms) => {
        const until = Date.now() + ms;
        let released = false;
        try {
          for (;;) {
            const got = await seen(sel);
            if (got >= want || Date.now() >= until) return got;
            if (!released && io.release) { released = true; await io.release(); }
            const slept = Date.now();
            await new Promise((r) => setTimeout(r, 50));
            st.waited = (st.waited || 0) + (Date.now() - slept);
          }
        } finally {
          if (released && io.hold) await io.hold();
        }
      };
      const present = async (sel) => (await poll(sel, 1, lazy)) > 0;
      const missed = new Set();
      const miss = (ev, extra = {}) => {
        const key = `${ev.op}:${extra.count ? "many" : ev.kind}`;
        if (missed.has(key)) return;
        missed.add(key);
        if (io.miss) io.miss(Object.assign({}, ev, extra));
      };
      // A selector matching several elements acts on the first; say so,
      // naming that element, since it is rarely the one the author meant.
      const census = async (ev) => {
        if (ev.first === false || !ev.target) return;
        const c = await page.$$eval(ev.target, (els) => ({
          count: els.length,
          tag: els.length ? els[0].tagName.toLowerCase() : "",
          text: els.length ? (els[0].getAttribute("aria-label") || els[0].textContent || "").slice(0, 2000) : ""
        })).catch(() => ({ count: 0 }));
        if (c.count > 1) miss(ev, { count: c.count, tag: c.tag, text: c.text });
      };
      const reach = async (ev) => {
        // A later step of a move whose first step found nothing stays lost: the
        // aim of a missing element would throw, so it is never asked.
        if (ev.first === false && missed.has(`${ev.op}:${ev.kind}`)) return null;
        if ((ev.first !== false) && !(await present(ev.target))) { miss(ev); return null; }
        await census(ev);
        const to = await io.aim(ev.target);
        if (!to) miss(ev);
        return to;
      };
      const need = async (sel, what) => {
        const to = await io.aim(sel);
        if (!to) throw new Error(`${what} target not found: ${sel}`);
        return to;
      };
      const point = async (to) => { if (!io.mobile) await page.mouse.move(to.x, to.y); };
      const press = async (to) => {
        if (io.mobile) { await page.touchscreen.tap(to.x, to.y); return; }
        await page.mouse.move(to.x, to.y); await page.mouse.down(); await page.mouse.up();
      };
      const pressCss = #{JSON.generate(PRESS_CSS)};
      return async (ev) => {
        switch (ev.kind) {
          case "scroll":
            if ((await poll(ev.target, 2, lazy)) === 0) throw lost(ev);
            await page.evaluate(#{SCROLL_JS}, ev, #{JSON.generate(DEFAULT_SCROLL_BLOCK)});
            return;
          case "wait_for":
            if ((await poll(ev.target, 2, io.lazyMs ? ev.timeout_ms : 0)) < 2) miss(ev);
            return;
          case "glide_step":
            if (ev.first && !(await present(ev.target))) throw lost(ev);
            await page.evaluate(#{GLIDE_JS}, ev);
            return;
          case "move_step": {
            if (ev.first) st.from = st.pos;
            const to = await reach(ev);
            if (to) { st.pos = { x: st.from.x + (to.x - st.from.x) * ev.p, y: st.from.y + (to.y - st.from.y) * ev.p }; await point(st.pos); }
            st.resting = ev.p >= 1 ? ev.target : null;
            return;
          }
          case "hover": {
            const to = await reach(ev);
            if (to) { st.pos = to; await point(to); }
            st.resting = ev.target;
            return;
          }
          case "click": {
            // A click never falls back to the last cursor spot: that would
            // press whatever control sits there.
            await census(ev);
            st.pos = await need(ev.target, "click"); st.resting = ev.target;
            await press(st.pos); st.down = true;
            return;
          }
          case "dblclick": {
            await census(ev);
            const to = await need(ev.target, "dblclick"); st.pos = to; st.resting = ev.target;
            await page.mouse.move(to.x, to.y);
            await page.mouse.click(to.x, to.y, { clickCount: 1 });
            await page.mouse.click(to.x, to.y, { clickCount: 2 });
            st.down = true;
            return;
          }
          // The finger lands: pressed look on, ripple from this frame.
          case "press": {
            await census(ev);
            st.pos = await need(ev.target, "tap"); st.resting = ev.target;
            await point(st.pos);
            await page.evaluate(#{PRESS_JS}, ev.target, true, pressCss);
            st.down = true;
            return;
          }
          // The finger lifts: pressed look off, then the real click.
          case "release": {
            await page.evaluate(#{PRESS_JS}, ev.target, false, pressCss);
            st.pos = await need(ev.target, "tap"); st.resting = ev.target;
            await press(st.pos);
            return;
          }
          case "type_char": {
            if (ev.focus) await page.focus(ev.target);
            // after_line puts the caret at the end of the first line that
            // starts with it, so typing fills in a prefilled template line.
            if (ev.after_line) await page.$eval(ev.target, (el, prefix) => {
              const lines = el.value.split("\\n");
              const at = lines.findIndex((l) => l.startsWith(prefix));
              if (at < 0) throw new Error(`no line starting with ${prefix}`);
              const end = lines.slice(0, at + 1).join("\\n").length;
              el.setSelectionRange(end, end);
            }, ev.after_line);
            // replace selects the field's value first, so typing swaps it out.
            if (ev.replace) await page.$eval(ev.target, (el) => el.select());
            await page.keyboard.type(ev.char);
            return;
          }
          case "key": {
            if (ev.target) await page.focus(ev.target);
            const mods = ev.keys.slice(0, -1);
            for (const m of mods) await page.keyboard.down(m);
            await page.keyboard.press(ev.keys[ev.keys.length - 1]);
            for (const m of mods.reverse()) await page.keyboard.up(m);
            return;
          }
          case "navigate": if (io.onNavigate) io.onNavigate(ev); return;
          default: throw new Error(`unknown event kind ${ev.kind}`);
        }
      };
    }
  JS
  # Key names a `key` op may press after any modifiers; a single printable
  # character is also accepted. Aliases normalize to Puppeteer key names.
  MODIFIERS = %w[Control Shift Alt Meta].freeze
  KEY_ALIASES = { 'Ctrl' => 'Control', 'Cmd' => 'Meta', 'Option' => 'Alt', 'Esc' => 'Escape', 'Return' => 'Enter',
                  'Del' => 'Delete', 'Space' => ' ' }.freeze
  NAMED_KEYS = (%w[Enter Escape Tab Backspace Delete Insert Home End PageUp PageDown
                   ArrowUp ArrowDown ArrowLeft ArrowRight] + (1..12).map { |n| "F#{n}" }).freeze
  UNSUPPORTED_TAGS = %w[video canvas iframe].freeze
  LOTTIE_MARKERS = [ /<lottie-player\b/i, /<dotlottie-player\b/i, /\blottie(?:\.min)?\.js\b/i, /\bbodymovin\b/i ].freeze
  ATTR_RE = /\b(src|href)\s*=\s*(["'])(.*?)\2/im
  SRCSET_RE = /\b(srcset|imagesrcset)\s*=\s*(["'])(.*?)\2/im
  MIME = { '.css' => 'text/css', '.js' => 'text/javascript', '.svg' => 'image/svg+xml', '.png' => 'image/png',
           '.jpg' => 'image/jpeg', '.jpeg' => 'image/jpeg', '.gif' => 'image/gif', '.webp' => 'image/webp',
           '.woff2' => 'font/woff2', '.woff' => 'font/woff', '.ttf' => 'font/ttf', '.otf' => 'font/otf',
           '.json' => 'application/json' }.freeze

  module_function

  # -- screen loading ------------------------------------------------------

  def check_supported!(html, label = 'screen')
    UNSUPPORTED_TAGS.each do |tag|
      raise UnsupportedContentError, "#{label}: <#{tag}> is not supported under the controlled clock" if html.match?(/<#{tag}\b/i)
    end
    LOTTIE_MARKERS.each do |re|
      raise UnsupportedContentError, "#{label}: Lottie content (#{re.source}) is not supported" if html.match?(re)
    end
    html.scan(ATTR_RE).each do |attr, _q, value|
      raise UnsupportedContentError, "#{label}: remote #{attr}=#{value} is not supported" if remote?(value)
    end
    html.scan(SRCSET_RE).each do |attr, _q, value|
      srcset_candidates(value).each do |url, _desc|
        raise UnsupportedContentError, "#{label}: remote #{attr} candidate #{url} is not supported" if remote?(url)
      end
    end
    true
  end

  def remote?(value) = value.strip.match?(%r{\A(?:https?:)?//}i)

  def local_ref?(value)
    v = value.strip
    !(v.empty? || v.start_with?('#') || v.match?(/\A(?:data|about|javascript|mailto|tel|sms):/i) || remote?(v))
  end

  # Inlines a screen's local assets by string assembly: stylesheets and
  # scripts become inline elements, everything else a data URI. Only src, href,
  # and srcset/imagesrcset values are discovered; CSS is never parsed, though a local
  # url() reference inside an inlined stylesheet is swapped for a data URI.
  #
  # `remap` swaps draft image keys for final-quality ones in each local ref
  # before it is resolved, so a --final capture inlines the high-quality
  # image the screen's content-keyed cache path would otherwise miss.
  #
  # Every local ref must resolve inside `root` (default: the walkthrough
  # slug dir, the parent of a screens/ dir), so a screen cannot inline a
  # file from elsewhere on disk. `root` may also be an allow-list (an Array):
  # in target mode it is the slug dir plus the target kit's dist/, so a
  # screen links the live kit CSS and component HTML instead of a copy.
  #
  # An inline <script data-cf-inline> body is opaque: it is set aside before
  # any scan and put back unchanged at the end, so string literals inside a
  # vendored bundle (React DOM builds `src="'+x+'"` markup in code) are never
  # read as attributes to resolve. Only generated screens carry the marker.
  def inline_screen(path, remap: {}, root: nil)
    dir = File.dirname(File.expand_path(path))
    root ||= default_root(dir)
    opaque = []
    html = File.read(path).gsub(OPAQUE_SCRIPT_RE) do
      opaque << Regexp.last_match(2)
      "#{Regexp.last_match(1)}#{OPAQUE_MARK}#{opaque.size - 1}#{OPAQUE_MARK}#{Regexp.last_match(3)}"
    end
    restore_opaque(inline_assets(html, path, dir, remap, root), opaque)
  end

  OPAQUE_SCRIPT_RE = %r{(<script\b[^>]*\sdata-cf-inline\b[^>]*>)(.*?)(</script>)}im
  OPAQUE_MARK = "\u0000cf-opaque\u0000"

  def restore_opaque(html, opaque) = html.gsub(/#{OPAQUE_MARK}(\d+)#{OPAQUE_MARK}/o) { opaque.fetch(Regexp.last_match(1).to_i) }

  def inline_assets(html, path, dir, remap, root)
    html = WalkthroughFonts.rewrite_links(html)
    check_supported!(html, File.basename(path))
    html = html.gsub(%r{<link\b[^>]*\bhref\s*=\s*(["'])([^"']+?\.css(?:[?#][^"']*)?)\1[^>]*>}im) do
      href = Regexp.last_match(2)
      tag = Regexp.last_match(0)
      next tag unless local_ref?(href)

      media = tag[/\bmedia\s*=\s*(["'])([^"']*)\1/im, 2]
      media_attr = media && !media.strip.empty? && media.strip.casecmp('all') != 0 ? %( media="#{media}") : ''
      "<style#{media_attr}>#{inline_css(asset_path(dir, swap_keys(href, remap), root), remap, root)}</style>"
    end
    html = html.gsub(%r{<script\b([^>]*)\bsrc\s*=\s*(["'])([^"']+)\2([^>]*)>\s*</script>}im) do
      src = Regexp.last_match(3)
      next Regexp.last_match(0) unless local_ref?(src)

      attrs = (Regexp.last_match(1) + Regexp.last_match(4)).rstrip
      file = asset_path(dir, swap_keys(src, remap), root)
      reject_local_module_imports!(file, src) if attrs.match?(/\btype\s*=\s*["']?module\b/i)
      # defer and async do nothing on an inline classic script, so a script
      # carrying either keeps a src (as a data URI) to keep its timing.
      next "<script#{attrs} src=\"#{data_uri(file)}\"></script>" if attrs.match?(/\b(?:defer|async)\b/i)

      "<script#{attrs}>#{File.read(file).gsub('</script', '<\/script')}</script>"
    end
    html = html.gsub(%r{(<style\b[^>]*>)(.*?)(</style>)}im) do
      open_tag, body, close_tag = Regexp.last_match.captures
      "#{open_tag}#{inline_css_urls(body, dir, 'style', remap, root)}#{close_tag}"
    end
    html = html.gsub(/(\sstyle\s*=\s*)(["'])(.*?)\2/im) do
      lead, quote, body = Regexp.last_match.captures
      inlined = inline_css_urls(body, dir, 'style', remap, root)
      inlined = inlined.gsub('"', "'") if quote == '"'
      "#{lead}#{quote}#{inlined}#{quote}"
    end
    html = html.gsub(SRCSET_RE) do
      attr, quote, value = Regexp.last_match.captures
      inlined = srcset_candidates(value).map do |url, desc|
        "#{local_ref?(url) ? ref_uri(dir, url, remap, root) : url}#{desc}"
      end
      "#{attr}=#{quote}#{inlined.join(', ')}#{quote}"
    end
    html.gsub(ATTR_RE) do
      attr, quote, value = Regexp.last_match.captures
      next Regexp.last_match(0) unless local_ref?(value) && !value.end_with?('.html')

      "#{attr}=#{quote}#{ref_uri(dir, value, remap, root)}#{quote}"
    end
  end

  # [url, descriptor] pairs of a srcset value. A data: candidate may itself
  # hold a comma, so a candidate starting with data: runs to the next
  # whitespace rather than the next comma.
  def srcset_candidates(value)
    value.scan(/\s*(data:\S*[^\s,]|[^\s,]+)(\s+[^,]*?)?\s*(?:,|\z)/).map { |url, desc| [ url, desc.to_s.rstrip ] }
  end

  # Draft => final image pairs the screen never references, so inlining them
  # would swap nothing (the screen points at a stable path, not the keyed one).
  # Matches on the raw refs (screen src/href values plus url() refs in its
  # local stylesheets) without resolving them, so a --final render whose
  # draft images were never generated is not aborted by a missing asset.
  def unmatched_remap(html_path, remap)
    return [] if remap.empty?

    refs = local_refs(html_path)
    remap.keys.reject { |draft| refs.any? { |ref| ref.include?(draft) } }
  end

  def local_refs(html_path)
    dir = File.dirname(File.expand_path(html_path))
    html = File.read(html_path)
    srcset = html.scan(SRCSET_RE).flat_map { |_attr, _q, value| srcset_candidates(value).map(&:first) }
    refs = (html.scan(ATTR_RE).map(&:last) + srcset).select { |v| local_ref?(v) }
    css = refs.select { |r| r.split(/[?#]/).first.end_with?('.css') }.filter_map do |r|
      path = File.expand_path(r.split(/[?#]/).first, dir)
      File.read(path) if File.file?(path)
    end
    refs + css.flat_map { |c| c.scan(/url\(\s*(["']?)([^"')]+)\1\s*\)/i).map(&:last) }
  end

  def swap_keys(ref, remap) = remap.reduce(ref) { |acc, (draft, final)| acc.gsub(draft, final) }

  # Draft image key => final-quality key for one scene, used when rendering
  # --final. Empty for a draft render and for images already at final
  # quality, so draft hashes never change.
  def final_remap(scene, root, final)
    return {} unless final

    Array(scene['images']).each_with_object({}) do |img, map|
      args = { prompt: img['prompt'].to_s, size: img['size'] || '1024x1024', refs: Array(img['refs']).map { |r| File.join(root, r) },
               model: img['model'] || PrototypeImagegen::MODEL }
      draft = PrototypeImagegen.asset_key(**args, quality: img['quality'] || PrototypeImagegen::QUALITY_DRAFT)
      high = PrototypeImagegen.asset_key(**args, quality: PrototypeImagegen::QUALITY_FINAL)
      map[draft] = high unless draft == high
    end
  end

  def default_root(dir) = File.basename(dir) == 'screens' ? File.dirname(dir) : dir

  # The walkthrough dir whose .cache/fonts holds a screen's fetched fonts.
  def font_root(root, dir) = Array(root || default_root(dir)).first

  # Resolves a local ref against `dir`, refusing one that lands outside
  # `root` (after symlinks), so `../../etc/passwd` never reaches a frame.
  def asset_path(dir, ref, root = nil)
    path = File.expand_path(ref.split(/[?#]/).first, dir)
    raise UnsupportedContentError, "missing local asset #{ref}" unless File.file?(path)

    bases = Array(root || default_root(dir)).map { |r| PathCanon.real(r) }
    real = PathCanon.real(path)
    inside = bases.any? { |base| PathCanon.strictly_within?(real, base) || WalkthroughHousekeeping.in_managed_cache?(base, real) }
    raise UnsupportedContentError, "local asset #{ref} resolves outside #{bases.join(', ')}" unless inside

    path
  end

  # The allow-list for a target capture: the slug dir plus the kit's dist/.
  # Nil kit_dist (no target) keeps the plain slug-dir root, so a no-target
  # capture is unchanged.
  def allowed_roots(root, kit_dist = nil) = kit_dist ? [ root, kit_dist ] : root

  # Target mode: rebuild the kit, then refuse to capture against stale kit
  # output. Returns the kit's dist dir. kit is PrototypeKit (injectable).
  def prepare_target!(repo_root, name, kit: nil)
    require_relative 'prototype_kit'
    kit ||= PrototypeKit
    kit.build(repo_root, name)
    drift = kit.check(repo_root, name)
    raise UnsupportedContentError, "kit for target #{name} is stale:\n#{drift.join("\n")}" unless drift.empty?

    kit.dist_dir(repo_root, kit.target_config(repo_root, name))
  end

  def inline_css(path, remap = {}, root = nil, seen = [])
    inline_css_urls(File.read(path), File.dirname(path), File.basename(path), remap, root, seen + [ File.expand_path(path) ])
  end

  CSS_IMPORT_RE = /@import\s+(?:url\(\s*(["']?)([^"')]+)\1\s*\)|(["'])([^"']+)\3)\s*([^;]*);/i

  # Replaces each local @import of a .css file with that file's inlined rules
  # (a trailing media query becomes an @media wrapper), so the imported rules
  # load under setContent and an edit to the imported file changes the output.
  # Imports that are not local .css files are left as they were.
  def inline_css_imports(css, dir, label, remap, root, seen)
    css.gsub(CSS_IMPORT_RE) do
      ref = Regexp.last_match(2) || Regexp.last_match(4)
      cond = Regexp.last_match(5).to_s.strip
      if remote?(ref)
        raise UnsupportedContentError, "#{label}: remote @import #{ref} is not supported" unless WalkthroughFonts.allowed?(ref)
        raise UnsupportedContentError, "#{label}: @import #{ref} with #{cond} is not supported" if layered?(cond)

        body = WalkthroughFonts.import_css(ref, font_root(root, dir), label: label)
        next cond.empty? ? body : "@media #{cond} {#{body}}"
      end
      next Regexp.last_match(0) unless local_ref?(ref) && ref.split(/[?#]/).first.end_with?('.css')

      file = asset_path(dir, swap_keys(ref, remap), root)
      raise UnsupportedContentError, "#{label}: circular @import #{ref}" if seen.include?(file)
      raise UnsupportedContentError, "#{label}: @import #{ref} with #{cond} is not supported" if layered?(cond)

      body = inline_css(file, remap, root, seen)
      cond.empty? ? body : "@media #{cond} {#{body}}"
    end
  end

  # A layer() or supports() condition has no @media equivalent to wrap in.
  def layered?(cond) = cond.match?(/\b(?:layer|supports)\b/i)

  # Swaps every local url() in a CSS fragment for a data URI resolved
  # against `dir`; shared by linked stylesheets, <style> blocks, and style
  # attributes so none of them leaves a file reference behind. Comments are
  # dropped first, so a commented-out @import or url() is not resolved.
  def inline_css_urls(css, dir, label, remap = {}, root = nil, seen = [])
    css = inline_css_imports(css.gsub(%r{/\*.*?\*/}m, ''), dir, label, remap, root, seen)
    css.gsub(/url\(\s*(["']?)([^"')]+)\1\s*\)/i) do
      ref = Regexp.last_match(2)
      if remote?(ref)
        raise UnsupportedContentError, "#{label}: remote url(#{ref}) is not supported" unless WalkthroughFonts.allowed?(ref)

        next "url(\"#{WalkthroughFonts.font_uri(ref, font_root(root, dir), label: label)}\")"
      end

      local_ref?(ref) ? "url(\"#{ref_uri(dir, ref, remap, root)}\")" : Regexp.last_match(0)
    end
  end

  # A data URI for a local ref, keeping its #fragment so an SVG sprite
  # reference such as sprite.svg#save still selects its symbol.
  def ref_uri(dir, ref, remap = {}, root = nil)
    swapped = swap_keys(ref, remap)
    "#{data_uri(asset_path(dir, swapped, root))}#{swapped[/#.*\z/]}"
  end

  # A module script is embedded as one inline element, so a relative import
  # inside it would resolve against nothing under setContent, and the imported
  # file would never reach the frames key. Reject it rather than cache a broken
  # screen; bundle the module or use a classic script.
  def reject_local_module_imports!(file, src)
    File.read(file).scan(/(?:\bfrom\s*|\bimport\s*\(?\s*)(["'])([^"']+)\1/).each do |_q, spec|
      next unless local_ref?(spec) && spec.match?(%r{\A\.{0,2}/})

      raise UnsupportedContentError, "#{src}: module script imports local module #{spec}; bundle it into one file or use a classic script"
    end
  end

  def data_uri(path)
    mime = MIME.fetch(File.extname(path).downcase, 'application/octet-stream')
    "data:#{mime};base64,#{Base64.strict_encode64(File.binread(path))}"
  end

  # -- mock state ----------------------------------------------------------

  def resolve_state(seed, from_end_state: nil, patch: [])
    state = JSON.parse(JSON.generate(from_end_state || seed || {}))
    Array(patch).each { |op| apply_patch!(state, op) }
    state
  end

  def apply_patch!(state, op)
    keys = op.fetch('path').to_s.split('.')
    last = keys.pop
    parent = keys.reduce(state) { |node, key| node.is_a?(Array) ? node.fetch(Integer(key)) : (node[key] ||= {}) }
    index = parent.is_a?(Array) ? Integer(last) : last
    case op.fetch('op')
    when 'set' then parent[index] = op['value']
    when 'push' then (parent[index] ||= []) << op['value']
    when 'delete' then parent.is_a?(Array) ? parent.delete_at(index) : parent.delete(index)
    else raise ArgumentError, "unknown patch op #{op['op']}"
    end
  end

  def default_prng_seed(scene_id) = Digest::SHA256.hexdigest(scene_id.to_s)[0, 8].to_i(16)

  # -- timing and input ----------------------------------------------------

  def frame_ms(fps = FPS) = 1000.0 / fps

  def board_fps(board) = board['fps'] || (motion_board?(board) ? MOTION_FPS : FPS)

  def motion_board?(board)
    scenes = Array(board['scenes'])
    !scenes.empty? && scenes.all? { |s| s.is_a?(Hash) && MOTION_KINDS.include?(s['kind']) }
  end

  def frame_count(duration_ms, fps = FPS) = (duration_ms * fps / 1000.0).ceil

  def frame_at(t_ms, fps = FPS) = (t_ms * fps / 1000.0).floor

  def ease(name, p)
    p = p.clamp(0.0, 1.0)
    case name.to_s
    when '', 'linear' then p
    when 'easeInOutCubic' then p < 0.5 ? 4 * (p**3) : 1 - (((-2 * p) + 2)**3 / 2)
    when 'easeOutCubic' then 1 - ((1 - p)**3)
    when 'easeInCubic' then p**3
    when *CSS_EASES.keys then cubic_bezier(*CSS_EASES[name.to_s], p)
    else raise ArgumentError, "unknown easing #{name}"
    end
  end

  # The y of a CSS cubic-bezier(x1, y1, x2, y2) at x = p: bisection on the
  # curve's parameter (x is monotonic for x1, x2 in 0..1), a fixed 64 steps
  # so the result is the same on every machine.
  def cubic_bezier(x1, y1, x2, y2, p)
    return p if p <= 0.0 || p >= 1.0

    coord = ->(t, a, b) { (3 * ((1 - t)**2) * t * a) + (3 * (1 - t) * (t**2) * b) + (t**3) }
    lo = 0.0
    hi = 1.0
    64.times do
      mid = (lo + hi) / 2
      coord.call(mid, x1, x2) < p ? lo = mid : hi = mid
    end
    coord.call((lo + hi) / 2, y1, y2)
  end

  # Per-frame input plan, rendered from the scene's event timeline (the one
  # source of timing). Each entry lists what the page does at that frame:
  # `move` (target plus eased progress, 1.0 on the last move frame), `hover`
  # and `click` targets, and the characters `type` sends to a target; a
  # board with glides or taps adds `glide`, `press` and `tap`. The frame lint
  # reads it; the capture loops read the timeline's events directly.
  def schedule(interactions, frames, fps = FPS)
    WalkthroughTimeline.to_plan(WalkthroughTimeline.build(interactions, fps: fps, frames: frames))
  end

  # "Ctrl+Shift+Esc" -> ["Control", "Shift", "Escape"]: modifiers first, in
  # authored order, then the one key they modify. Raises on anything else.
  def key_chord(spec)
    parts = spec.to_s == '+' ? [ '+' ] : spec.to_s.split(/\+(?=.)/)
    names = parts.map { |p| KEY_ALIASES.fetch(p, p) }
    *mods, last = names
    raise ArgumentError, "key #{spec.inspect} is empty" if last.nil? || last.empty?
    bad = mods.reject { |m| MODIFIERS.include?(m) }
    raise ArgumentError, "key #{spec.inspect}: #{bad.join(', ')} is not a modifier (#{MODIFIERS.join(', ')})" unless bad.empty?
    raise ArgumentError, "key #{spec.inspect}: unknown key #{last}" unless last.length == 1 || NAMED_KEYS.include?(last) || MODIFIERS.include?(last)

    names
  end

  # The timeline of one scene's (or device's) ops, raising on any conflict
  # so a board that slipped past validation (env text is only known here)
  # never captures input on the wrong page or a stuck press.
  def timeline!(interactions, frames, fps = FPS, label: 'scene')
    timeline = WalkthroughTimeline.build(interactions, fps: fps, frames: frames)
    raise ArgumentError, "#{label}: #{timeline.conflicts.join('; ')}" unless timeline.conflicts.empty?

    timeline
  end

  def cursor_path(positions)
    positions.each_with_index.map do |pos, i|
      { 'frame' => i + 1, 'x' => pos['x'].round(2), 'y' => pos['y'].round(2), 'down' => pos['down'] ? true : false }
    end
  end

  # Frames per /function call, scaled down from BATCH_FRAMES (sized for a
  # 1280x720 page) by pixel count: a 1080p batch of 90 PNGs returns hundreds
  # of megabytes of base64 and runs past FUNCTION_TIMEOUT_MS, so browserless
  # drops the connection mid-response.
  BATCH_PIXELS = 1280 * 720

  # Browserless's CDP websocket drops a response over 256 MiB (the call hangs
  # to its timeout), so a batch's measured base64 bytes stay under half that.
  BATCH_MAX_BYTES = 128 * 1024 * 1024

  # The viewport a scene is captured at: the board's, with the dpr that
  # fills the scene's slot on its stage (an authored viewport dpr wins).
  def scene_viewport(board, scene)
    DEFAULT_VIEWPORT.merge(board['viewport'] || {}).merge('dpr' => WalkthroughSharpness.desktop_dpr(board, scene))
  end

  # The metrics ensureViewport applies for a capture viewport.
  def viewport_metrics(vp) = { width: vp['w'], height: vp['h'], deviceScaleFactor: vp['dpr'], mobile: false }

  # A captured frame's pixel size at this viewport: CSS px times dpr.
  def frame_size(viewport)
    vp = DEFAULT_VIEWPORT.merge(viewport || {})
    [ (vp['w'] * vp['dpr']).round, (vp['h'] * vp['dpr']).round ]
  end

  # The pixel size of a scene's cached frames: the viewport capture, or the
  # stage a browser frame composites it onto.
  def expected_frame_size(board, scene)
    return WalkthroughSharpness.stage_size(board, scene) if WalkthroughBrowserFrame.browser?(scene)

    frame_size(scene_viewport(board, scene))
  end

  # A scene's frames are cached when the end-state.json marker is there and
  # the first frame has the board's size. A capture of the wrong size (one
  # laid out at the container's default window) is rejected, so it is
  # recaptured instead of reused.
  def cached?(board, scene, out_dir)
    return false unless File.file?(File.join(out_dir, 'end-state.json'))

    size = PngInfo.file_size(File.join(out_dir, '000001.png'))
    size.nil? || size == expected_frame_size(board, scene)
  end

  # Browser launch flags for a capture at this viewport's dpr.
  def launch_args(viewport) = BrowserlessJs.capture_launch_args(DEFAULT_VIEWPORT.merge(viewport || {})['dpr'])

  # `bytes_per_frame` (measured from a finished batch) further caps the size.
  def batch_size(viewport, bytes_per_frame: nil)
    vp = DEFAULT_VIEWPORT.merge(viewport || {})
    pixels = vp['w'] * vp['h'] * (vp['dpr']**2)
    size = (BATCH_FRAMES * BATCH_PIXELS / pixels.to_f).floor.clamp(10, BATCH_FRAMES)
    return size unless bytes_per_frame&.positive?

    [ size, BATCH_MAX_BYTES / bytes_per_frame ].min.clamp(1, BATCH_FRAMES)
  end

  # -- keys ----------------------------------------------------------------

  def browserless_digest = ChangeDocker::BROWSERLESS_IMAGE.split('@').last

  # Key material for a scene that glides or taps: the timeline version and
  # the in-page dispatcher (with its press and glide helpers), so a change
  # to either recaptures exactly the boards that use them.
  def timeline_material(ops)
    return {} unless WalkthroughTimeline.fluid?(ops)

    { timeline: WalkthroughTimeline::VERSION, dispatch: Digest::SHA256.hexdigest(DISPATCH_JS) }
  end

  def frames_key(inputs)
    WalkthroughCache.key(inputs.merge(browserless: browserless_digest, capture_version: CAPTURE_VERSION))
  end

  # -- the /function module ------------------------------------------------

  def clock_script(prng_seed:, start_ms: START_MS, state: nil)
    <<~JS.chomp
      (() => { window.__cfRealRaf = window.requestAnimationFrame.bind(window); })();
      #{BrowserlessJs.fixed_clock_js(start_ms: start_ms, prng_seed: prng_seed)}
      (() => { window.__CF_SEED__ = #{JSON.generate(state)}; })();
    JS
  end

  # page.setContent rewrites the current document instead of navigating, so
  # an evaluateOnNewDocument script never runs for it. The clock goes in as
  # the first script of the page itself, ahead of any screen script.
  def with_clock(html, script)
    tag = "<script>#{script.gsub('</script', '<\\/script')}</script>"
    return html.sub(/<head\b[^>]*>/i) { |m| "#{m}#{tag}" } if html.match?(/<head\b/i)

    "#{tag}#{html}"
  end

  # The locale pin, frozen clock, and seeded state, inlined ahead of every
  # screen script so a setContent load actually runs them.
  def with_document_scripts(html, prng_seed:, state:)
    with_clock(html, BrowserlessJs.locale_script(LOCALE) + BrowserlessJs::HIDE_CURSOR_SCRIPT + clock_script(prng_seed: prng_seed, state: state))
  end

  # `lint` lists the frames PrototypeUxLint checks; `shots: false` replays
  # without screenshots (a lint-only pass over a cached capture), and
  # `aim: 'centre'` reproduces the pre-lint cursor targeting for such a pass.
  def function_module(html:, events:, range:, viewport:, prng_seed:, state:, fps: FPS, lint: [], shots: true, aim: 'safe')
    vp = DEFAULT_VIEWPORT.merge(viewport || {})
    <<~JS
      export default async function ({ page: basePage }) {
        #{BrowserlessJs.fresh_context_js}
        #{BrowserlessJs.ensure_viewport_js}
        const browser = basePage.browser();
        const context = await newBrowserContext(browser);
        const page = context ? await context.newPage() : await browser.newPage();
        const locale = #{JSON.generate(LOCALE)};
        const events = #{JSON.generate(events)};
        const first = #{range.first};
        const last = #{range.last - (range.exclude_end? ? 1 : 0)};
        const stepMs = #{frame_ms(fps)};
        const pageErrors = [];
        page.on("pageerror", (err) => pageErrors.push(String(err && err.message || err)));
        await page.setViewport({ width: #{vp['w']}, height: #{vp['h']}, deviceScaleFactor: #{vp['dpr']} });
        await page.setExtraHTTPHeaders(#{BrowserlessJs.locale_header_js});
        #{BrowserlessJs.inline_html_js(with_document_scripts(html, prng_seed: prng_seed, state: state), page_var: 'page')}
        const client = #{BrowserlessJs.cdp_session_js('page')};
        const laidOut = await ensureViewport(page, #{JSON.generate(viewport_metrics(vp))});
        if (laidOut[0] !== #{vp['w']} || laidOut[1] !== #{vp['h']}) {
          if (context) await context.close();
          return { data: { viewportMismatch: laidOut, frames: [], cursor: [], blockedRequests, pageErrors }, type: "application/json" };
        }
        await client.send("Animation.enable");
        await client.send("Animation.setPlaybackRate", { playbackRate: 0 });
        await page.evaluate(#{JSON.generate(PrototypeUxLint::BROWSER_JS)});
        if (await page.evaluate(() => window.__cfDiagramReady === false)) {
          const deadline = Date.now() + #{DIAGRAM_READY_TIMEOUT_MS};
          while (!(await page.evaluate(() => window.__cfDiagramReady === true))) {
            if (Date.now() > deadline) {
              const status = await page.evaluate(() => String(window.__cfDiagramStatus || "no status"));
              if (context) await context.close();
              return { data: { diagramNotReady: status, frames: [], cursor: [], blockedRequests, pageErrors }, type: "application/json" };
            }
            await new Promise((r) => setTimeout(r, 25));
          }
        }
        const lintAt = new Set(#{JSON.generate(lint)});
        const aimMode = #{JSON.generate(aim)};
        const center = async (sel) => page.evaluate((s, mode) => {
          if (mode === "safe") return window.__cfUx.aim(s);
          const r = document.querySelector(s).getBoundingClientRect();
          return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
        }, sel, aimMode);
        const lint = [];
        const devices = [];
        const overlays = {};
        const st = { pos: { x: #{vp['w'] / 2.0}, y: #{vp['h'] / 2.0} }, from: null, down: false, resting: null };
        st.from = st.pos;
        const misses = [];
        const dispatch = (#{DISPATCH_JS})(page, { aim: center, mobile: false, st, miss: (ev) => misses.push(ev) });
        const frames = [];
        const cursor = [];
        const boxes = [];
        const hasBoxes = #{shots} && await page.evaluate(() => typeof window.__cfBoxes === "function");
        for (let i = 0; i <= last; i++) {
          const virtualMs = await page.evaluate((ms) => window.__cfAdvance(ms), stepMs);
          await page.evaluate((now) => {
            window.__cfAnimStart = window.__cfAnimStart || new WeakMap();
            for (const anim of document.getAnimations()) {
              if (!window.__cfAnimStart.has(anim)) window.__cfAnimStart.set(anim, now);
              anim.pause();
              anim.currentTime = now - window.__cfAnimStart.get(anim);
            }
          }, virtualMs - #{START_MS});
          for (const ev of events[i] || []) await dispatch(ev);
          await page.evaluate(() => new Promise((r) => window.__cfRealRaf(() => window.__cfRealRaf(r))));
          let fresh = false;
          for (const key of await page.evaluate(() => window.__cfUx.overlays())) {
            if (!(key in overlays)) { overlays[key] = i; fresh = true; }
          }
          if (i >= first) {
            if (lintAt.has(i) || fresh) {
              const targets = st.resting ? [{ selector: st.resting, x: st.pos.x, y: st.pos.y }] : [];
              for (const f of await page.evaluate((t, b) => window.__cfUx.lint(t, b), targets, #{PrototypeUxLint::CAPTION_BAND})) lint.push(Object.assign({ frame: i }, f));
              for (const d of await page.evaluate(() => window.__cfUx.devices())) devices.push(Object.assign({ frame: i }, d));
            }
            if (#{shots}) frames.push(#{BrowserlessJs.screenshot_js('client')});
            if (hasBoxes) boxes.push(await page.evaluate(() => window.__cfBoxes()));
            cursor.push({ x: st.pos.x, y: st.pos.y, down: st.down });
          }
          st.down = false;
        }
        const endState = await page.evaluate(() => (window.CFStore && typeof window.CFStore.dump === "function") ? window.CFStore.dump() : null);
        if (context) await context.close();
        const firstSeen = Object.fromEntries(Object.entries(overlays).filter(([, f]) => f >= first));
        return { data: { frames, cursor, boxes, endState, blockedRequests, pageErrors, lint, devices, overlays: firstSeen, misses }, type: "application/json" };
      }
    JS
  end

  def strict_targets?(env = ENV) = env[STRICT_ENV] == '1'

  # One line per missing move, hover or wait target: the scene, the op and
  # its t_ms, and the selector.
  # Misses ready to report and keep: a census's raw tag and text become the
  # display label (after masking), so the page text is never stored.
  def display_misses(misses)
    Array(misses).map { |m| m.key?('tag') ? m.except('tag', 'text').merge('label' => miss_label(m)) : m }.uniq
  end

  # The element a census names, shaped for display only after masking: the
  # raw text is what a secret is matched against, so it is neither escaped
  # nor truncated in the page. A miss from an older capture carries `label`.
  def miss_label(miss)
    return miss['label'].to_s unless miss['tag']

    "<#{miss['tag']}> #{JSON.generate(miss['text'].to_s.gsub(/\s+/, ' ').strip[0, 40])}"
  end

  def miss_lines(misses, label)
    Array(misses).map do |m|
      op = "#{m['kind'] == 'wait_for' ? 'wait' : m['kind'].to_s.delete_suffix('_step')} op #{m['op']} at t_ms #{m['t_ms']}"
      if m['count']
        "#{label}: #{op} selector matches #{m['count']} elements, acted on index 0 #{miss_label(m)}: #{m['target']}"
      elsif m['kind'] == 'wait_for'
        "#{label}: #{op} never saw its selector visible within #{m['timeout_ms']}ms: #{m['target']}"
      elsif m['kind'] == 'wait'
        "#{label}: wait.selector timed out after #{m['ms']}ms: #{m['target']}"
      else
        "#{label}: #{m['kind'].delete_suffix('_step')} op #{m['op']} at t_ms #{m['t_ms']} matched nothing: #{m['target']}"
      end
    end
  end

  # The target diagnostics a capture ran with, kept beside its frames.
  MISSES_FILE = 'target-misses.json'

  # A cached capture is reused without filming, so strict targets re-read the
  # diagnostics it was filmed with: footage known to have missed a target
  # never passes a strict render. Without strict mode it stays silent (the
  # warning was printed when the scene was filmed).
  def recheck_misses!(out_dir, scene_id, strict: strict_targets?)
    path = File.join(out_dir, MISSES_FILE)
    return unless strict && File.file?(path)

    report_misses!(Array(JSON.parse(File.read(path))), "scene #{scene_id} (cached capture)", strict: true)
  rescue JSON::ParserError
    nil
  end

  # Prints each miss to stderr, then raises under strict targets, so a
  # scene that never reached its target never ships quietly.
  def report_misses!(misses, label, strict: strict_targets?, io: $stderr)
    lines = miss_lines(misses, label)
    return if lines.empty?

    lines.each { |l| io.puts("warning: #{l}") }
    raise TargetMissError, "#{lines.join('; ')} (#{STRICT_ENV}=1)" if strict
  end

  # Raises on any sign the page escaped the controlled environment.
  def check_result!(result, label)
    if result['viewportMismatch']
      raise ViewportMismatchError, "#{label}: page laid out at #{Array(result['viewportMismatch']).join('x')}, not the scene viewport"
    end

    if result['diagramNotReady']
      raise UnsupportedContentError, "#{label}: diagram screen never set __cfDiagramReady within #{DIAGRAM_READY_TIMEOUT_MS}ms " \
                                     "(last status: #{result['diagramNotReady']}; page errors: #{Array(result['pageErrors']).first(3).join('; ')})"
    end

    blocked = Array(result['blockedRequests'])
    raise UnsupportedContentError, "#{label}: network request #{blocked.first['url']} left the page" unless blocked.empty?

    idb = Array(result['pageErrors']).find { |msg| msg.include?('indexedDB') }
    raise UnsupportedContentError, "#{label}: indexedDB is not supported (#{idb})" if idb

    result
  end

  # Captures one scene into out_dir: NNNNNN.png frames, cursor.json, and
  # end-state.json. `session` responds to run_function; the CLI passes the
  # one from ChangeDocker.with_browserless.
  def capture(session:, html:, interactions:, duration_ms:, out_dir:, state:, prng_seed:, viewport: nil, fps: FPS, label: 'scene')
    frames = frame_count(duration_ms, fps)
    timeline = timeline!(interactions, frames, fps, label: label)
    events = timeline.events_by_frame
    lint_frames = PrototypeUxLint.lint_frames(WalkthroughTimeline.to_plan(timeline), frames)
    FileUtils.mkdir_p(out_dir)
    # The marker goes first, so a capture that fails part way never leaves
    # an older run's marker vouching for a mix of frames.
    FileUtils.rm_f(File.join(out_dir, 'end-state.json'))
    positions = []
    boxes = []
    findings = []
    devices = []
    overlays = {}
    misses = []
    end_state = nil
    # Each batch replays the scene from its seeded start, without screenshots
    # before its first frame, so the DOM, store, and clock it captures from are
    # exactly the ones the previous batch ended on.
    first = 0
    size = batch_size(viewport)
    while first < frames
      range = first...[ first + size, frames ].min
      first = range.end
      code = function_module(html: html, events: events, range: range, viewport: viewport, prng_seed: prng_seed, state: state, fps: fps,
                             lint: lint_frames)
      result = run_checked(session, code, viewport, label, frames: true)
      findings.concat(Array(result['lint']))
      devices.concat(Array(result['devices']))
      misses |= Array(result['misses'])
      overlays = Array(result['overlays']).to_h.merge(overlays)
      result['frames'].each_with_index do |b64, k|
        File.binwrite(File.join(out_dir, format('%06d.png', range.first + k + 1)), Base64.decode64(b64))
      end
      positions.concat(result['cursor'])
      Array(result['boxes']).each_with_index { |b, k| boxes << { 'frame' => range.first + k, 't_ms' => (frame_ms(fps) * (range.first + k)).round, 'boxes' => b } }
      end_state = result['endState']
      measured = result['frames'].sum(&:bytesize) / [ result['frames'].size, 1 ].max
      size = batch_size(viewport, bytes_per_frame: measured)
    end
    misses = display_misses(misses)
    File.write(File.join(out_dir, MISSES_FILE), JSON.pretty_generate(misses))
    report_misses!(misses, "scene #{label}")
    File.write(File.join(out_dir, 'cursor.json'), JSON.pretty_generate(cursor_path(positions)))
    write_boxes(out_dir, boxes, viewport)
    PrototypeUxLint.write(out_dir, PrototypeUxLint.scene_report(label, findings, overlays: overlays, devices: devices).merge('aim' => 'safe'))
    File.write(File.join(out_dir, 'end-state.json'), JSON.pretty_generate(end_state))
    out_dir
  end

  # The clip check's input: every captured frame's post-transform element
  # boxes, for a screen that reports them (window.__cfBoxes). A screen that
  # does not leaves no file, and a stale one from an older capture is removed.
  def write_boxes(out_dir, boxes, viewport)
    path = File.join(out_dir, 'boxes.json')
    FileUtils.rm_f(path)
    return if boxes.empty?

    vp = DEFAULT_VIEWPORT.merge(viewport || {})
    File.write(path, JSON.generate({ 'viewport' => { 'w' => vp['w'], 'h' => vp['h'] }, 'frames' => boxes }))
  end

  # Lints a scene whose frames are already cached, without screenshots: one
  # replay of the whole scene. It aims the cursor the way the cached frames
  # were aimed (an older report's `aim`, else control centres, as frames
  # captured before the lint existed were), so it reports what the cached
  # video actually shows. Writes and returns the scene report.
  def lint_only(session:, html:, interactions:, duration_ms:, out_dir:, state:, prng_seed:, viewport: nil, fps: FPS, label: 'scene',
                aim: PrototypeUxLint.prior_aim(out_dir))
    frames = frame_count(duration_ms, fps)
    timeline = timeline!(interactions, frames, fps, label: label)
    code = function_module(html: html, events: timeline.events_by_frame, range: 0...frames, viewport: viewport, prng_seed: prng_seed,
                           state: state, fps: fps, lint: PrototypeUxLint.lint_frames(WalkthroughTimeline.to_plan(timeline), frames),
                           shots: false, aim: aim)
    result = run_checked(session, code, viewport, label)
    report = PrototypeUxLint.scene_report(label, Array(result['lint']), overlays: result['overlays'] || {},
                                                 devices: Array(result['devices'])).merge('aim' => aim)
    PrototypeUxLint.write(out_dir, report)
    report
  end

  # A fresh /function call reconnects, so a viewport the last connection
  # failed to apply gets another chance before the capture fails.
  VIEWPORT_RETRIES = 2

  # Runs one batch and checks it: the page's laid-out size, and with
  # `frames`, every returned frame's pixel size, before any is written.
  def run_checked(session, code, viewport, label, frames: false)
    attempt = 0
    begin
      result = check_result!(run_with_retry(session, code, launch_args: launch_args(viewport)), label)
      check_frames!(result['frames'], viewport, label) if frames
      result
    rescue ViewportMismatchError
      attempt += 1
      raise if attempt > VIEWPORT_RETRIES

      retry
    end
  end

  # Raises when a returned frame is a PNG of a size other than the viewport's.
  def check_frames!(frames, viewport, label)
    want = frame_size(viewport)
    Array(frames).each do |b64|
      got = PngInfo.size(Base64.decode64(b64))
      raise ViewportMismatchError, "#{label}: frame is #{got.join('x')}, not #{want.join('x')}" if got && got != want
    end
  end

  # browserless occasionally drops a long /function response mid-body
  # (EOFError, ECONNRESET) on an otherwise healthy session. A batch is a pure
  # replay from its seeded start, so re-running it is safe.
  BATCH_RETRIES = 2
  # ECONNREFUSED is a dropped response too: the container died mid-request.
  # TimedOut is browserless's 408, raised before any result (so any frame)
  # comes back. PageEvent is a 400 carrying only a bare DOM event: the page
  # failed under the batch, not the batch's own script.
  DROPPED = [ EOFError, Errno::ECONNRESET, Errno::EPIPE, Errno::ECONNREFUSED, ChangeDocker::Browserless::TimedOut,
              ChangeDocker::Browserless::PageEvent ].freeze

  class BrowserlessGoneError < StandardError; end

  # Before each retry the container must still answer; if it does not, retrying
  # only talks into a void, so fail with a clear error instead.
  def run_with_retry(session, code, retries: BATCH_RETRIES, launch_args: nil, timeout_ms: nil)
    attempt = 0
    opts = { launch_args: launch_args, timeout_ms: timeout_ms }.compact
    begin
      opts.empty? ? session.run_function(code) : session.run_function(code, **opts)
    rescue *DROPPED => e
      attempt += 1
      raise if attempt > retries

      unless session.alive?
        raise BrowserlessGoneError, "browserless container gone (#{e.class}: #{e.message}); something removed it mid-render"
      end

      retry
    end
  end

  # -- storyboard driving --------------------------------------------------

  # max(min_ms, narration_start + measured_ms + pad_ms): a line that starts
  # late still ends inside its scene, which grows to fit it.
  def scene_duration(scene)
    timing = scene['timing'] || {}
    measured = scene.dig('narration', 'measured_ms').to_i
    [ timing['min_ms'].to_i, narration_start_ms(scene) + measured + timing.fetch('pad_ms', 0).to_i ].max
  end

  # The scene-relative start of the voice line in ms (`narration_start`
  # seconds, default 0).
  def narration_start_ms(scene)
    start = scene['narration_start']
    start.is_a?(Numeric) ? (start * 1000).round : 0
  end

  def sha256_file(path) = File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil

  # Why the capture driver skips a scene, or nil to capture it. Live scenes
  # and ai-broll scenes carry no screen.html; walkthrough_render.rb owns both.
  def skip_reason(scene)
    return 'ai-broll scene, rendered by walkthrough_render.rb' if scene['kind'] == 'ai-broll'
    return 'live scene, captured by walkthrough_render.rb' if scene.dig('screen', 'url')
    return 'compose scene, rendered in real time by walkthrough_compose.rb' if scene['kind'] == 'compose'
    return nil if WalkthroughElement.element?(scene)
    return 'no screen.html to capture' if scene.dig('screen', 'html').to_s.empty?

    nil
  end

  # Resolves a scene's starting state and frames_key, recursing through its
  # from_scene chain via that scene's cached end-state.json.
  def prepare(board, scene, root, memo = {}, final: false, kit_dist: nil)
    return memo[scene['id']] if memo[scene['id']]
    return memo[scene['id']] = prepare_element(board, scene, root) if WalkthroughElement.element?(scene)

    store = scene['store'] || {}
    seed_path = store['seed'] && File.join(root, store['seed'])
    seed = seed_path && File.file?(seed_path) ? JSON.parse(File.read(seed_path)) : {}
    from = nil
    if store['from_scene']
      parent = board['scenes'].find { |s| s['id'] == store['from_scene'] } || raise(ArgumentError, "unknown from_scene #{store['from_scene']}")
      parent_end = File.join(prepare(board, parent, root, memo, final: final, kit_dist: kit_dist)[:out_dir], 'end-state.json')
      raise ArgumentError, "capture #{parent['id']} before #{scene['id']}" unless File.file?(parent_end)

      from = JSON.parse(File.read(parent_end))
    end
    state = resolve_state(seed, from_end_state: from, patch: store['patch'])
    html_path = File.join(root, scene.dig('screen', 'html'))
    prng = store['prng_seed'] || default_prng_seed(scene['id'])
    remap = final_remap(scene, root, final)
    inline_root = allowed_roots(root, kit_dist)
    key = frames_key(html: sha256_file(html_path), inlined: Digest::SHA256.hexdigest(inline_screen(html_path, remap: remap, root: inline_root)),
                     tokens: board['tokens_css_sha256'], interactions: scene['interactions'] || [],
                     viewport: scene_viewport(board, scene), stage: WalkthroughSharpness.stage_size(board, scene),
                     fps: board_fps(board), duration_ms: scene_duration(scene),
                     seed: seed_path && sha256_file(seed_path),
                     mock_store: sha256_file(File.join(root, 'screens', 'mock-store.js')),
                     state: WalkthroughCache.key(state), prng_seed: prng, **(remap.empty? ? {} : { images: remap }),
                     **(WalkthroughEnvironment.environment?(scene) ? { desktop_kit: WalkthroughEnvironment.version } : {}),
                     **(WalkthroughDiagram.diagram?(scene) ? WalkthroughDiagram.key_material : {}),
                     **timeline_material(scene['interactions']),
                     **(WalkthroughBrowserFrame.browser?(scene) ? { frame: WalkthroughBrowserFrame.material(scene) } : {}))
    memo[scene['id']] = { key: key, state: state, prng_seed: prng, html_path: html_path, remap: remap, root: root, inline_root: inline_root,
                          out_dir: File.join(root, '.cache', 'frames', key) }
  end

  # An element scene has no screen file: its page is built in memory from
  # the (anchor-resolved) scene, so the key covers the page itself. Raises
  # WalkthroughElement::TimingError while an anchor is unresolved.
  def prepare_element(board, scene, root)
    html = WalkthroughElement.screen(scene, root: root, board: board)
    prng = default_prng_seed(scene['id'])
    sha = Digest::SHA256.hexdigest(html)
    key = frames_key(html: sha, inlined: sha, tokens: board['tokens_css_sha256'], interactions: [], viewport: scene_viewport(board, scene),
                     stage: WalkthroughSharpness.stage_size(board, scene), fps: board_fps(board), duration_ms: scene_duration(scene),
                     state: WalkthroughCache.key({}), prng_seed: prng, **WalkthroughElement.key_material)
    { key: key, state: {}, prng_seed: prng, html: html, html_path: nil, remap: {}, root: root, inline_root: root,
      out_dir: File.join(root, '.cache', 'frames', key) }
  end

  # The page a prepared scene captures: an element scene's in-memory page,
  # else its screen file with every local asset inlined.
  def prepared_html(prep, remap: {}, root: prep[:inline_root]) = prep[:html] || inline_screen(prep[:html_path], remap: remap, root: root)

  # Records a scene's scripted motion into its frames cache, writing the
  # end-state.json that from_scene dependents resolve against.
  def capture_motion(board, scene, prep, session)
    duration = scene_duration(scene)
    puts "#{scene['id']}: capturing #{frame_count(duration, board_fps(board))} frames"
    capture(session: session, html: prepared_html(prep), interactions: scene['interactions'] || [],
            duration_ms: duration, out_dir: prep[:out_dir], state: prep[:state], prng_seed: prep[:prng_seed],
            viewport: scene_viewport(board, scene), fps: board_fps(board), label: scene['id'])
    WalkthroughBrowserFrame.frame_dir!(board, scene, prep[:out_dir], work: prep[:root]) if WalkthroughBrowserFrame.browser?(scene)
  end

  # A still of a from_scene dependent needs each ancestor's post-interaction
  # end state, which only a motion capture writes; capture any that are
  # missing, root first, so stills-first review works on a fresh cache.
  def ensure_parents(board, scene, root, memo, session, kit_dist: nil)
    parent_id = (scene['store'] || {})['from_scene']
    return unless parent_id

    parent = board['scenes'].find { |s| s['id'] == parent_id } || raise(ArgumentError, "unknown from_scene #{parent_id}")
    ensure_parents(board, parent, root, memo, session, kit_dist: kit_dist)
    prep = prepare(board, parent, root, memo, kit_dist: kit_dist)
    capture_motion(board, parent, prep, session) unless File.file?(File.join(prep[:out_dir], 'end-state.json'))
  end
end

if __FILE__ == $PROGRAM_NAME
  board_path = ARGV[0] || abort('usage: prototype_capture.rb walkthrough/<slug>/storyboard.json [--scene <id>] [--still] ' \
                                '[--target <name> [--repo DIR]]')
  only = ARGV.include?('--scene') ? ARGV[ARGV.index('--scene') + 1] : nil
  still = ARGV.include?('--still')
  board = JSON.parse(File.read(board_path))
  root = File.dirname(File.expand_path(board_path))
  WalkthroughCache.ensure_gitignore(root)
  # Target mode (spec 0.18.0): build the kit, refuse stale output, and allow
  # the kit's dist/ beside the slug dir. No target leaves everything as it was.
  target = ARGV.include?('--target') ? ARGV[ARGV.index('--target') + 1] : board['target']
  kit_dist = nil
  if target
    repo = ARGV.include?('--repo') ? File.expand_path(ARGV[ARGV.index('--repo') + 1]) : Dir.pwd
    begin
      kit_dist = PrototypeCapture.prepare_target!(repo, target)
    rescue StandardError => e
      abort "prototype_capture: #{e.message}"
    end
  end
  scenes = board['scenes'].sort_by { |s| s['order'].to_i }
  ChangeDocker.with_browserless(network: nil) do |session|
    memo = {}
    scenes.each do |scene|
      next if only && scene['id'] != only
      reason = PrototypeCapture.skip_reason(scene)
      next puts("#{scene['id']}: #{reason}") if reason

      PrototypeCapture.ensure_parents(board, scene, root, memo, session, kit_dist: kit_dist) if still
      prep = PrototypeCapture.prepare(board, scene, root, memo, kit_dist: kit_dist)
      if still
        dir = File.join(root, '.cache', 'stills', scene['id'])
        PrototypeCapture.capture(session: session, html: PrototypeCapture.prepared_html(prep), interactions: [],
                                 duration_ms: PrototypeCapture.frame_ms, out_dir: dir, state: prep[:state],
                                 prng_seed: prep[:prng_seed], viewport: PrototypeCapture.scene_viewport(board, scene), label: scene['id'])
        puts "#{scene['id']}: still #{File.join(dir, '000001.png')}"
        next
      end
      if PrototypeCapture.cached?(board, scene, prep[:out_dir])
        puts "#{scene['id']}: cached #{prep[:key][0, 12]}"
        next
      end
      PrototypeCapture.capture_motion(board, scene, prep, session)
    end
  end
end
