# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'shellwords'
require 'open3'
require_relative 'b_roll'
require_relative 'change_docker'
require_relative 'path_canon'
require_relative 'prototype_capture'
require_relative 'prototype_imagegen'
require_relative 'prototype_ux_lint'
require_relative 'walkthrough_cache'
require_relative 'walkthrough_deliverables'
require_relative 'walkthrough_share'
require_relative 'walkthrough_draft_board'
require_relative 'walkthrough_captions'
require_relative 'walkthrough_clipcheck'
require_relative 'elevenlabs'
require_relative 'ffmpeg_watchdog'
require_relative 'key_project'
require_relative 'walkthrough_env'
require_relative 'walkthrough_ffmpeg'
require_relative 'walkthrough_housekeeping'
require_relative 'walkthrough_live'
require_relative 'walkthrough_manifest'
require_relative 'walkthrough_render_split'
require_relative 'walkthrough_roast'
require_relative 'walkthrough_craft'
require_relative 'walkthrough_loudness'
require_relative 'walkthrough_storyboard'

# Orchestrates one walkthrough render: validate, estimate, generate missing
# narration, images, frames, and music, rebuild the manifest, then assemble
# from the cache with two FFmpeg passes in FFMPEG_IMAGE. Assembly reads the
# cache only; a missing entry there is a hard error. Every provider and the
# docker runner are injectable so the flow tests without network or docker.
module WalkthroughRender
  WORK = '/work'
  CURSOR_PNG = File.join(__dir__, 'vendor', 'walkthrough', 'cursor.png')

  class MissingCacheError < StandardError; end
  class FfmpegError < StandardError; end
  class SpendCeilingError < StandardError; end
  Refused = WalkthroughRenderSplit::Refused
  PaidMissOnTask = WalkthroughRenderSplit::PaidMissOnTask
  BelowResourceFloor = WalkthroughRenderSplit::BelowResourceFloor

  DEFAULT_PROVIDERS = {
    tts: ->(**kw) { ElevenLabs.tts(**kw) },
    music: ->(**kw) { ElevenLabs.music(**kw) },
    image: ->(**kw) { PrototypeImagegen.generate(**kw) },
    broll: ->(**kw) { BRoll.generate_or_fallback(**kw) },
    browser: ->(&blk) { ChangeDocker.with_browserless(network: nil, &blk) },
    capture: ->(**kw) { PrototypeCapture.capture(**kw) },
    lint: ->(**kw) { PrototypeCapture.lint_only(**kw) },
    live_browser: lambda { |opts, &blk|
      ChangeDocker.with_browserless(network: opts['network'], add_hosts: opts['add_hosts'] || [], &blk)
    },
    live_login: ->(**kw) { WalkthroughLive.login(**kw) },
    live_capture: ->(**kw) { WalkthroughLive.capture(**kw) },
    roast: ->(**kw) { Roast.critique(**kw) },
    docker: ->(argv) { Open3.capture2e(*argv) },
    free_bytes: ->(root) { WalkthroughHousekeeping.free_bytes(root) },
    vm_free_bytes: -> { WalkthroughHousekeeping.vm_free_bytes },
    # Pass 2 runs under a watchdog that kills it once its output clock passes
    # the timeline (FfmpegWatchdog); same [output, status] contract as docker.
    ffmpeg_watch: ->(argv, **kw) { FfmpegWatchdog.run(argv, **kw) }
  }.freeze
  # Set to write pass 2's argv, filter graph and the pass 1 loudness measurement
  # into the render dir, for diagnosing a failed assembly.
  DEBUG_ENV = 'CF_WALKTHROUGH_DEBUG'
  # The render box split; at most one per invocation.
  SPLIT_FLAGS = %w[--generate-only --remote-task --roast-only --remote].freeze

  class Run
    include WalkthroughRenderSplit

    attr_reader :root

    # rubocop:disable Metrics/ParameterLists
    def initialize(root, scene: nil, final: false, providers: {}, out: $stdout, board: nil, max_usd: nil,
                   burn_captions: false, gates: {}, recapture: false, final_only: false, silent: false, provisional: false,
                   filmed: nil, key_cwd: Dir.pwd, generate_only: false, remote_task: false, roast_only: false, resource_gate: nil)
      # rubocop:enable Metrics/ParameterLists
      @root = File.expand_path(root)
      # The directory every paid call looks its key up against (--project).
      @key_cwd = key_cwd
      @gates = { allow_ux: false, allow_roast: false, roast: true, roast_max_usd: WalkthroughRoast::DEFAULT_CEILING_USD }.merge(gates)
      @only = scene
      @recapture = recapture
      # Live scene id => frames key filmed by this invocation. The silent cut
      # shares it with its draft, so --recapture films each key once.
      @filmed = filmed || {}
      @personas = {}
      # --final-only is a final with no intermediate cut; silent is the free
      # first cut a draft run renders before paid audio (WalkthroughDraftBoard).
      @final_only = final_only
      @final = final || final_only
      @silent = silent
      @provisional = provisional
      @providers = providers
      @burn_captions = burn_captions
      # The render split (WalkthroughRenderSplit): a task never pays, never
      # roasts, never films live, and never writes the authored files back.
      @generate_only = generate_only
      @remote_task = remote_task
      @roast_only = roast_only
      @resource_gate = resource_gate
      @gates = @gates.merge(roast: false) if remote_task
      max_usd = 0.0 if remote_task
      @p = DEFAULT_PROVIDERS.merge(providers)
      @p.merge!(WalkthroughRenderSplit.task_providers) if remote_task
      # An injected docker runner also runs pass 2 unless a watcher is given.
      @p[:ffmpeg_watch] = ->(argv, **) { @p[:docker].call(argv) } if providers.key?(:docker) && !providers.key?(:ffmpeg_watch)
      @out = out
      @cache = File.join(@root, '.cache')
      @board_path = File.join(@root, 'storyboard.json')
      @source = board || WalkthroughStoryboard.load(@board_path)
      @board = silent ? @source : WalkthroughDraftBoard.with_placeholders(@source)
      # An explicit --max-usd caps every paid call in the run (narration,
      # music, images, b-roll, roast); without one only b-roll has a ceiling.
      @max_usd = max_usd
      @budget = BRoll::Budget.new(max_usd || BRoll::DEFAULT_CEILING_USD)
    end

    # Every progress line passes through the env-value mask.
    def say(line)
      @out.puts(secrets.mask(line))
    end

    def secrets = @secrets ||= WalkthroughLive::Secrets.new(WalkthroughLive.env_names(@board))

    def scenes = WalkthroughStoryboard.scenes(@board)

    def targeted?(scene) = @only.nil? || scene['id'] == @only

    def voice = @board['voice'] || {}

    # -- estimate ---------------------------------------------------------

    def audio_cached?(scene)
      File.file?(WalkthroughCache.path(@cache, :audio, WalkthroughStoryboard.audio_key(@board, scene), 'mp3'))
    end

    def narrated?(scene) = !scene.dig('narration', 'text').to_s.strip.empty?

    def image_quality(img) = @final ? PrototypeImagegen::QUALITY_FINAL : (img['quality'] || PrototypeImagegen::QUALITY_DRAFT)

    def image_requests(scene)
      Array(scene['images']).map do |img|
        { prompt: img['prompt'].to_s, size: img['size'] || WalkthroughStoryboard::DEFAULT_IMAGE_SIZE,
          quality: image_quality(img), model: img['model'] || PrototypeImagegen::MODEL,
          refs: Array(img['refs']).map { |r| File.join(@root, r) } }
      end
    end

    def image_cached?(req)
      key = PrototypeImagegen.asset_key(**req.slice(:prompt, :size, :quality, :refs, :model))
      File.file?(WalkthroughCache.path(@cache, :images, key, 'png'))
    end

    def broll?(scene) = WalkthroughStoryboard.broll?(scene)

    def broll_args(scene)
      spec = WalkthroughStoryboard.broll_spec(scene)
      { source_image: File.join(@root, spec['source_image']), prompt: spec['prompt'].to_s, seconds: spec['seconds'], model: spec['model'] }
    end

    def broll_cached?(scene)
      BRoll.mode_for(@cache, 'static', **broll_args(scene)) == 'generated'
    end

    def music_block = { prompt: @board.dig('music', 'prompt'), composition_plan: @board.dig('music', 'composition_plan'),
                        model: @board.dig('music', 'model') }

    # The bed is generated for the span from music.start to the end.
    def music_ms(total_ms) = ElevenLabs.clamp_music_ms(WalkthroughStoryboard.music_length_ms(@board, total_ms))

    def music_path(total_ms)
      len = music_ms(total_ms)
      WalkthroughCache.path(@cache, :music, ElevenLabs.music_key(music_block, len), 'mp3')
    end

    def estimate
      todo = scenes.select { |s| targeted?(s) }
      chars = todo.select { |s| narrated?(s) && !audio_cached?(s) }.sum { |s| s.dig('narration', 'text').length }
      total = WalkthroughStoryboard.timeline(@board)['total_ms']
      music_ms = @board['music'] && !File.file?(music_path(total)) ? music_ms(total) : 0
      images = todo.flat_map { |s| image_requests(s) }.reject { |r| image_cached?(r) }
      clips = todo.select { |s| broll?(s) && !broll_cached?(s) }.map { |s| { seconds: WalkthroughStoryboard.broll_spec(s)['seconds'] } }
      est = { audio: ElevenLabs.estimate(chars: chars, music_ms: music_ms, model: voice['model']),
              images: PrototypeImagegen.estimate(images) }
      @paid_audio_pending = chars.positive? || music_ms.positive?
      say(ElevenLabs.format_estimate(est[:audio]))
      say("OpenAI estimate: #{est[:images][:line]}")
      unless clips.empty?
        est[:broll] = BRoll.estimate(clips)
        say("Google estimate: #{est[:broll][:line]} (ceiling $#{format('%.2f', @budget.ceiling)})")
      end
      @estimated_music_usd = est[:audio][:music_usd]
      @estimated_usd = (est[:audio][:total_usd] + est[:images][:usd] + est.dig(:broll, :usd).to_f).round(4)
      est
    end

    # -- generation -------------------------------------------------------

    def generate_audio
      scenes.each do |scene|
        next unless narrated?(scene)

        key = WalkthroughStoryboard.audio_key(@board, scene)
        align = WalkthroughCache.path(@cache, :audio, key, 'alignment.json')
        if audio_cached?(scene) || !targeted?(scene)
          scene['narration']['measured_ms'] = ElevenLabs.measured_from(align) if File.file?(align)
          next
        end
        say("#{scene['id']}: narrating")
        res = @p[:tts].call(text: scene['narration']['text'], voice_id: voice['voice_id'], model: voice['model'],
                            output_format: voice['output_format'], settings: voice['settings'] || {},
                            pronunciations: voice['pronunciations'], cache_root: @cache, key_cwd: @key_cwd)
        scene['narration']['measured_ms'] = res[:measured_ms]
      end
    end

    # Ops anchored on a spoken word get their t_ms from the narration just
    # generated, so a missing word fails here, before any paid image,
    # b-roll, or music call.
    def resolve_anchors!
      WalkthroughStoryboard.resolve_anchors(@board, @cache).each { |w| say("warning: #{w}") }
    end

    # validate! ran on the authored measured_ms; a navigate scene's line
    # is only known once its audio is measured, so recheck before capture.
    def navigate_fit!
      errors = WalkthroughStoryboard.navigate_fit_report(@board)
      raise WalkthroughStoryboard::ValidationError, errors.join("\n") unless errors.empty?
    end

    def generate_images
      attempts = PrototypeImagegen::Attempts.new
      scenes.select { |s| targeted?(s) }.each do |scene|
        image_requests(scene).reject { |r| image_cached?(r) }.each do |req|
          say("#{scene['id']}: image")
          @p[:image].call(**req, cache_root: @cache, screen: scene['id'], attempts: attempts, key_cwd: @key_cwd)
        end
      end
    end

    # Generates each targeted ai-broll clip (falling back to Ken Burns or the
    # static still on any failure) and writes its frame sequence under the
    # scene's frames key, like a captured scene.
    def generate_broll
      scenes.select { |s| targeted?(s) && broll?(s) }.each do |scene|
        spec = WalkthroughStoryboard.broll_spec(scene)
        res = if broll_cached?(scene)
                { mode: 'generated', path: BRoll.cached_path(@cache, BRoll.asset_key(**broll_args(scene))) }
        elsif @silent
                { mode: spec['fallback'], path: nil, reason: 'the silent cut never generates' }
        else
                @p[:broll].call(**broll_args(scene), fallback: spec['fallback'], cache_root: @cache, budget: @budget, key_cwd: @key_cwd)
        end
        say(res[:mode] == 'generated' ? "#{scene['id']}: b-roll generated" : "#{scene['id']}: b-roll #{res[:mode]} fallback (#{res[:reason]})")
        broll_frames(scene, res)
      end
    end

    def broll_frames(scene, res)
      key = WalkthroughStoryboard.broll_keys(@board, scene, @root)['frames_key']
      out_dir = File.join(@cache, 'frames', key)
      return if File.file?(File.join(out_dir, 'cursor.json'))

      frames = scene_frames(scene)
      BRoll.make_frames(mode: res[:mode], input: res[:path] || broll_args(scene)[:source_image], out_dir: out_dir, work: @root,
                        width: viewport['w'], height: viewport['h'], fps: fps, frames: frames, docker: @p[:docker])
      overlay_frames(out_dir, File.join(@root, scene.dig('broll', 'overlay'))) if scene.dig('broll', 'overlay')
    rescue StandardError
      # cursor.json is the completion marker: a failed overlay must not leave
      # it behind, or the next render reuses the frames without their title.
      FileUtils.rm_f(File.join(out_dir, 'cursor.json'))
      raise
    end

    # A b-roll `overlay` (a transparent PNG at the viewport size, such as a
    # title) is composited onto every frame, so the clip itself stays cached.
    # The frames are root-owned, so the composite runs in the ffmpeg image.
    def overlay_frames(out_dir, overlay)
      dir = BRoll.container(out_dir, @root)
      d = Shellwords.escape(dir)
      img = Shellwords.escape(BRoll.container(overlay, @root))
      script = "mkdir -p #{d}/ov && ffmpeg -loglevel error -i #{d}/%06d.png -i #{img} " \
               "-filter_complex overlay -start_number 1 -y #{d}/ov/%06d.png && mv #{d}/ov/*.png #{d}/ && rmdir #{d}/ov"
      output, status = @p[:docker].call(ChangeDocker.run_command(network: 'none', image: ChangeDocker::FFMPEG_IMAGE, entrypoint: 'sh',
                                                                  args: [ '-c', script ], mounts: { @root => BRoll::WORK }, user: :host))
      raise FfmpegError, "b-roll overlay failed:\n#{output.to_s.lines.last(5).join}" unless status.success?
    end

    # Captures in storyboard order, so a from_scene dependency (always a
    # lower order) is captured before the scenes that start from it. The
    # browser container opens only when at least one scene needs frames.
    # Prototype scenes and live scenes run in separate browser containers:
    # the prototype one stays offline, the live one gets the board's
    # browser options (network, extra hosts).
    def capture_frames
      with_session { |session| capture_all(session) } if capture_needed?(live: false)
      if capture_needed?(live: true)
        recapture_notice
        with_live_session { |session| capture_live(session) }
      end
      clip_check!
    end

    # The free clip check over every captured frame of each scene that
    # recorded element boxes (scripts/walkthrough_clipcheck.rb). Fill is a
    # warning; a crossing, an overflow, or text under the minimum refuses.
    def clip_check!
      memo = {}
      results = scenes.select { |s| capture_target?(s) && !broll?(s) && !live?(s) }.filter_map do |scene|
        WalkthroughClipcheck.check_dir(prep(scene, memo)[:out_dir], scene['id'])&.then { |r| [ scene['id'], r ] }
      end
      results.each { |_, r| r[:warnings].each { |w| say("warning: #{w}") } }
      say("clip check: #{WalkthroughClipcheck.summary(results)}")
      refusals = results.flat_map { |_, r| r[:refusals] }
      raise WalkthroughClipcheck::ClipError, "clip check:\n#{refusals.join("\n")}" unless refusals.empty?
    end

    def capture_needed?(live: false)
      memo = {}
      scenes.any? do |scene|
        next false unless capture_target?(scene) && !broll?(scene) && live?(scene) == live

        recapture?(scene) || !captured?(scene, prep(scene, memo))
      rescue ArgumentError
        true
      end
    end

    # Just before a run films the live app (the silent cut, then the
    # narrated draft), which live scenes it will recapture and why, keyed
    # on the board that run films, so a key change (a toolkit upgrade, an
    # edit upstream) never recaptures a film against a drifted site
    # unannounced.
    def recapture_notice
      memo = {}
      # A navigate pair films as one run, so either half targeted or stale
      # recaptures both, as in capture_live.
      lines = scenes.flat_map do |scene|
        next [] unless live?(scene) && !WalkthroughLive.pair_parent(@board, scene)

        halves = [ scene, WalkthroughLive.pair_next(@board, scene) ].compact
        next [] unless halves.any? { |s| capture_target?(s) }
        forced = halves.any? { |s| recapture?(s, memo) }
        next [] if !forced && halves.all? { |s| captured?(s, prep(s, memo)) }

        halves.map { |s| "#{s['id']} (#{recapture_why(s, memo, forced)})" }
      rescue ArgumentError
        []
      end
      return if lines.empty?

      say("live recapture: #{lines.size} scene(s) will film the live app again:")
      lines.each { |l| say("  #{l}") }
    end

    # Captured in real time in the live browser: a live or compose scene.
    def live?(scene) = WalkthroughLive.realtime?(scene)

    def prep(scene, memo) = WalkthroughStoryboard.prepare_frames(@board, scene, @root, memo, final: @final)

    # A live scene's key cannot see the app change, so it recaptures only on
    # --recapture (every live scene, changed or not), or when --scene names it
    # or a scene it takes its session from. A key this invocation already
    # filmed (in the silent cut) is fresh, so it is not filmed twice.
    def recapture?(scene, memo = {})
      return false unless live?(scene) && (@recapture || (!@only.nil? && capture_target?(scene)))

      @filmed[scene['id']] != prep(scene, memo)[:key]
    rescue ArgumentError
      true
    end

    # Why a live scene films again: the flag that forced it, plus the key
    # input that moved when its frames are stale too.
    def recapture_why(scene, memo, forced)
      why = captured?(scene, prep(scene, memo)) ? nil : WalkthroughLive.recapture_reason(@root, scene['id'], prep(scene, memo))
      return why unless forced

      [ @recapture ? 'forced by --recapture' : 'forced by --scene', why ].compact.join('; ')
    end

    # A targeted scene, or any scene whose from_scene chain reaches one: a
    # regenerated scene can change its end state, which re-keys every
    # downstream dependent, so those must be captured too or assembly misses.
    def capture_target?(scene, seen = {})
      return true if targeted?(scene)

      parent_id = scene.dig('store', 'from_scene') || WalkthroughLive.parent_id(scene)
      return false if parent_id.nil? || seen[parent_id]

      seen[parent_id] = true
      parent = scenes.find { |s| s['id'] == parent_id }
      !parent.nil? && capture_target?(parent, seen)
    end

    # A prototype capture also has to match the board's frame size; a
    # wrong-size one is recaptured rather than reused.
    def captured?(scene, prep)
      return File.file?(File.join(prep[:out_dir], 'end-state.json')) if live?(scene)

      PrototypeCapture.cached?(@board, scene, prep[:out_dir])
    end

    def with_session(&blk) = @p[:browser].call(&blk)

    def with_live_session(&blk) = @p[:live_browser].call(WalkthroughLive.browser_opts(@board), &blk)

    # Captures live scenes in order, so a session_from_scene parent recorded
    # this run hands its end session straight to the scenes after it. A
    # navigate pair (a tap with navigate: true and the next scene) captures
    # as one continuous run when either half needs it; the second half is
    # never captured on its own.
    def capture_live(session)
      memo = {}
      sessions = {}
      scenes.each do |scene|
        next unless live?(scene)
        next if WalkthroughLive.pair_parent(@board, scene)

        nxt = WalkthroughLive.pair_next(@board, scene)
        halves = [ scene, nxt ].compact
        next unless halves.any? { |s| capture_target?(s) }
        if halves.all? { |s| captured?(s, prep(s, memo)) && !recapture?(s, memo) }
          halves.each { |s| WalkthroughLive.recheck_misses!(prep(s, memo)[:out_dir], s['id']) }
          next
        end

        say("#{scene['id']}: capturing #{scene_frames(scene)} live frames#{" with #{nxt['id']} as one navigate run" if nxt}")
        start = start_session(session, scene, sessions)
        pair = nxt ? { next_scene: nxt, next_out_dir: prep(nxt, memo)[:out_dir] } : {}
        ended = @p[:live_capture].call(**live_args(session, scene, prep(scene, memo)[:out_dir], start), compose: compose_spec(scene, memo), **pair)
        refilmed.concat(halves.map { |s| s['id'] })
        sessions[(nxt || scene)['id']] = ended
        halves.each do |s|
          WalkthroughLive.record_inputs(@root, s['id'], prep(s, memo))
          @filmed[s['id']] = prep(s, memo)[:key]
        end
      end
    end

    # A compose scene's fields: explicit, or the link its source scene caught.
    def compose_spec(scene, memo)
      return nil unless WalkthroughLive.compose?(scene)

      from = scene.dig('compose', 'from_scene')
      path = from && File.join(prep(scenes.find { |s| s['id'] == from }, memo)[:out_dir], 'links.json')
      WalkthroughCompose.resolve(scene, links: path && File.file?(path) ? JSON.parse(File.read(path)) : nil)
    rescue ArgumentError => e
      raise WalkthroughLive::CaptureError, e.message
    end

    def live_args(session, scene, out_dir, start)
      { session: session, board: @board, scene: scene, out_dir: out_dir, secrets: secrets, browser_session: start,
        docker: @p[:docker], work: @root }
    end

    # The session a live scene starts from: a persona's login (once per
    # persona per run), an earlier scene's end session (replayed without
    # frames when that scene is cached; the second half of a navigate pair
    # replays the whole run), or none, a fresh logged-out session.
    def start_session(session, scene, sessions)
      if (name = scene['persona'])
        @personas[name] ||= begin
          say("persona #{name}: logging in")
          @p[:live_login].call(session: session, board: @board, persona: @board['personas'].fetch(name), secrets: secrets)
        end
      elsif (from = scene['session_from_scene'])
        sessions[from] ||= replay(session, scenes.find { |s| s['id'] == from }, sessions)
      end
    end

    def replay(session, scene, sessions)
      head = WalkthroughLive.pair_parent(@board, scene)
      return replay_run(session, head, scene, sessions) if head

      say("#{scene['id']}: replaying for its session")
      @p[:live_capture].call(**live_args(session, scene, nil, start_session(session, scene, sessions)), shots: false)
    end

    def replay_run(session, head, scene, sessions)
      say("#{head['id']} and #{scene['id']}: replaying the navigate run for its session")
      @p[:live_capture].call(**live_args(session, head, nil, start_session(session, head, sessions)), shots: false,
                                                                                                     next_scene: scene, next_out_dir: nil)
    end

    # --final swaps each draft image for its high-quality twin by content key;
    # a screen that references a stable path never matches, so say so and go on.
    def warn_unmatched_remap(scene, prep)
      PrototypeCapture.unmatched_remap(prep[:html_path], prep[:remap]).each do |draft|
        say("warning: #{scene['id']}: final image not inlined, #{scene.dig('screen', 'html')} does not reference images/#{draft}.png; " \
            'the screen keeps whatever its own asset path holds')
      end
    end

    def capture_all(session)
      memo = {}
      scenes.each do |scene|
        next if broll?(scene) || live?(scene)

        prep = prep(scene, memo)
        next unless capture_target?(scene)

        if captured?(scene, prep)
          PrototypeCapture.recheck_misses!(prep[:out_dir], scene['id'])
          next
        end

        warn_unmatched_remap(scene, prep)
        duration = PrototypeCapture.scene_duration(scene)
        say("#{scene['id']}: capturing #{scene_frames(scene)} frames")
        @p[:capture].call(session: session, html: PrototypeCapture.prepared_html(prep, remap: prep[:remap], root: prep[:root]),
                          interactions: scene['interactions'] || [], duration_ms: duration, out_dir: prep[:out_dir],
                          state: prep[:state], prng_seed: prep[:prng_seed], viewport: PrototypeCapture.scene_viewport(@board, scene), fps: fps,
                          label: scene['id'])
        refilmed << scene['id']
        frame!(scene, prep)
      end
    end

    # A browser-framed environment scene is composited in place once
    # captured, in the pinned FFmpeg container.
    def frame!(scene, prep)
      return unless WalkthroughBrowserFrame.browser?(scene)

      WalkthroughBrowserFrame.frame_dir!(@board, scene, prep[:out_dir], work: @root, docker: @p[:docker])
    end

    def fps = WalkthroughStoryboard.fps(@board)

    # The scene ids captured since the last delivery, for its summary.
    def refilmed = @refilmed ||= []

    def viewport = @board['viewport'] || PrototypeCapture::DEFAULT_VIEWPORT

    def scene_frames(scene) = PrototypeCapture.frame_count(WalkthroughLive.duration_ms(@board, scene), fps)

    def generate_music(total_ms)
      return unless @board['music']
      return if File.file?(music_path(total_ms))

      recheck_music_spend!(music_ms(total_ms))
      say('music: composing')
      @p[:music].call(**music_block, length_ms: music_ms(total_ms), cache_root: @cache, key_cwd: @key_cwd)
    end

    # -- assembly (cache only) -----------------------------------------------

    def relative(path) = path.delete_prefix("#{@root}/")

    def container(path) = File.join(WORK, relative(path))

    def host_path(container_path) = File.join(@root, container_path.delete_prefix("#{WORK}/"))

    def require_file!(path, what)
      raise MissingCacheError, "#{what} missing from cache: #{relative(path)}" unless File.file?(path)

      path
    end

    # Resolves every cached input the render needs, raising on any gap.
    def assembly_inputs(manifest)
      by_id = scenes.to_h { |s| [ s['id'], s ] }
      manifest['scenes'].map do |entry|
        scene = by_id.fetch(entry['id'])
        key = entry['frames_key'] or raise MissingCacheError, "#{entry['id']}: frames not captured"
        dir = File.join(@cache, 'frames', key)
        require_file!(File.join(dir, '000001.png'), "#{entry['id']} frames")
        cursor = JSON.parse(File.read(require_file!(File.join(dir, 'cursor.json'), "#{entry['id']} cursor path")))
        taps_file = File.join(dir, 'taps.json')
        taps = File.file?(taps_file) ? JSON.parse(File.read(taps_file)) : nil
        audio = align = nil
        if narrated?(scene)
          audio = require_file!(WalkthroughCache.path(@cache, :audio, entry['audio_key'], 'mp3'), "#{entry['id']} narration")
          align = JSON.parse(File.read(require_file!(WalkthroughCache.path(@cache, :audio, entry['audio_key'], 'alignment.json'),
                                                     "#{entry['id']} alignment")))
        end
        scene_ms = (entry['start_frame'] * 1000.0 / fps).round
        { entry: entry, scene: scene, dir: dir, cursor: cursor, taps: taps, audio: audio, alignment: align,
          scene_ms: scene_ms, offset_ms: scene_ms + PrototypeCapture.narration_start_ms(scene) }
      end
    end

    def aligned(inputs) = inputs.select { |i| i[:alignment] }

    # total_ms is the film's end, the latest a held cue may stay up. The SRT
    # is the one source for the burn, the soft track, and the VTT sidecar.
    def captions(inputs, total_ms = nil)
      # Cues never straddle a scene change: each scene packs its own words.
      cue_list = WalkthroughCaptions.no_overlap(aligned(inputs).flat_map do |i|
        WalkthroughCaptions.cues(WalkthroughCaptions.word_spans(i[:alignment], offset_ms: i[:offset_ms]))
      end)
      hold = WalkthroughDevice.caption_hold_ms(@board)
      cue_list = WalkthroughCaptions.hold(cue_list, max_ms: hold, end_ms: total_ms) if hold
      WalkthroughCaptions.srt(cue_list)
    end

    def duck_spans(inputs)
      WalkthroughCaptions.duck_spans(aligned(inputs).map do |i|
        timing = i[:scene]['timing'] || {}
        { offset_ms: i[:offset_ms], alignment: i[:alignment], duck_db: timing['music_duck_db'],
          attack_ms: timing['music_duck_attack_ms'], release_ms: timing['music_duck_release_ms'] }
      end)
    end

    # A burned-in render differs from a soft one but shares its manifest hash,
    # so burn gets its own directory and the two never reuse each other's mp4.
    # Camera pushes happen at assembly, so they key the directory as well.
    # The directory is keyed on what is actually captured, not only on the
    # declared keys: a live recapture keeps its key but changes its frames.
    # The captions block keys the render only when present.
    def caption_material = @board['captions'] ? [ { captions: @board['captions'] } ] : []

    # A music bed keys the render with its outro, so a mix cached before the
    # render-time fade out existed is redone. Silent boards keep their keys.
    def music_outro_material
      return [] unless @board['music']

      [ { music_outro: WalkthroughStoryboard.music_fade_out_ms(@board) || WalkthroughFfmpeg::MUSIC_FADE_OUT_MS } ]
    end

    def render_dir(manifest)
      hash = WalkthroughCache.key([ manifest['manifest_hash'], live_digest, *camera_material, *caption_material,
                                    { level: WalkthroughFfmpeg::LEVEL_VERSION, caption_packing: WalkthroughCaptions::PACKING_VERSION }, *music_outro_material ])
      File.join(@cache, 'render', @burn_captions ? "#{hash}-burn" : hash)
    end

    # A digest of every live scene's captured files. A live key cannot see the
    # app change, so the bytes on disk are the only honest record of the capture.
    def live_digest
      memo = {}
      scenes.select { |s| live?(s) }.to_h do |scene|
        dir = prep(scene, memo)[:out_dir]
        files = Dir.glob(File.join(dir, '**', '*')).select { |f| File.file?(f) }.sort
        [ scene['id'], files.map { |f| [ f.delete_prefix(dir), Digest::SHA256.file(f).hexdigest ] } ]
      end
    end

    # What a roast round reviews: the draft-quality keys (so a --final render of
    # the same authored inputs matches the roasted draft) plus the live capture.
    # Camera framing is applied at assembly, outside every capture key, so it
    # is part of what the roast reviewed: a framing edit reopens the loop.
    def content_key(draft_keys) = WalkthroughCache.key([ draft_keys, live_digest, *camera_material, *audio_timing_material ])

    # A narration offset or sfx can move audio against the picture without
    # changing any frame or audio key (a long timing.min_ms absorbs it), so
    # they key the roast directly. Empty when no scene sets either, so keys
    # for existing boards are unchanged.
    def audio_timing_material
      timed = scenes.filter_map do |s|
        next unless s.key?('narration_start') || s.key?('sfx')

        [ s['id'], s['narration_start'], s['sfx'] ]
      end
      timed.empty? ? [] : [ timed ]
    end

    # Empty when no scene has a camera, so keys for camera-less boards are
    # unchanged. A zoom with no focus was once dropped at assembly; its tag
    # moves those keys so a render cached before centred framing is redone,
    # while focused cameras keep their keys.
    def camera_material
      cams = scenes.filter_map do |s|
        cam = s['camera'] or next
        cam.key?('focus') ? [ s['id'], cam ] : [ s['id'], cam, 'centred-zoom' ]
      end
      cams.empty? ? [] : [ cams ]
    end

    def plan(manifest, inputs)
      dir = render_dir(manifest)
      total = manifest.dig('timeline', 'total_ms')
      music = nil
      if @board['music']
        music = { path: container(require_file!(music_path(total), 'music')), gain_db: @board.dig('music', 'gain_db') || -18 }
        music.merge!(start_ms: WalkthroughStoryboard.music_start_ms(@board), fade_in_ms: WalkthroughStoryboard.music_fade_in_ms(@board))
        music.reject! { |k, v| %i[start_ms fade_in_ms].include?(k) && v.zero? }
        fade_out = WalkthroughStoryboard.music_fade_out_ms(@board)
        music[:fade_out_ms] = fade_out unless fade_out.nil?
      end
      { fps: fps, width: viewport['w'], height: viewport['h'], total_ms: total,
        cursor_png: container(File.join(dir, 'cursor.png')), srt: container(File.join(dir, 'captions.srt')),
        output: container(File.join(dir, 'walkthrough.mp4')), burn_captions: @burn_captions, music: music, duck_spans: duck_spans(inputs),
        voice_eq: WalkthroughStoryboard.voice_eq(@board), scenes: inputs.map { |i| plan_scene(i) },
        sfx: sfx_tracks(inputs) }.merge(caption_plan, look_plan)
    end

    # The board `look` (grain, vignette), only when something is on, so a
    # board without one, or with everything off, keeps its argv byte for byte.
    def look_plan
      look = WalkthroughLook.plan(@board)
      look ? { look: look } : {}
    end

    # Board `captions` choices, only when set, so other plans stay identical.
    def caption_plan
      out = {}
      out[:caption_style] = WalkthroughDevice.caption_style(@board) if WalkthroughDevice.caption_style(@board)
      out[:caption_track] = false unless WalkthroughDevice.caption_track?(@board)
      out
    end

    # Each scene's sound effect, placed on the timeline and cut at its scene's
    # end. A ducking effect dips under every narration span (the same ramped
    # WalkthroughDuck spans as the music), each starting duck_lead earlier.
    def sfx_tracks(inputs)
      spans = duck_spans(inputs)
      inputs.filter_map do |i|
        next unless WalkthroughStoryboard.sfx?(i[:scene])

        spec = WalkthroughStoryboard.sfx_spec(i[:scene])
        path = require_file!(File.join(@root, spec['file']), "#{i[:entry]['id']} sfx")
        start = i[:scene_ms] + (spec['start'] * 1000).round
        max_ms = i[:scene_ms] + i[:entry]['duration_ms'] - start
        # atrim treats duration=0 as no limit, so an effect starting at or
        # past its scene's end would play over every later scene.
        next if max_ms <= 0

        lead = (spec['duck_lead'] * 1000).round
        { path: container(path), start_ms: start, gain_db: spec['gain_db'], max_ms: max_ms,
          duck_spans: spec['duck_db'] ? spans.map { |d| d.merge(start_ms: [ d[:start_ms] - lead, 0 ].max, db: spec['duck_db']) } : [] }
      end
    end

    # Interaction ops that place the pointer; key and wait never do.
    POINTER_OPS = %w[move click dblclick hover type scroll tap].freeze

    # The capture records a position on every frame, steps or not, so a
    # scene with nothing for the pointer to do would composite a cursor
    # parked at its resting point. A diagram scene never draws one, and a
    # prototype screen scene draws one only when an interaction places it.
    # Live, compose, and message scenes keep their recorded track.
    def drawn_cursor(input)
      scene = input[:scene]
      return [] if WalkthroughDiagram.diagram?(scene) || WalkthroughElement.element?(scene)
      return input[:cursor] if live?(scene) || broll?(scene) || scene['kind'] == 'message'
      return [] if Array(scene['interactions']).none? { |op| POINTER_OPS.include?(op['op']) }

      input[:cursor]
    end

    def plan_scene(input)
      entry = input[:entry]
      { id: entry['id'], frames_dir: container(input[:dir]), frames: entry['frames'], start_frame: entry['start_frame'],
        transition: transition_for(input[:scene]),
        cursor: drawn_cursor(input), taps: input[:taps], hero_still: input[:scene]['hero_still'] == true,
        camera: input[:scene]['camera'], stage: WalkthroughSharpness.stage_size(@board, input[:scene]),
        audio: input[:audio] && container(input[:audio]), offset_ms: input[:offset_ms], bridge: bridge?(input[:scene]) }
        .merge(sprite_for(input[:scene]))
    end

    # The second half of a navigate run draws its first (overlap) frames of
    # cursor and ripple over the transition, at the tap point, so they stay
    # put while the pages move. Off when either half zooms its camera: the
    # tracks are only on the canvas grid without one.
    def bridge?(scene)
      head = WalkthroughLive.pair_parent(@board, scene)
      !head.nil? && head['camera'].nil? && scene['camera'].nil?
    end

    # The transition into a scene: its own, else the board default.
    def transition_for(scene)
      WalkthroughTransition.resolve(@board, scene, WalkthroughStoryboard.scenes(@board).index(scene).to_i)
    end

    # A full-bleed phone scene grows its cursor and tap sprites; others add nothing.
    def sprite_for(scene)
      return {} unless WalkthroughDevice.fullbleed?(scene)

      { sprite: WalkthroughDevice.sprite_scale(@board, scene) }
    end

    def docker_argv(args)
      ChangeDocker.run_command(network: 'none', image: ChangeDocker::FFMPEG_IMAGE, args: args,
                               mounts: { @root => WORK }, workdir: WORK, user: :host)
    end

    def ffmpeg!(args, label)
      out, status = @p[:docker].call(docker_argv(args))
      raise FfmpegError, "ffmpeg #{label} failed:\n#{out.to_s.lines.last(20).join}" unless status.success?

      out
    end

    def preflight!
      out = ffmpeg!([ '-hide_banner', '-buildconf' ], 'buildconf')
      missing = %w[libass libx264].reject { |lib| out.include?("--enable-#{lib}") }
      raise FfmpegError, "#{ChangeDocker::FFMPEG_IMAGE} lacks #{missing.join(' and ')}" unless missing.empty?
    end

    # Returns the mp4 path; a render already cached for this manifest hash
    # runs no docker at all.
    def assemble(manifest)
      dir = render_dir(manifest)
      mp4 = File.join(dir, 'walkthrough.mp4')
      # A failed pass 2 leaves a zero-byte mp4 behind; only a non-empty file
      # is a cached render.
      return mp4 if File.size?(mp4)

      inputs = assembly_inputs(manifest)
      srt = captions(inputs, manifest.dig('timeline', 'total_ms'))
      plan = plan(manifest, inputs)
      # A silent board has no cues: an empty SRT is no caption track (pass 2
      # cannot open it), so it renders without needing captions.burn false.
      plan[:caption_track] = false if srt.strip.empty?
      FileUtils.mkdir_p(dir)
      FileUtils.cp(CURSOR_PNG, File.join(dir, 'cursor.png'))
      File.write(File.join(dir, 'captions.srt'), srt)
      File.write(File.join(dir, 'walkthrough.vtt'), WalkthroughCaptions.vtt(srt))
      WalkthroughFfmpeg.sendcmd_files(plan).each { |path, body| File.write(host_path(path), body) }
      preflight!
      probe_audio!(plan)
      measured = WalkthroughFfmpeg.parse_loudnorm(ffmpeg!(WalkthroughFfmpeg.pass1(plan), 'pass 1'))
      say(WalkthroughFfmpeg.level_summary(measured))
      level!(mp4, plan, measured) do |argv|
        write_debug(dir, argv, measured) if ENV[DEBUG_ENV].to_s.strip != ''
        verify_mp4!(mp4) { pass2!(argv, plan[:total_ms]) }
      end
    end

    # Runs pass 2, then measures the encoded master. AAC can overshoot the
    # limiter, so a master over the true-peak gate reruns pass 2 with a lower
    # ceiling (WalkthroughFfmpeg.relevel_ceiling) until it passes or the
    # tries run out; the loudness gate then grades whatever is left.
    def level!(mp4, plan, measured)
      ceiling = WalkthroughFfmpeg::TARGET_TP
      (WalkthroughFfmpeg::RELEVEL_TRIES + 1).times do |attempt|
        yield WalkthroughFfmpeg.pass2(plan, measured, ceiling)
        break if attempt == WalkthroughFfmpeg::RELEVEL_TRIES || WalkthroughFfmpeg.static_gain(measured).nil?

        result = WalkthroughLoudness.cached_check(mp4, @board, docker: @p[:docker])
        lower = WalkthroughFfmpeg.relevel_ceiling(ceiling, result.true_peak) or break

        say(format('loudness: master true peak %.1f dBTP over %.1f after AAC; re-rendering with limiter ceiling %.1f dBTP',
                   result.true_peak, WalkthroughFfmpeg::MASTER_MAX_TP, lower))
        ceiling = lower
        FileUtils.rm_f([ mp4, File.join(File.dirname(mp4), WalkthroughLoudness::CACHE) ])
      end
      mp4
    end

    def write_debug(dir, argv, measured)
      File.write(File.join(dir, 'pass2-argv.json'), JSON.pretty_generate(argv))
      File.write(File.join(dir, 'pass2-filter_complex.txt'), argv[argv.index('-filter_complex') + 1].split(';').join(";\n"))
      File.write(File.join(dir, 'loudnorm-measured.json'), JSON.pretty_generate(measured))
    end

    def pass2!(args, total_ms)
      # Named so the watchdog can kill it (`docker kill` by name, or the
      # process group by pid in native mode); stable per render so the argv
      # stays deterministic for one manifest.
      name = "cf-walkthrough-pass2-#{Process.pid}-#{Digest::SHA256.hexdigest(args.last)[0, 12]}"
      argv = ChangeDocker.run_command(network: 'none', image: ChangeDocker::FFMPEG_IMAGE, args: args, name: name,
                                      mounts: { @root => WORK }, workdir: WORK, user: :host)
      kill = ->(pid = nil) { ChangeDocker.kill_job(ChangeDocker.native? ? pid : name) }
      out, status = @p[:ffmpeg_watch].call(argv, limit_s: WalkthroughFfmpeg.runaway_limit(total_ms), kill: kill, label: 'ffmpeg pass 2')
      raise FfmpegError, "ffmpeg pass 2 failed:\n#{out.to_s.lines.last(20).join}" unless status.success?
    rescue FfmpegWatchdog::RunawayError => e
      raise FfmpegError, e.message
    end

    # Warns (never fails) on an audio input whose reported duration is
    # missing or wildly off its scene: a corrupt header or broken timestamps.
    # A music bed longer than the film only gets an info line.
    def probe_audio!(plan)
      paths = WalkthroughFfmpeg.audio_expectations(plan).keys
      return if paths.empty?

      out, = @p[:docker].call(ChangeDocker.run_command(network: 'none', image: ChangeDocker::FFMPEG_IMAGE, entrypoint: 'sh',
                                                       args: [ '-c', WalkthroughFfmpeg.probe_script(paths) ],
                                                       mounts: { @root => WORK }, workdir: WORK, user: :host))
      WalkthroughFfmpeg.probe_warnings(plan, out).each { |w| @out.puts "warning: #{w}" }
      WalkthroughFfmpeg.probe_notes(plan, out).each { |n| @out.puts n }
    rescue StandardError => e
      @out.puts "warning: audio probe skipped (#{e.message.lines.first&.strip})"
    end

    # A render is a cache hit by the mere presence of its mp4, so the file must
    # exist only once assembly succeeded and left real output. Any failure,
    # including a zero-byte or missing result, removes the partial file.
    def verify_mp4!(mp4)
      yield
      raise MissingCacheError, "rendered mp4 is empty: #{relative(mp4)}" unless File.size?(mp4)

      mp4
    rescue StandardError
      FileUtils.rm_f(mp4)
      raise
    end

    # -- gates --------------------------------------------------------------

    # The free UX lint: every captured scene's ux-lint.json (a lint-only
    # browser pass fills any scene captured before this lint version), plus
    # the cross-scene device-frame check, merged into ux-lint.json beside the
    # render.
    def ux_lint(manifest)
      memo = {}
      todo = []
      reports = scenes.reject { |s| broll?(s) }.map do |scene|
        prep = prep(scene, memo)
        PrototypeUxLint.read(prep[:out_dir]) || live_lint_missing!(scene) || (todo << [ scene, prep ] && nil)
      end.compact
      with_session { |session| todo.each { |scene, prep| reports << lint_scene(session, scene, prep) } } unless todo.empty?
      reports.sort_by! { |r| scenes.index { |s| s['id'] == r['scene'] } }
      reports = PrototypeUxLint.with_device_findings(reports, zoom: camera_zooms)
      dir = render_dir(manifest)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, PrototypeUxLint::REPORT), "#{JSON.pretty_generate({ 'scenes' => reports })}\n") unless @remote_task
      say("ux lint: #{PrototypeUxLint.summary(reports)}, #{relative(File.join(dir, PrototypeUxLint::REPORT))}")
      PrototypeUxLint.summary_lines(reports).each { |line| say("  #{line}") }
      reports
    end

    # A live scene's lint runs during its capture; replaying it only to lint
    # would repeat its actions against the real app.
    def live_lint_missing!(scene)
      return nil unless live?(scene)

      raise MissingCacheError, "#{scene['id']}: no current ux lint for a live scene; rerun with --recapture --scene #{scene['id']}"
    end

    # Scenes that declare a camera zoom, which alone may resize the device frame.
    def camera_zooms = scenes.filter_map { |s| (z = s.dig('camera', 'zoom')) && [ s['id'], z.to_f ] }.to_h

    def lint_scene(session, scene, prep)
      say("#{scene['id']}: ux lint")
      @p[:lint].call(session: session, html: PrototypeCapture.prepared_html(prep, remap: prep[:remap], root: prep[:root]),
                     interactions: scene['interactions'] || [], duration_ms: PrototypeCapture.scene_duration(scene),
                     out_dir: prep[:out_dir], state: prep[:state], prng_seed: prep[:prng_seed], viewport: PrototypeCapture.scene_viewport(@board, scene),
                     fps: fps, label: scene['id'])
    end

    def roast_dir = File.join(@root, WalkthroughRoast::DIR)

    # --final refuses on any UX lint finding, or a roast loop that is missing,
    # unfinished, or holds an open P0/P1, each with its own override.
    def gate_final!(reports)
      return unless @final

      PrototypeUxLint.gate!(reports, allow: @gates[:allow_ux], live: scenes.select { |s| live?(s) }.map { |s| s['id'] })
      # --no-roast is the explicit offline opt-out; otherwise a finished roast loop is required.
      WalkthroughRoast.gate!(roast_dir, allow: @gates[:allow_roast], cap_usd: roast_cap, require_roast: @gates[:roast],
                                        content: @content_key, draft_command: draft_command, scope: roast_review_scope, **roast_stop)
      say("roast gate: #{roast_verdict[:reason]}") if @gates[:roast]
      fidelity_gate!
    end

    # A storyboard naming a design target that has a reference app must clear
    # the fidelity loop: no open fidelity P0/P1 (spec 0.18.0). Any other
    # storyboard is untouched. @gates[:fidelity_targets] lists the targets
    # with a reference, read from CHANGE.md by the CLI.
    def fidelity_required? = !@board['target'].to_s.empty? && Array(@gates[:fidelity_targets]).include?(@board['target'])

    def fidelity_dir = File.join(@root, WalkthroughRoast::FIDELITY_DIR)

    def fidelity_gate!
      return unless fidelity_required?

      WalkthroughRoast.fidelity_gate!(fidelity_dir, allow: @gates[:allow_fidelity])
      verdict = WalkthroughRoast.fidelity_verdict(fidelity_dir)
      WalkthroughRoast.record_signoff(fidelity_dir, verdict)
      say("fidelity gate: #{verdict[:reason]}")
    end

    # The capture-size guard, before anything is captured: every scene's
    # captured px against the slot it is drawn into on its stage, printed on
    # every render. It warns rather than refuses: the derived dpr never
    # stretches past WalkthroughSharpness::MAX_UPSCALE (the unit tests hold
    # that across every layout and zoom), so a stretch only comes from an
    # authored viewport.dpr pin, and boards pinned to dpr 1
    # before the dpr was derived must still render.
    def sharpness!
      rows = WalkthroughSharpness.upscaled(@board)
      return say('sharpness: every scene is captured at or above its slot size') if rows.empty?

      say("warning: sharpness: #{rows.size} capture(s) upscaled into their slot, text will read soft; " \
          'drop the pinned viewport.dpr')
      rows.each { |r| say("  #{WalkthroughSharpness.describe(r)}") }
    end

    def roast_cap = @gates[:roast_max_usd]

    def roast_stop = { target: @gates[:roast_target], rounds: @gates[:roast_rounds] }.compact

    # The exact command that renders the draft a missing roast loop runs on.
    def draft_command
      rel = PathCanon.relative(@root, Dir.pwd)
      dir = rel.nil? || rel == '.' ? @root : rel
      "ruby ~/.claude/cf/bin/walkthrough_render.rb #{Shellwords.escape(dir)} --draft"
    end

    # A --final with no roast on record refuses before any paid or captured
    # work, printing the reason on the run output as well as in the error.
    def refuse_unroasted!
      return unless @gates[:roast] && !@gates[:allow_roast] && Roast.load_history(roast_dir).empty?

      message = WalkthroughRoast.no_roast_message(WalkthroughRoast::DIR, draft_command)
      say("refused: #{message}")
      raise WalkthroughRoast::OpenFindingsError, message
    end

    # A materially reworked film (WalkthroughRoast.material_change?) starts a
    # fresh roast loop on its next draft; the old rounds move to
    # roast/superseded/N/. --final never rescopes: it reports the change.
    def rescope_roast!(draft_keys)
      @roast_scenes = draft_keys.transform_values { |k| WalkthroughCache.key(k) }
      was = roast_scope
      scope = roast_review_scope
      was_scope = WalkthroughRoast.recorded_scope(roast_dir)
      moved = WalkthroughRoast.scope_moved?(roast_dir, scope)
      archive = WalkthroughRoast.rescope!(roast_dir, @roast_scenes, content: @content_key, scope: scope)
      return unless archive

      why = moved ? "review scope changed from #{was_scope} to #{scope}" : WalkthroughRoast.change_summary(was, @roast_scenes)
      say("roast: loop reset, #{why}; earlier rounds moved to " \
          "#{relative(archive)}/, so the next round is logged as round-1")
    end

    # The scene scope the loop recorded, or nil (none yet, or unreadable).
    def roast_scope
      WalkthroughRoast.ledger(roast_dir)['scenes']
    rescue JSON::ParserError
      nil
    end

    # The scope the next round is graded under (see WalkthroughRoast.review).
    # nil when the roast is off or its review is not resolvable yet (the round
    # itself reports that), so a scope change is judged only on a known scope.
    def roast_review_scope
      return nil unless @gates[:roast]

      WalkthroughRoast.review(@board, @gates[:roast_review] || {})[:scope] || WalkthroughRoast::LEGACY_SCOPE
    rescue Roast::ReviewError
      nil
    end

    def roast_verdict = WalkthroughRoast.decide(roast_dir, cap_usd: roast_cap, content: @content_key, **roast_stop)

    # One cf:roast round over the draft's keyframes and narration transcript, with
    # the estimate printed before any call, under the run spend cap. A finished
    # loop, a missing key, or an estimate past what is left skips the round (the
    # last reports its open findings); the draft itself stands.
    def draft_roast(manifest, mp4, reports)
      return say('roast: skipped (--no-roast)') unless @gates[:roast]

      verdict = roast_verdict
      return say("roast: loop finished (#{verdict[:reason]}); no further round") if verdict[:stop]

      inputs = roast_inputs(manifest, mp4, reports)
      requested = @gates[:roast_backend] || 'api'
      effective = Roast.route(requested, inputs: inputs, cache_root: @cache, pin: roast_pin, runner: @p[:codex_runner], out: @out)
      api_usd = Roast.round_usd(@cache, **inputs)
      usd = effective == 'codex' ? 0.0 : api_usd
      return roast_capped unless say_roast_estimate(inputs, usd, effective)
      return roast_over_max_usd(usd) if roast_over_max_usd?(usd)

      info = {}
      critic = @p[:roast].call(**inputs, cache_root: @cache, allow_sensitive: @gates[:allow_sensitive], backend: effective == 'codex' ? requested : 'api',
                                         probed: true, info: info, out: @out, codex_runner: @p[:codex_runner], pin: roast_pin,
                                         max_usd: (roast_fallback_usd if effective == 'codex'), key_cwd: @key_cwd, project: @key_cwd)
      Roast.write_round(roast_dir, inputs[:round], critic)
      WalkthroughRoast.record_spend(roast_dir, inputs[:round], info[:backend] == 'codex' ? 0.0 : api_usd, backend: info[:backend], subscription_tokens: info[:subscription_tokens])
      WalkthroughRoast.record_content(roast_dir, inputs[:round], @content_key)
      WalkthroughRoast.record_scenes(roast_dir, @roast_scenes)
      WalkthroughRoast.record_scope(roast_dir, roast_review_scope)
      report_roast_round(inputs[:round], critic)
    rescue WalkthroughEnv::Deferred => e
      # openai deferred: the optional round is skipped and the render goes on.
      say("roast: skipped (#{e.message})")
    rescue WalkthroughEnv::NeedsEnrollment
      raise
    rescue CfProviderError::Failure => e
      # A revoked key or an empty quota surfaces even though the round is
      # optional; a rate limit after retries or a server fault still skips.
      raise if e.surface?

      say("roast: skipped (#{e.message})")
    rescue WalkthroughEnv::MissingKeyError, Roast::RequestError, Roast::SensitiveError, Roast::CeilingError, RoastCodex::Error, SystemCallError => e
      say("roast: skipped (#{e.message})")
    end

    def roast_inputs(manifest, mp4, reports)
      { brief: WalkthroughRoast.brief(@board), shots: extract_keyframes(manifest, mp4, reports),
        history: WalkthroughRoast.history(roast_dir), round: Roast.next_round(roast_dir),
        transcript: roast_transcript(manifest, mp4), review: WalkthroughRoast.review(@board, @gates[:roast_review] || {}) }.merge({ model: @gates[:roast_model] }.compact)
    end

    # Narration plus the rendered caption cues, so the critic judges what is said
    # next to what is shown.
    def roast_transcript(manifest, mp4)
      srt = File.join(File.dirname(mp4), 'captions.srt')
      WalkthroughRoast.transcript(@board, manifest, File.file?(srt) ? File.read(srt) : nil)
    end

    # Prints the estimate and returns whether it fits what the run cap has left.
    def say_roast_estimate(inputs, usd, backend = 'api')
      left = roast_left
      cost = backend == 'codex' ? 'subscription (codex), no USD' : "$#{format('%.2f', usd)}"
      say("roast estimate: #{inputs[:shots].size} keyframe(s) plus transcript, #{cost} " \
          "(run cap $#{format('%.2f', roast_cap)}, $#{format('%.2f', left)} left)")
      usd <= left + 1e-9
    end

    def roast_left = [ roast_cap - WalkthroughRoast.spent(roast_dir), 0 ].max

    # What an API fallback may spend: what the roast cap has left, and under an
    # explicit --max-usd, what the render's own estimate left of it.
    def roast_fallback_usd
      return roast_left if @max_usd.nil?

      [ roast_left, [ @max_usd - @estimated_usd.to_f, 0 ].max ].min
    end

    # Whether the user chose the model (flag, CF_ROAST_MODEL, CHANGE.md), so the
    # codex tier table never replaces it.
    def roast_pin = { model: @gates[:roast_model_pinned] == true }

    # An explicit --max-usd also bounds the roast round: what the render's
    # paid estimate left of it must cover the round.
    def roast_over_max_usd?(usd) = !@max_usd.nil? && @estimated_usd.to_f + usd > @max_usd + 1e-9

    def roast_over_max_usd(usd)
      say("roast: skipped, the round #{money(usd)} plus the render estimate #{money(@estimated_usd.to_f)} " \
          "passes the --max-usd #{money(@max_usd)} ceiling")
    end

    # The estimate passes what is left: the loop ends and the open findings are
    # reported; the cap is never raised silently.
    def roast_capped
      WalkthroughRoast.mark_capped(roast_dir)
      say("roast: spend cap reached, the estimate passes what is left (raise it with --roast-max-usd); #{roast_open_summary}")
    end

    def report_roast_round(round, critic)
      blockers = WalkthroughRoast.open_blockers(Roast.load_history(roast_dir)).size
      say("roast: #{relative(File.join(roast_dir, "round-#{round}.json"))} score #{critic['score']}/10, #{blockers} open P0/P1")
      verdict = roast_verdict
      say("roast loop: #{verdict[:stop] ? 'stop' : 'continue'}: #{verdict[:reason]}")
      return if verdict[:stop]

      say('roast loop: respond to the round, apply the accepted fixes, and render the next draft (only changed scenes re-render)')
    end

    def roast_open_summary
      history = Roast.load_history(roast_dir)
      return 'no earlier round on record' if history.empty?

      "#{WalkthroughRoast.open_blockers(history).size} open P0/P1 remain from the last round (see roast/round-#{history.last[:round]}.md)"
    end

    def extract_keyframes(manifest, mp4, reports)
      overlays = reports.to_h { |r| [ r['scene'], r['overlays'] || {} ] }
      keys = WalkthroughRoast.keyframes(manifest['scenes'], overlays)
      dir = File.join(roast_dir, 'keyframes', "round-#{Roast.next_round(roast_dir)}")
      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p(dir)
      ffmpeg!(WalkthroughRoast.extract_args(container(mp4), keys, container(File.join(dir, '%03d.jpg'))), 'keyframes')
      keys.each_with_index.map do |key, i|
        src = File.join(dir, format('%03d.jpg', i + 1))
        dest = File.join(dir, WalkthroughRoast.keyframe_name(i, key))
        FileUtils.mv(src, dest) if File.file?(src)
        dest
      end.select { |path| File.file?(path) }
    end

    # Remote fonts on the allowlist are fetched into .cache/fonts before any
    # paid step, so a failed fetch stops the run naming its URL and capture
    # itself reads only the cache, offline. Every scene, not just a --scene
    # target: dependents and recompute_keys prepare the other screens too.
    def fetch_fonts!
      scenes.each do |scene|
        next unless PrototypeCapture.skip_reason(scene).nil? && !WalkthroughElement.element?(scene)

        WalkthroughFonts.prefetch!(File.join(@root, scene.dig('screen', 'html')), @root, fetch: @p[:font_fetch])
      end
    rescue WalkthroughFonts::FetchError, WalkthroughFonts::HostError => e
      say("fonts: #{e.message}; the run stopped before any paid call")
      raise
    end

    # -- driver -------------------------------------------------------------

    def call(estimate_only: false)
      return roast_only_call if @roast_only

      WalkthroughStoryboard.validate!(@board, root: @root)
      refuse_uncached_live! if @remote_task
      resource_gate! unless estimate_only || @generate_only || @remote_task
      WalkthroughHousekeeping.ensure_location!(@root).each { |line| say(line) }
      WalkthroughCache.ensure_gitignore(@root)
      WalkthroughHousekeeping.disk_preflight!(@root, free: @p[:free_bytes], vm_free: @p[:vm_free_bytes]) unless estimate_only
      fetch_fonts!
      return silent_call if @silent

      estimate
      sharpness!
      return story_warnings_only if estimate_only

      WalkthroughStory.preflight!(@board)
      refuse_placeholders! if @final
      refuse_unroasted! if @final && !@remote_task
      spend_gate!
      silent_cut if silent_cut?
      generate_audio
      resolve_anchors!
      navigate_fit!
      generate_images
      generate_broll
      return finish_generate_only if @generate_only

      capture_frames
      keys = WalkthroughStoryboard.recompute_keys(@board, @root, final: @final)
      # Authored deps stay at the authored (draft) quality: a final render's
      # keys live in the manifest only, so validate does not report stale.
      WalkthroughStoryboard.fix_keys(@board, @root, keys) unless @final
      draft_keys = @final ? WalkthroughStoryboard.recompute_keys(@board, @root) : keys
      @content_key = content_key(draft_keys)
      rescope_roast!(draft_keys) unless @final
      manifest = WalkthroughManifest.build(@board, @root, keys: keys)
      generate_music(manifest.dig('timeline', 'total_ms'))
      unless @remote_task
        File.write(@board_path, "#{JSON.pretty_generate(authored_board)}\n")
        WalkthroughManifest.write(manifest, @root)
      end
      ux = ux_lint(manifest)
      gate_final!(ux)
      mp4 = assemble(manifest)
      loudness!(mp4)
      say("manifest #{manifest['manifest_hash']}")
      say("mp4 #{Digest::SHA256.file(mp4).hexdigest} #{mp4}")
      # The draft reaches the user before its roast round, never after it.
      paths = deliver(mp4, manifest)
      draft_roast(manifest, mp4, ux) unless @final
      say("b-roll spend about $#{format('%.2f', @budget.spent)}") if @budget.spent.positive?
      craft = craft_report(paths[:mp4])
      warning = WalkthroughHousekeeping.size_warning(@root)
      say(warning) if warning
      { manifest: manifest, mp4: mp4, deliverable: paths, craft: craft }.compact
    end

    # The free master loudness gate (WalkthroughLoudness) on the mixed MP4.
    # A draft logs a failure and goes on; --final refuses it.
    def loudness!(mp4)
      result = WalkthroughLoudness.cached_check(mp4, @board, docker: @p[:docker])
      say(result.line)
      return unless result.fail? && @final

      raise WalkthroughLoudness::LoudnessError, "#{result.reason}; --final needs the master at -16 +/- 1 LUFS integrated, " \
                                                'true peak at or under -2 dBTP'
    end

    # A final is the production master: it is approved only by a craft roast
    # round bound to its SHA-256 (WalkthroughCraft). The render never spends
    # on it; it writes the craft brief and prints the estimate command.
    def craft_report(master)
      return nil unless @final

      FileUtils.mkdir_p(roast_dir)
      File.write(File.join(roast_dir, WalkthroughCraft::BRIEF), "#{WalkthroughRoast.brief(@board)}\n")
      verdict = WalkthroughCraft.verdict(roast_dir, master)
      say("craft gate: #{verdict[:approved] ? 'approved' : 'not approved'}: #{verdict[:reason]}")
      say("craft gate: estimate the paid craft round first: #{WalkthroughCraft.roast_command(master, roast_dir)}") unless verdict[:approved]
      verdict
    end

    # -- housekeeping ---------------------------------------------------------

    def slug = @board['slug'].to_s.empty? ? File.basename(@root) : @board['slug']

    # Copies the render out of the cache to the next <slug>-draft-NN.mp4, or
    # <slug>-final.mp4 (and the VTT), records it in <slug>-deliveries.json,
    # and prints its fenced walkthrough-draft line for the session to send.
    # Delivery never pauses the run. Only once a final is verified on disk
    # does the cache get pruned.
    def deliver(mp4, manifest)
      WalkthroughHousekeeping.mark_current_render(File.dirname(mp4)) unless @silent
      scene_keys = manifest['scenes'].to_h { |e| [ e['id'], e['frames_key'] ] }
      paths = WalkthroughDeliverables.deliver(@root, slug, mp4, kind: delivery_kind, scenes: scene_keys,
                                                                placeholders: WalkthroughDraftBoard.placeholders(@board),
                                                                provisional: @provisional, refilmed: refilmed.uniq)
      @refilmed = []
      say("deliverable #{paths[:mp4]}")
      say(WalkthroughDeliverables.fenced(paths[:line]))
      share(paths[:mp4])
      cleanup if @final
      paths
    end

    # Writes the chat-sized <name>-share.mp4 beside the deliverable in the
    # pinned FFmpeg container and prints its fenced walkthrough-share line.
    def share(mp4)
      encode = lambda do |args|
        _, status = @p[:docker].call(docker_argv(args))
        status.success?
      end
      result = WalkthroughShare.make(@root, mp4, encode: encode, work: WORK)
      return say("share copy not made: #{result[:error]}") if result[:error]

      say(WalkthroughDeliverables.fenced(WalkthroughShare.line(result[:path])))
    end

    def delivery_kind
      return 'final' if @final
      return 'scene' if @only
      return 'partial' unless WalkthroughDraftBoard.placeholders(@board).empty?

      @silent || scenes.none? { |s| narrated?(s) } ? 'silent' : 'narrated'
    end

    # -- drafts -----------------------------------------------------------------

    # The board written back: resolved anchors dropped, and every scene
    # rendered as a placeholder (pending, or blocked by one) kept as authored.
    def authored_board
      out = WalkthroughStoryboard.authored(@board)
      cards = WalkthroughDraftBoard.placeholders(@board)
      originals = Array(@source['scenes']).select { |sc| cards.key?(sc['id']) }.to_h { |sc| [ sc['id'], sc ] }
      out['scenes'] = out['scenes'].map { |sc| originals.fetch(sc['id'], sc) }
      out
    end

    def anchored_board? = WalkthroughStoryboard.scenes(@source).any? { |sc| WalkthroughStoryboard.anchored?(sc) }

    # A final never ships a placeholder card.
    def refuse_placeholders!
      pending = WalkthroughDraftBoard.placeholders(@board)
      return if pending.empty?

      raise WalkthroughStoryboard::ValidationError,
            "--final refuses while scenes are placeholders: #{pending.map { |id, why| "#{id} (#{why})" }.join(', ')}; film them or render a draft"
    end

    def over_ceiling? = !@max_usd.nil? && @estimated_usd > @max_usd + 1e-9

    def money(usd) = "$#{format('%.2f', usd)}"

    # The estimate is compared against an explicit --max-usd before the first
    # paid call. Over it, a draft still gets the free silent cut, and the run
    # stops with no narration, music, image, b-roll, or roast spend.
    def spend_gate!
      return task_spend_gate! if @remote_task
      return unless over_ceiling?

      silent_cut unless @final || @generate_only
      raise SpendCeilingError, "the paid estimate #{money(@estimated_usd)} passes the --max-usd #{money(@max_usd)} ceiling; " \
                               'no paid call was made (narration, music, images, b-roll, roast); ' \
                               'raise --max-usd to at least the estimate to approve it'
    end

    # Measured narration can lengthen the timeline (and rekey a cached bed),
    # so the music cost is repriced at its real length before composing and
    # the revised total is held to the ceiling again.
    def recheck_music_spend!(length_ms)
      actual = ElevenLabs.estimate(chars: 0, music_ms: length_ms, model: nil)[:music_usd]
      @estimated_usd = (@estimated_usd.to_f - @estimated_music_usd.to_f + actual).round(4)
      @estimated_music_usd = actual
      return unless over_ceiling?

      raise SpendCeilingError, "music at its measured length brings the paid estimate to #{money(@estimated_usd)}, past the " \
                               "--max-usd #{money(@max_usd)} ceiling; music was not composed; " \
                               'raise --max-usd to at least the estimate to approve it'
    end

    # The free first cut runs before paid narration or music, so it is due
    # only on a draft run with paid audio still to generate.
    def silent_cut? = !@final && @paid_audio_pending && !@generate_only && !@remote_task

    # Renders and delivers the silent cut. It is free, so a failure here means
    # something is broken (a missing runtime file, a dead browser) and the run
    # stops before spending on narration or music. The one exception: a board
    # needing an uncached generated image cannot be cut for free (issue #464),
    # so the cut is skipped, said plainly, and the paid run goes on.
    def silent_cut
      pending = uncached_image_scenes
      unless pending.empty?
        say("silent cut: skipped: scene #{pending.join(', ')} needs an uncached generated image, which the free cut " \
            "never generates (#464); the paid run goes on")
        return nil
      end
      say('silent cut: rendering the free first cut before paid audio')
      Run.new(@root, providers: @providers, out: @out, board: WalkthroughDraftBoard.silent(@board),
                     gates: @gates.merge(roast: false), burn_captions: @burn_captions, silent: true,
                     provisional: anchored_board?, recapture: @recapture, filmed: @filmed, key_cwd: @key_cwd).call
    rescue StandardError => e
      say("silent cut failed: #{e.class}: #{e.message.lines.first.to_s.strip}; the run stopped before any paid call " \
          '(no narration, music, image, or b-roll spend); fix the cause and rerun')
      raise
    end

    def uncached_image_scenes
      scenes.select { |s| targeted?(s) && image_requests(s).any? { |r| !image_cached?(r) } }.map { |s| s['id'] }
    end

    # An estimate-only run buys nothing, so a missing story only warns.
    def story_warnings_only
      WalkthroughStory.warnings(@board).each { |e| say("warning: story: #{e}") }
      nil
    end

    # The silent cut's own flow: free steps only (no narration, images,
    # paid b-roll, music, roast, or lint gate; an uncached b-roll clip takes
    # its free fallback), and nothing written back to the
    # board or manifest.json.
    def silent_call
      WalkthroughStoryboard.validate!(@board, root: @root)
      WalkthroughCache.ensure_gitignore(@root)
      fetch_fonts!
      WalkthroughStory.preflight!(@board)
      generate_broll
      capture_frames
      keys = WalkthroughStoryboard.recompute_keys(@board, @root)
      WalkthroughStoryboard.fix_keys(@board, @root, keys)
      manifest = WalkthroughManifest.build(@board, @root, keys: keys)
      mp4 = assemble(manifest)
      paths = deliver(mp4, manifest)
      { manifest: manifest, mp4: mp4, deliverable: paths }
    end

    # The post-final prune. The deliverable is already verified on disk, so
    # a refused or failed cleanup only warns; it never fails the render.
    def cleanup
      prune
    rescue WalkthroughHousekeeping::Error, SystemCallError => e
      say("warning: cache cleanup skipped: #{e.message}; the render succeeded")
    end

    # Drops superseded renders, dead frames and stills, and aged roast
    # responses; paid audio, music, images, and b-roll always stay.
    def prune(dry_run: false)
      plan = WalkthroughHousekeeping.plan(@root, keep: prune_keep)
      WalkthroughHousekeeping.apply!(plan, @root) unless dry_run
      WalkthroughHousekeeping.describe(plan, dry_run: dry_run).each { |line| say(line) }
      plan
    end

    def cache_report
      sizes = WalkthroughHousekeeping.report(@root)
      sizes.each { |cat, n| say(format('%-14s %s', cat, WalkthroughHousekeeping.human(n))) }
      say(format('%-14s %s', 'total', WalkthroughHousekeeping.human(sizes.values.sum)))
      sizes
    end

    # What a prune must keep. A nil category keeps all of it: the render dir
    # cannot be named without manifest.json, and frames are kept whole while
    # any scene's key cannot be computed (a from_scene parent not captured).
    def prune_keep
      { render: current_render_dirs, frames: live_frame_keys, stills: scenes.map { |s| s['id'] } }
    end

    # The dir the last render recorded, plus the soft and burned names
    # computed from manifest.json and the board. With neither, keep all.
    def current_render_dirs
      recorded = WalkthroughHousekeeping.current_render(@root)
      path = File.join(@root, 'manifest.json')
      computed = File.file?(path) ? File.basename(render_dir(JSON.parse(File.read(path)))).delete_suffix('-burn') : nil
      names = [ recorded, computed, computed && "#{computed}-burn" ].compact
      return names.uniq + [ WalkthroughHousekeeping::CURRENT_RENDER ] unless names.empty?

      say('prune: no recorded render and no manifest.json, keeping every render')
      nil
    end

    def live_frame_keys
      keys = [ false, true ].flat_map { |final| WalkthroughStoryboard.recompute_keys(@board, @root, final: final).values }
                            .map { |k| k['frames_key'] }
      return keys.uniq unless keys.include?(nil)

      say('prune: a scene frames key cannot be computed yet, keeping every frames dir')
      nil
    end
  end
end

if __FILE__ == $PROGRAM_NAME
  usage = 'usage: walkthrough_render.rb walkthrough/<slug> [--scene <id>] [--draft|--final|--final-only] [--estimate-only] [--max-usd <n>] [--burn-captions] ' \
          '[--allow-ux-findings] [--allow-roast-findings] [--allow-fidelity-findings] [--no-roast] [--allow-sensitive] [--roast-max-usd <run cap>] [--backend auto|codex|api] [--recapture] [--project DIR]' \
          "\n       walkthrough_render.rb walkthrough/<slug> --generate-only | --remote-task | --roast-only | --remote  (the AWS render box split)" \
          "\n       walkthrough_render.rb walkthrough/<slug> --prune [--dry-run] | --cache-report" \
          "\n  --recapture films every live scene again, changed or not (film after a deploy); without it only changed live scenes refilm"
  dir = ARGV.first
  abort(usage) if dir.nil? || dir.start_with?('--')
  if ARGV.include?('--prune') || ARGV.include?('--cache-report')
    begin
      run = WalkthroughRender::Run.new(dir)
      ARGV.include?('--prune') ? run.prune(dry_run: ARGV.include?('--dry-run')) : run.cache_report
    rescue WalkthroughHousekeeping::Error => e
      abort(e.message)
    end
    exit 0
  end
  begin
    project = KeyProject.take_option(ARGV)
  rescue KeyProject::Invalid => e
    abort(e.message)
  end
  split = WalkthroughRender::SPLIT_FLAGS.select { |f| ARGV.include?(f) }
  if split.size > 1
    warn("#{split.join(' and ')} are exclusive")
    exit WalkthroughRenderSplit::REFUSED_EXIT
  end
  scene = ARGV.include?('--scene') ? (ARGV[ARGV.index('--scene') + 1] || abort(usage)) : nil
  abort('--draft and --final are exclusive') if ARGV.include?('--draft') && ARGV.include?('--final')
  abort('--final-only is a final with no intermediate cut; it cannot take --draft') if ARGV.include?('--draft') && ARGV.include?('--final-only')
  max_usd = ARGV.include?('--max-usd') ? (ARGV[ARGV.index('--max-usd') + 1] || abort(usage)).to_f : nil
  roast_usd = ARGV.include?('--roast-max-usd') ? (ARGV[ARGV.index('--roast-max-usd') + 1] || abort(usage)).to_f : nil
  begin
    roast = WalkthroughRoast.settings(Dir.pwd, roast: ARGV.include?('--no-roast') ? false : nil, max_usd: roast_usd,
                                       backend: ARGV.include?('--backend') ? (ARGV[ARGV.index('--backend') + 1] || abort(usage)) : nil)
    fidelity_targets = DesignConfig.load(Dir.pwd).select { |c| c.target.reference? }.map { |c| c.target.name }
  rescue Roast::UsageError => e
    abort(e.message)
  rescue DesignConfig::Error => e
    abort("CHANGE.md design block: #{e.message}")
  end
  if ARGV.include?('--remote-task')
    roast = roast.merge(roast: false)
    max_usd = 0.0
  end
  gates = { allow_ux: ARGV.include?('--allow-ux-findings'), allow_roast: ARGV.include?('--allow-roast-findings'), allow_sensitive: ARGV.include?('--allow-sensitive'),
            roast: roast[:roast], roast_max_usd: roast[:max_usd], roast_target: roast[:target],
            roast_rounds: roast[:rounds], roast_model: roast[:model], roast_backend: roast[:backend], roast_model_pinned: roast[:model_pinned], roast_review: roast[:review],
            allow_fidelity: ARGV.include?('--allow-fidelity-findings'), fidelity_targets: fidelity_targets }
  key_cwd = Dir.pwd
  remote = ARGV.include?('--remote')
  begin
    key_cwd = KeyProject.resolve_lazily(argv_project: project)
    # --remote is --generate-only here, then the render box launcher.
    launcher = File.join(__dir__, 'render_box.rb')
    raise WalkthroughRenderSplit::Refused, 'render box launcher not installed' if remote && !File.file?(launcher)

    local = !remote && split.empty?
    run = WalkthroughRender::Run.new(dir, scene: scene, key_cwd: key_cwd, final: ARGV.include?('--final'), max_usd: max_usd,
                                          burn_captions: ARGV.include?('--burn-captions'), gates: gates, recapture: ARGV.include?('--recapture'),
                                          final_only: ARGV.include?('--final-only'), generate_only: remote || ARGV.include?('--generate-only'),
                                          remote_task: ARGV.include?('--remote-task'), roast_only: ARGV.include?('--roast-only'),
                                          resource_gate: local ? WalkthroughRenderSplit.default_gate(dir) : nil)
    run.call(estimate_only: ARGV.include?('--estimate-only'))
    exec(RbConfig.ruby, launcher, 'launch', '--root', File.expand_path(dir)) if remote
  rescue WalkthroughRenderSplit::Refused, WalkthroughRenderSplit::BelowResourceFloor, WalkthroughRenderSplit::PaidMissOnTask => e
    warn("#{e.is_a?(WalkthroughRenderSplit::PaidMissOnTask) ? 'paid miss on the render task' : 'refused'}: #{e.message}")
    exit WalkthroughRenderSplit.exit_code_for(e)
  rescue PrototypeUxLint::FindingsError, WalkthroughRoast::OpenFindingsError, WalkthroughClipcheck::ClipError,
         WalkthroughLoudness::LoudnessError, WalkthroughHousekeeping::NoSpaceError,
         WalkthroughRender::SpendCeilingError => e
    abort("refused: #{e.message}")
  rescue WalkthroughStory::MissingStoryError => e
    exit(WalkthroughStory.report(e))
  rescue KeyProject::Invalid => e
    abort(e.message)
  rescue WalkthroughEnv::NeedsEnrollment => e
    WalkthroughEnv.enroll_exit!(e)
  rescue CfProviderError::Failure => e
    WalkthroughEnv.key_error_exit!(e, cwd: key_cwd)
  end
end
