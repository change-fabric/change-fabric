# frozen_string_literal: true

require 'digest'
require 'json'
require_relative 'b_roll'
require_relative 'design_config'
require_relative 'prototype_capture'
require_relative 'prototype_imagegen'
require_relative 'walkthrough_cache'
require_relative 'walkthrough_diagram'
require_relative 'walkthrough_duck'
require_relative 'walkthrough_element'
require_relative 'walkthrough_environment'
require_relative 'walkthrough_transition'
require_relative 'walkthrough_live'
require_relative 'walkthrough_look'
require_relative 'walkthrough_story'
require_relative 'walkthrough_words'

# storyboard.json (schema_version 1) is the source of truth for a
# walkthrough. This module validates it, derives scene durations (never
# authored), recomputes each scene's content keys, reports stale keys, and
# renders the read-only storyboard.md.
module WalkthroughStoryboard
  class ValidationError < StandardError; end

  SCHEMA_VERSION = 1
  ID_RE = /\A[a-z0-9][a-z0-9-]*\z/
  TRANSITIONS = WalkthroughTransition::TYPES
  FADE_MS = WalkthroughTransition::MS
  CAMERA_ZOOM = (0.5..3.0)
  DEFAULT_TRANSITION = WalkthroughTransition::CUT
  DEFAULT_IMAGE_SIZE = '1024x1024'
  OPS = PrototypeCapture::OPS
  PATCH_OPS = %w[set push delete].freeze
  MD_HEADER = 'Generated from storyboard.json; do not edit'
  BROLL_KIND = 'ai-broll'
  SCENE_KINDS = [ nil, 'screen', BROLL_KIND, WalkthroughCompose::KIND, WalkthroughMessage::KIND, WalkthroughEnvironment::KIND, WalkthroughDiagram::KIND,
                  WalkthroughElement::KIND ].freeze
  BROLL_IMAGE_EXTS = %w[.png .jpg .jpeg .webp].freeze
  BROLL_SECONDS = (1..10)
  SFX_EXTS = %w[.mp3 .wav .m4a .aac .ogg .flac].freeze
  # A scene's sound effect: only `file` is required. `duck_db` nil means the
  # effect never ducks under the voice.
  SFX_DEFAULTS = { 'start' => 0.0, 'gain_db' => -18, 'duck_db' => nil, 'duck_lead' => 0.1 }.freeze
  NARRATION_START_MAX = 60
  KEY_KINDS = { 'frames_key' => 'frames', 'audio_key' => 'audio', 'asset_keys' => 'images', 'broll_key' => 'broll' }.freeze

  VOICE_EQ_PRESETS = { 'warm' => { 'low_shelf_hz' => 150, 'low_shelf_db' => 3, 'cut_hz' => 3500, 'cut_db' => -2.5 } }.freeze
  VOICE_EQ_BANDS = { 'low_shelf' => %w[low_shelf_hz low_shelf_db], 'cut' => %w[cut_hz cut_db] }.freeze

  module_function

  def load(path) = JSON.parse(File.read(path))

  def fps(board) = PrototypeCapture.board_fps(board)

  def scenes(board) = Array(board['scenes']).sort_by { |s| s['order'].to_i }

  # -- validation ----------------------------------------------------------

  # Returns a list of error strings; empty means valid. `root` is the
  # walkthrough directory, used to check that store seeds exist.
  def validate(board, root: nil)
    errors = []
    errors << "schema_version must be #{SCHEMA_VERSION}" unless board['schema_version'] == SCHEMA_VERSION
    errors << 'slug must match [a-z0-9][a-z0-9-]*' unless board['slug'].to_s.match?(ID_RE)
    list = Array(board['scenes'])
    errors << 'scenes must not be empty' if list.empty?
    hyp_ids = Array(board['hypotheses']).map { |h| h['id'] }
    errors.concat(id_and_order_errors(list))
    errors.concat(WalkthroughLive.board_errors(board))
    errors.concat(review_errors(board['review']))
    errors.concat(target_errors(board))
    errors.concat(voice_eq_errors(board.dig('voice', 'eq')))
    errors.concat(pronunciation_errors(board.dig('voice', 'pronunciations')))
    errors.concat(music_errors(board)) unless list.empty?
    errors.concat(WalkthroughTransition.errors(board['transition']))
    errors.concat(WalkthroughLook.errors(board['look']))
    orders = list.to_h { |s| [ s['id'], s['order'].to_i ] }
    by_id = list.to_h { |s| [ s['id'], s ] }
    list.each do |scene|
      label = "scene #{scene['id'].inspect}"
      errors.concat(scene_errors(scene, hyp_ids, orders, root, board: board, by_id: by_id).map { |e| "#{label}: #{e}" })
    end
    errors
  end

  # Optional design target (spec 0.18.0): the name of a
  # change_config.design.targets entry the walkthrough is built against.
  def target_errors(board)
    return [] unless board.key?('target')
    return [] if board['target'].is_a?(String) && board['target'].match?(ChangeSchema::TARGET_NAME)

    [ "target must name a design target (#{ChangeSchema::TARGET_NAME.source})" ]
  end

  # Optional pronunciation aliases: a list of { text, say } objects, each a
  # non-empty string, the texts unique. The voice says `say` for `text`.
  def pronunciation_errors(list)
    return [] if list.nil?
    return [ 'voice.pronunciations must be a list of { text, say } objects' ] unless list.is_a?(Array) && list.all?(Hash)

    errors = list.each_with_index.flat_map do |entry, i|
      errs = (entry.keys - %w[text say]).map { |k| "voice.pronunciations[#{i}].#{k} is not a known field (text, say)" }
      %w[text say].each { |k| errs << "voice.pronunciations[#{i}].#{k} must be a non-empty string" unless entry[k].is_a?(String) && !entry[k].strip.empty? }
      errs
    end
    list.map { |e| e['text'] }.tally.each { |text, n| errors << "voice.pronunciations text #{text.inspect} appears more than once" if n > 1 && text.is_a?(String) }
    errors
  end

  # The optional narration EQ: a preset name or an object of band pairs
  # (`low_shelf_hz`/`low_shelf_db`, `cut_hz`/`cut_db`), each pair all or nothing.
  def voice_eq_errors(eq)
    return [] if eq.nil?
    return [] if eq.is_a?(String) && VOICE_EQ_PRESETS.key?(eq)
    return [ "voice.eq preset must be one of #{VOICE_EQ_PRESETS.keys.join(', ')}" ] if eq.is_a?(String)
    return [ 'voice.eq must be a preset name or an object' ] unless eq.is_a?(Hash)

    known = VOICE_EQ_BANDS.values.flatten
    errors = (eq.keys - known).map { |k| "voice.eq.#{k} is not a known field (#{known.join(', ')})" }
    errors << 'voice.eq must set at least one band' if eq.empty?
    VOICE_EQ_BANDS.each_value do |hz, db|
      errors << "voice.eq.#{hz} and voice.eq.#{db} must be set together" if eq.key?(hz) != eq.key?(db)
      errors << "voice.eq.#{hz} must be a number from 20 to 20000" if eq.key?(hz) && !(eq[hz].is_a?(Numeric) && eq[hz].between?(20, 20_000))
      errors << "voice.eq.#{db} must be a number from -24 to 24" if eq.key?(db) && !(eq[db].is_a?(Numeric) && eq[db].between?(-24, 24))
    end
    errors
  end

  # The EQ as an object (a preset expanded), or nil when absent or invalid.
  def voice_eq(board)
    eq = board.dig('voice', 'eq')
    eq = VOICE_EQ_PRESETS[eq] if eq.is_a?(String)
    eq.is_a?(Hash) && !eq.empty? && voice_eq_errors(eq).empty? ? eq : nil
  end

  # The review object roast reads: what the artifact is, who it is for, and the
  # outcomes a viewer must be able to state afterward. Optional here (see
  # warnings); when present it must be well formed.
  def review_errors(review)
    return [] if review.nil?
    return [ 'review must be an object' ] unless review.is_a?(Hash)

    errors = []
    kinds = ChangeSchema::VIDEO_REVIEW_KINDS
    errors << "review.kind must be one of #{kinds.join(', ')}" if review.key?('kind') && !kinds.include?(review['kind'])
    errors << 'review.audience must be a non-empty string' if review.key?('audience') && review['audience'].to_s.strip.empty?
    if review.key?('purpose') && !(review['purpose'].is_a?(Array) && !review['purpose'].empty? && review['purpose'].all? { |p| p.is_a?(String) && !p.strip.empty? })
      errors << 'review.purpose must be a non-empty array of strings'
    end
    errors
  end

  # Advisory findings that never fail validation. Roast refuses to run without a
  # review audience and purpose, so their absence is worth saying early.
  def warnings(board) = review_warnings(board) + story_warnings(board) + soft_zoom_warnings(board) + density_warnings(board) + element_warnings(board) + hook_warnings(board) +
                        close_warnings(board)

  # A beat whose entrance had to be clamped still lands on its frame.
  def element_warnings(board)
    scenes(board).select { |s| WalkthroughElement.element?(s) }.flat_map { |s| WalkthroughElement.warnings(s, board) }
  end

  def density_warnings(board)
    scenes(board).select { |s| s.is_a?(Hash) && WalkthroughDiagram.diagram?(s) }.flat_map { |s| WalkthroughDiagram.density_warnings(s) }
  end

  # The hook: a film should open on its idea, not on a logo. A scene counts
  # as logo-only when its id or screen file names a logo.
  LOGO = %r{(?:\A|[-_./])logo(?:\z|[-_.])}i

  def hook_warnings(board)
    first = scenes(board).first
    return [] unless first.is_a?(Hash)
    return [] unless [ first['id'], first.dig('screen', 'html') ].compact.any? { |v| v.to_s.match?(LOGO) }

    [ "scene #{first['id']}: the film opens on a logo-only scene; open on the idea and move the logo to the close" ]
  end

  # The close: the last line should end with room to land, at least
  # CLOSE_TAIL_MS before the film does.
  CLOSE_TAIL_MS = 1500

  def close_warnings(board)
    last = scenes(board).last
    return [] unless last.is_a?(Hash) && last.dig('narration', 'measured_ms').to_i.positive?

    spoken = PrototypeCapture.narration_start_ms(last) + last.dig('narration', 'measured_ms').to_i
    tail = PrototypeCapture.scene_duration(last) - spoken
    return [] if tail >= CLOSE_TAIL_MS

    [ "scene #{last['id']}: the final narration ends #{tail} ms before the film does; leave at least #{CLOSE_TAIL_MS} ms (raise timing.pad_ms)" ]
  end

  # A missing or broken story block warns here; render refuses it before the
  # first paid call (WalkthroughStory.preflight!).
  def story_warnings(board) = WalkthroughStory.warnings(board).map { |e| "story: #{e}" }

  def review_warnings(board)
    return [ 'review is absent: roast refuses to run without an audience and a purpose (add a review object with kind, audience, purpose)' ] unless board.key?('review')

    review = board['review'].is_a?(Hash) ? board['review'] : {}
    %w[audience purpose].reject { |k| review[k] && !Array(review[k]).empty? && !review[k].to_s.strip.empty? }
                        .map { |k| "review.#{k} is missing: roast refuses to run without it" }
  end

  # A viewport pinned to dpr 1 opts out of the derived capture dpr, so a
  # zoomed scene resamples small text up from too few pixels.
  def soft_zoom_warnings(board)
    return [] unless board.dig('viewport', 'dpr') == 1

    Array(board['scenes']).select { |s| s.is_a?(Hash) && s.dig('camera', 'zoom').to_f > 1 }
                          .map { |s| "scene #{s['id']}: camera.zoom #{s.dig('camera', 'zoom')} with viewport.dpr 1 renders soft text; drop viewport.dpr or raise it" }
  end

  def validate!(board, root: nil)
    errors = validate(board, root: root)
    raise ValidationError, errors.join("\n") unless errors.empty?

    board
  end

  def id_and_order_errors(list)
    errors = []
    ids = list.map { |s| s['id'] }
    ids.each { |id| errors << "scene id #{id.inspect} must match [a-z0-9][a-z0-9-]*" unless id.to_s.match?(ID_RE) }
    ids.tally.each { |id, n| errors << "scene id #{id.inspect} is not unique" if n > 1 }
    orders = list.map { |s| s['order'] }
    errors << 'scene order must be integers unique and contiguous from 1' unless orders.all?(Integer) && orders.sort == (1..list.size).to_a
    errors
  end

  def scene_errors(scene, hyp_ids, orders, root, board: {}, by_id: {})
    errors = []
    errors << 'duration_ms is derived and must not be authored' if scene.key?('duration_ms') || scene['timing'].is_a?(Hash) && scene['timing'].key?('duration_ms')
    errors.concat(transition_errors(scene.dig('timing', 'transition')))
    errors.concat(duck_errors(scene['timing']))
    errors.concat(narration_start_errors(scene))
    errors.concat(sfx_errors(scene, root))
    errors.concat(camera_errors(scene['camera']))
    errors.concat(scene_interaction_errors(scene))
    errors.concat(anchor_scene_errors(scene))
    errors.concat(pending_errors(scene))
    errors.concat(navigate_errors(scene, board))
    errors.concat(timeline_errors(scene, board))
    errors.concat(overlap_errors(scene, board))
    Array(scene['hypotheses']).each { |h| errors << "hypothesis #{h} is not in the top-level list" unless hyp_ids.include?(h) }
    errors << 'needs at least one requirement or assumption' if Array(scene['requirements']).empty? && Array(scene['assumptions']).empty?
    errors.concat(kind_errors(scene, root))
    errors.concat(WalkthroughBrowserFrame.errors(scene))
    errors.concat(WalkthroughInset.errors(scene, live: WalkthroughLive.live?(scene)))
    if WalkthroughDiagram.diagram?(scene)
      errors.concat(WalkthroughDiagram.errors(scene, root, board: board))
      errors.concat(store_errors(scene, orders, root)) if scene['store']
      LIVE_ONLY.each { |key| errors << "#{key} needs a live board (a diagram scene is a prototype screen)" if scene.key?(key) && !scene[key].nil? }
    elsif WalkthroughElement.element?(scene)
      errors.concat(WalkthroughElement.errors(scene, board))
      LIVE_ONLY.each { |key| errors << "#{key} needs a live board (an element scene is a generated page)" if scene.key?(key) && !scene[key].nil? }
    elsif WalkthroughEnvironment.environment?(scene)
      errors.concat(WalkthroughEnvironment.errors(scene, root))
      errors.concat(store_errors(scene, orders, root)) if scene['store']
      LIVE_ONLY.each { |key| errors << "#{key} needs a live board (an environment scene is a prototype screen)" if scene.key?(key) && !scene[key].nil? }
    elsif WalkthroughMessage.message?(scene) && !live?(scene)
      errors.concat(WalkthroughMessage.errors(scene, { orders: orders, board: board, root: root }))
      errors.concat(store_errors(scene, orders, root)) if scene['store']
      LIVE_ONLY.each { |key| errors << "#{key} needs a live board (a message scene without screen.html)" if scene.key?(key) && !scene[key].nil? }
    elsif live?(scene)
      errors.concat(WalkthroughLive.scene_errors(scene, board, orders, by_id, root: root))
    else
      errors.concat(store_errors(scene, orders, root)) if scene['store']
      LIVE_ONLY.each { |key| errors << "#{key} needs a screen.url (a live scene)" if scene.key?(key) && !scene[key].nil? }
    end
    errors
  end

  LIVE_ONLY = %w[persona session_from_scene wait storage device devices layout cursor frame_clock headers].freeze

  # Interactions are a list, or for a live or compose scene a list per
  # device: { "desktop": [...], "phone": [...] }.
  def scene_interaction_errors(scene)
    list = scene['interactions']
    return interaction_errors(Array(list), live: live?(scene)) unless list.is_a?(Hash)
    return [ 'per-device interactions need a live or compose scene' ] unless live?(scene)

    list.flat_map do |device, ops|
      next [ "interactions.#{device} must be a list" ] unless ops.is_a?(Array)

      interaction_errors(ops, live: true).map { |e| "#{device} #{e}" }
    end
  end

  def broll?(scene) = scene['kind'] == BROLL_KIND

  # Captured in real time (a live or compose scene).
  def live?(scene) = WalkthroughLive.realtime?(scene)

  # A screen scene needs screen.html; an ai-broll scene needs a broll block and
  # carries no screen.
  def kind_errors(scene, root)
    return [ "kind #{scene['kind'].inspect} must be one of screen, #{BROLL_KIND}, #{WalkthroughCompose::KIND}, #{WalkthroughMessage::KIND}, #{WalkthroughEnvironment::KIND}, #{WalkthroughDiagram::KIND}, #{WalkthroughElement::KIND}" ] unless SCENE_KINDS.include?(scene['kind'])
    return broll_errors(scene, root) if broll?(scene)
    return [] if WalkthroughLive.builtin?(scene) || WalkthroughElement.element?(scene)

    screen = scene['screen'].is_a?(Hash) ? scene['screen'] : {}
    return [ 'screen takes exactly one of html or url' ] if screen.key?('html') && screen.key?('url')
    return [] if screen.key?('url')

    screen['html'].to_s.empty? ? [ 'screen.html or screen.url is required' ] : []
  end

  def broll_spec(scene)
    { 'model' => BRoll::MODEL, 'fallback' => 'kenburns' }.merge(scene['broll'].is_a?(Hash) ? scene['broll'] : {})
  end

  def broll_errors(scene, root)
    return [ 'broll is required for an ai-broll scene' ] unless scene['broll'].is_a?(Hash)

    spec = broll_spec(scene)
    errors = []
    errors << 'an ai-broll scene must not carry screen.html' if scene.dig('screen', 'html')
    errors.concat(broll_image_errors(spec['source_image'].to_s, root))
    errors << 'broll.prompt is required' if spec['prompt'].to_s.strip.empty?
    unless spec['seconds'].is_a?(Integer) && BROLL_SECONDS.cover?(spec['seconds'])
      errors << "broll.seconds must be an integer in #{BROLL_SECONDS.min}..#{BROLL_SECONDS.max}"
    end
    errors << "broll.model #{spec['model']} is retired; use #{BRoll::MODEL}" if spec['model'].to_s.match?(BRoll::RETIRED_MODEL_RE)
    errors << "broll.fallback must be one of #{BRoll::FALLBACKS.join(', ')}" unless BRoll::FALLBACKS.include?(spec['fallback'])
    errors
  end

  def broll_image_errors(src, root)
    return [ 'broll.source_image is required' ] if src.empty?
    return [ 'broll.source_image must be inside the walkthrough directory' ] unless WalkthroughEnvironment.inside_walkthrough?(src, root)
    return [ 'broll.source_image must be a png, jpg, or webp' ] unless BROLL_IMAGE_EXTS.include?(File.extname(src).downcase)
    return [ "broll.source_image #{src} does not exist" ] if root && !File.file?(File.join(root, src))

    []
  end

  # `narration_start` delays the voice line inside its scene. The scene is
  # sized to fit it (PrototypeCapture.scene_duration), so the only way it
  # cannot fit is a bad value or no line at all.
  def narration_start_errors(scene)
    return [] unless scene.key?('narration_start')

    start = scene['narration_start']
    unless start.is_a?(Numeric) && start >= 0 && start <= NARRATION_START_MAX
      return [ "narration_start must be a number of seconds in 0..#{NARRATION_START_MAX} (got #{start.inspect})" ]
    end
    return [ "narration_start #{start} needs narration.text: there is no voice line to start late" ] if scene.dig('narration', 'text').to_s.strip.empty?

    []
  end

  def sfx?(scene) = scene['sfx'].is_a?(Hash)

  def sfx_spec(scene) = SFX_DEFAULTS.merge(scene['sfx'].compact)

  # Resolved like broll.source_image: relative to the storyboard, inside the
  # walkthrough directory.
  def sfx_errors(scene, root)
    return [] unless scene.key?('sfx')
    return [ 'sfx must be an object with a file' ] unless sfx?(scene)

    spec = sfx_spec(scene)
    errors = sfx_file_errors(spec['file'].to_s, root)
    unknown = spec.keys - SFX_DEFAULTS.keys - [ 'file' ]
    errors << "sfx has unknown keys: #{unknown.join(', ')}" unless unknown.empty?
    errors << 'sfx.start must be a number of seconds >= 0' unless spec['start'].is_a?(Numeric) && spec['start'] >= 0
    errors << 'sfx.gain_db must be a number in -60..12' unless spec['gain_db'].is_a?(Numeric) && (-60..12).cover?(spec['gain_db'])
    errors << 'sfx.duck_db must be a number in -60..0' unless spec['duck_db'].nil? || (spec['duck_db'].is_a?(Numeric) && (-60..0).cover?(spec['duck_db']))
    errors << 'sfx.duck_lead must be a number of seconds in 0..2' unless spec['duck_lead'].is_a?(Numeric) && (0..2).cover?(spec['duck_lead'])
    errors
  end

  def sfx_file_errors(src, root)
    return [ 'sfx.file is required' ] if src.empty?
    return [ 'sfx.file must be inside the walkthrough directory' ] unless WalkthroughEnvironment.inside_walkthrough?(src, root)
    return [ "sfx.file must be one of #{SFX_EXTS.join(', ')}" ] unless SFX_EXTS.include?(File.extname(src).downcase)
    return [ "sfx.file #{src} does not exist" ] if root && !File.file?(File.join(root, src))

    []
  end

  # The music bed's start offset, in ms on the timeline (0 when unset).
  def music_start_ms(board) = ((board.dig('music', 'start') || 0) * 1000).round

  def music_fade_in_ms(board) = ((board.dig('music', 'fade_in') || 0) * 1000).round

  # The bed's render-time outro in ms, nil when unset (the renderer's default).
  def music_fade_out_ms(board)
    fade = board.dig('music', 'fade_out')
    fade.nil? ? nil : (fade * 1000).round
  end

  # The music bed's length: the timeline from its start to the end.
  def music_length_ms(board, total_ms) = total_ms - music_start_ms(board)

  # music.start: seconds, >= 0 and below the total; music.fade_in: 0..2 s;
  # music.fade_out: 0..5 s (0 turns the outro off).
  def music_errors(board)
    music = board['music']
    return [] unless music.is_a?(Hash)

    errors = []
    start = music['start']
    unless start.nil? || (start.is_a?(Numeric) && start >= 0 && (start * 1000) < timeline(board)['total_ms'])
      errors << 'music.start must be a number of seconds >= 0 and below the total length'
    end
    fade = music['fade_in']
    errors << 'music.fade_in must be a number of seconds in 0..2' unless fade.nil? || (fade.is_a?(Numeric) && (0..2).cover?(fade))
    out = music['fade_out']
    errors << 'music.fade_out must be a number of seconds in 0..5' unless out.nil? || (out.is_a?(Numeric) && (0..5).cover?(out))
    errors
  end

  # Optional music duck overrides; absent keys take WalkthroughDuck's defaults.
  def duck_errors(timing)
    return [] unless timing.is_a?(Hash)

    errors = []
    db = timing['music_duck_db']
    errors << 'timing.music_duck_db must be a number in -60..0' unless db.nil? || (db.is_a?(Numeric) && (-60..0).cover?(db))
    %w[music_duck_attack_ms music_duck_release_ms].each do |k|
      v = timing[k]
      range = WalkthroughDuck::RAMP_MS
      errors << "timing.#{k} must be an integer in #{range.min}..#{range.max}" unless v.nil? || (v.is_a?(Integer) && range.cover?(v))
    end
    errors
  end

  def transition_errors(transition) = WalkthroughTransition.errors(transition)

  # A declared camera zoom is the only way a scene may resize the device
  # frame (the UX lint's device-frame rule); the screen scales the whole frame
  # uniformly, never reshapes it.
  def camera_errors(camera)
    return [] if camera.nil?
    return [ 'camera must be an object' ] unless camera.is_a?(Hash)
    return [ "camera has unknown keys: #{(camera.keys - %w[zoom focus]).join(', ')}" ] unless (camera.keys - %w[zoom focus]).empty?

    zoom = camera['zoom']
    zoom.is_a?(Numeric) && CAMERA_ZOOM.cover?(zoom) ? [] : [ "camera.zoom must be a number in #{CAMERA_ZOOM.min}..#{CAMERA_ZOOM.max}" ]
  end

  # Per-op fields: key needs a valid chord, scroll deltas are integers.
  def op_shape_errors(op)
    case op['op']
    when 'key'
      begin
        PrototypeCapture.key_chord(op['keys'])
        []
      rescue ArgumentError => e
        [ e.message ]
      end
    when 'scroll' then scroll_shape_errors(op)
    when 'tap' then tap_shape_errors(op)
    when 'wait' then wait_shape_errors(op)
    else %w[ms ease block offset_px press_ms navigate].filter_map { |k| "#{k} applies only to #{k.start_with?('press', 'nav') ? 'a tap' : 'a scroll'} op" if op.key?(k) }
    end
  end

  # Scroll deltas are integers; `ms` makes the scroll glide over that many
  # ms with `ease` (default ease-in-out), and needs a delta to glide by.
  def scroll_shape_errors(op)
    errs = %w[dx dy].filter_map { |k| "scroll #{k} must be an integer (pixels)" if op.key?(k) && !op[k].is_a?(Integer) }
    errs += %w[press_ms navigate].filter_map { |k| "#{k} applies only to a tap op" if op.key?(k) }
    if op.key?('ms')
      ms = PrototypeCapture::SCROLL_MS
      errs << "scroll ms must be an integer in #{ms.min}..#{ms.max}" unless op['ms'].is_a?(Integer) && ms.cover?(op['ms'])
      errs << 'a gliding scroll (ms) needs dx or dy' unless op.key?('dx') || op.key?('dy')
    elsif op.key?('ease')
      errs << 'scroll ease needs ms'
    end
    errs << "scroll ease must be one of #{PrototypeCapture::SCROLL_EASES.join(', ')}" if op.key?('ease') && !PrototypeCapture::SCROLL_EASES.include?(op['ease'])
    errs + scroll_align_errors(op)
  end

  # block and offset_px place an into-view scroll (no dx, dy or ms).
  def scroll_align_errors(op)
    keys = %w[block offset_px].select { |k| op.key?(k) }
    return [] if keys.empty?

    blocks = PrototypeCapture::SCROLL_BLOCKS
    errs = []
    errs << "scroll block must be one of #{blocks.join(', ')}" if op.key?('block') && !blocks.include?(op['block'])
    errs << 'scroll offset_px must be an integer (pixels)' if op.key?('offset_px') && !op['offset_px'].is_a?(Integer)
    errs << "scroll #{keys.join(' and ')} applies only to an into-view scroll (no dx, dy or ms)" if %w[dx dy ms].any? { |k| op.key?(k) }
    errs
  end

  # A wait op with `selector` holds the ops after it until that selector is
  # visible (state: visible, the only state), up to timeout_ms.
  def wait_shape_errors(op)
    range = PrototypeCapture::WAIT_FOR_RANGE
    errs = []
    errs << 'wait selector must be a non-empty string' if op.key?('selector') && !(op['selector'].is_a?(String) && !op['selector'].strip.empty?)
    errs << 'wait state must be visible' if op.key?('state') && op['state'] != 'visible'
    errs << "wait timeout_ms must be an integer in #{range.min}..#{range.max}" if op.key?('timeout_ms') && !(op['timeout_ms'].is_a?(Integer) && range.cover?(op['timeout_ms']))
    errs << "wait #{%w[state timeout_ms].select { |k| op.key?(k) }.join(' and ')} needs selector" if !op.key?('selector') && (op.key?('state') || op.key?('timeout_ms'))
    errs
  end

  def tap_shape_errors(op)
    range = PrototypeCapture::PRESS_RANGE
    errs = %w[ms ease dx dy block offset_px].filter_map { |k| "#{k} applies only to a scroll op" if op.key?(k) }
    errs << "tap press_ms must be an integer in #{range.min}..#{range.max}" if op.key?('press_ms') && !(op['press_ms'].is_a?(Integer) && range.cover?(op['press_ms']))
    errs << 'tap navigate must be true or false' if op.key?('navigate') && ![ true, false ].include?(op['navigate'])
    errs
  end

  # Every timing conflict of a scene, found on frames by its event
  # timeline, one per device: input on or after a navigate tap's release,
  # overlapping scrolls (a glide or an instant scroll) or presses on one
  # target, and a tap that releases past the scene's last frame. Each device
  # is its own page, so two devices never conflict with each other. A list
  # whose ops fail their shape checks is skipped; those errors say why.
  def timeline_errors(scene, board)
    list = scene['interactions']
    return [] if list.nil? || unresolved?(scene)

    fps = fps(board)
    frames = timeline_frames(scene, fps)
    lists = list.is_a?(Hash) ? list.map { |device, ops| [ "#{device}: ", ops ] } : [ [ '', list ] ]
    lists.flat_map do |prefix, ops|
      next [] unless ops.is_a?(Array) && ops.all?(Hash)

      WalkthroughTimeline.build(ops, fps: fps, frames: frames).conflicts.map { |c| "#{prefix}#{c}" }
    rescue ArgumentError, TypeError
      []
    end
  end

  # The frames a scene's ops are checked against. Before narration is
  # measured, a scene with no timing.min_ms has no length yet, so it gets a
  # provisional one reaching its last event: nothing can be late until the
  # voice sets the real length.
  def timeline_frames(scene, fps)
    frames = PrototypeCapture.frame_count(PrototypeCapture.scene_duration(scene), fps)
    return frames unless provisional_length?(scene)

    list = scene['interactions']
    ops = (list.is_a?(Hash) ? list.values : [ list ]).flatten.select { |op| op.is_a?(Hash) && PrototypeCapture::OPS.include?(op['op']) }
    last = WalkthroughTimeline.build(ops, fps: fps, frames: 0).events.map(&:frame).max
    [ frames, last.to_i + 1 ].max
  rescue ArgumentError, TypeError
    frames
  end

  def provisional_length?(scene)
    scene['narration'].is_a?(Hash) && !scene['narration'].key?('measured_ms') && scene.dig('timing', 'min_ms').nil?
  end

  # An overlapping transition blends the scene's first `ms` with the scene
  # before, so the scene must be at least that long.
  def overlap_errors(scene, board)
    list = scenes(board)
    i = list.index(scene).to_i
    return [] unless i.positive?

    fps = fps(board)
    overlap = WalkthroughTimeline.overlap_frames(board, scene, fps)
    frames = PrototypeCapture.frame_count(WalkthroughLive.duration_ms(board, scene), fps)
    return [] if overlap <= frames

    [ "the transition into this scene overlaps #{overlap} frames, longer than the scene's #{frames}; lengthen the scene or shorten the transition" ]
  rescue ArgumentError, TypeError, NoMethodError
    []
  end

  # A tap with `navigate: true` carries straight into the next scene: one
  # per scene, on a live scene, in the lead device's list (the session the
  # next scene starts from), and the next scene (by order) is a live scene
  # whose session_from_scene is this one, filming only the tapping device,
  # and no other scene starts from this one's session. The two capture as
  # one continuous run (WalkthroughTimeline.cut), so the tapping scene is
  # trimmed to end at the tap plus the transition, and its voice line has
  # to end by the tap. Order on frames is timeline_errors' job.
  def navigate_errors(scene, board)
    lists = scene['interactions'].is_a?(Hash) ? scene['interactions'].values : [ scene['interactions'] ]
    navs = lists.flat_map { |l| Array(l).select { |op| op.is_a?(Hash) && op['navigate'] == true } }
    return [] if navs.empty?
    return [ 'a navigate tap takes t_ms, not at (the scene length depends on it)' ] if navs.any? { |op| op.key?('at') }
    return [ 'a navigate tap needs a live scene (screen.url)' ] unless WalkthroughLive.live?(scene)

    errs = []
    errs << 'only one navigate tap per scene' if navs.size > 1
    lead = WalkthroughDevice.devices(scene).first
    if scene['interactions'].is_a?(Hash) && Array(scene['interactions'][lead]).none? { |op| navs.include?(op) }
      errs << "a navigate tap must be in the #{lead} interactions (the session the next scene starts from)"
    end
    list = scenes(board)
    nxt = list[list.index(scene).to_i + 1]
    unless nxt && WalkthroughLive.live?(nxt) && nxt['session_from_scene'] == scene['id']
      errs << "a navigate tap needs the next scene to be live with session_from_scene #{scene['id'].inspect}"
    end
    others = list.select { |s| s['session_from_scene'] == scene['id'] && !s.equal?(nxt) }.map { |s| s['id'] }
    errs << "only the next scene may start from a navigate tap's session (#{others.join(', ')})" unless others.empty?
    if nxt && WalkthroughLive.live?(nxt)
      errs.concat(navigate_next_errors(scene, nxt, lead))
      errs.concat(navigate_spec_errors(board, scene, nxt, lead))
      unless WalkthroughLive.headers(board, scene) == WalkthroughLive.headers(board, nxt)
        errs << "a navigate pair films one page, so the next scene's headers must match #{scene['id'].inspect}'s"
      end
    end
    errs.concat(navigate_fit_errors(scene, board))
    errs.concat(navigate_device_length_errors(scene, board, lead))
    errs
  end

  # Every device of a tapping scene films only up to the trimmed length
  # (cut plus overlap), so a non-lead device's input must fit inside it: a
  # shared list hands the navigate tap to every device, and on a cut its
  # release lands one frame past a non-lead device's last frame.
  def navigate_device_length_errors(scene, board, lead)
    cut = WalkthroughLive.navigate_cut(board, scene) or return []
    WalkthroughDevice.devices(scene).drop(1).flat_map do |device|
      next [] if device == lead

      ops = WalkthroughLive.interactions_for(scene, device)
      WalkthroughTimeline.build(ops, fps: fps(board), frames: cut['frames']).conflicts.map do |c|
        "#{device}: #{c} (the scene is trimmed to the navigate tap; give each device its own interactions)"
      end
    rescue ArgumentError, TypeError
      []
    end
  end

  # The next scene continues the tapping device's page, so it films that
  # device and only it: a different lead device would start on another
  # page, and a second device has no page carried into it. It never loads
  # its url, so a page wait or seeded storage has nothing to act on, and
  # the run has one desktop inset at most.
  def navigate_next_errors(scene, nxt, lead)
    devices = WalkthroughDevice.devices(nxt)
    return [ "a navigate tap on #{lead} needs the next scene #{nxt['id'].inspect} to lead with #{lead}, not #{devices.first}" ] if devices.first != lead
    return [ "the scene after a navigate tap films only the tapping device (#{lead}), not #{(devices - [ lead ]).join(', ')}" ] if devices.size > 1

    errs = %w[wait storage].filter_map { |k| "#{k} has no effect on the scene after a navigate tap (it continues the page)" if nxt.key?(k) }
    errs << 'the scene after a navigate tap cannot navigate again (a run is two scenes)' if WalkthroughTimeline.navigate_tap(nxt, lead)
    errs << 'only one scene of a navigate run may have an inset' if WalkthroughInset.inset?(scene) && WalkthroughInset.inset?(nxt)
    errs
  end

  CAPTURE_SPEC_KEYS = %w[w h dpr mobile].freeze

  # The run films both scenes with the tapping scene's capture spec, so the
  # next scene must declare the same one: device mode (phone or
  # phone-fullbleed), CSS viewport and dpr. Anything else would be
  # stretched into the next scene's layout with its taps misaligned.
  def navigate_spec_errors(board, scene, nxt, lead)
    src = WalkthroughDevice.specs(board, scene).find { |s| s['name'] == lead } or return []
    dst = WalkthroughDevice.specs(board, nxt).first or return []
    diffs = CAPTURE_SPEC_KEYS.reject { |k| src[k] == dst[k] }.map { |k| "#{k} #{src[k].inspect} vs #{dst[k].inspect}" }
    if WalkthroughDevice.fullbleed?(scene) != WalkthroughDevice.fullbleed?(nxt)
      diffs.unshift("device #{WalkthroughDevice.layout_name(scene)} vs #{WalkthroughDevice.layout_name(nxt)}")
    end
    return [] if diffs.empty?

    [ "the scene after a navigate tap must capture like the tapping scene (#{diffs.join(', ')}); " \
      'the run films both with the tapping scene\'s spec' ]
  rescue ArgumentError, TypeError, NoMethodError
    []
  end

  # Every navigate scene's fit against its measured narration, for a
  # recheck once generated or cached audio has replaced measured_ms.
  def navigate_fit_report(board)
    scenes(board).flat_map { |scene| navigate_fit_errors(scene, board).map { |e| "scene #{scene['id']}: #{e}" } }
  end

  # The tapping scene ends at the tap plus the overlap, so its voice line
  # (narration_start plus measured_ms) must end by the tap.
  def navigate_fit_errors(scene, board)
    fps = fps(board)
    cut = WalkthroughLive.navigate_cut(board, scene) or return []
    line_ms = PrototypeCapture.narration_start_ms(scene) + scene.dig('narration', 'measured_ms').to_i
    tap_ms = WalkthroughTimeline.frames_ms(cut['cut_frame'], fps)
    return [] if line_ms <= tap_ms

    [ "narration no longer fits: the scene is trimmed to its navigate tap at #{tap_ms} ms (plus the transition), " \
      "but its voice line runs to #{line_ms} ms; move the tap later or shorten the line" ]
  rescue ArgumentError, TypeError
    []
  end

  def interaction_errors(interactions, live: false)
    errors = WalkthroughLive.interaction_errors(interactions, live: live)
    ops = live ? WalkthroughLive::OPS : OPS
    last = -1
    interactions.each_with_index do |op, i|
      errors << "interaction #{i}: op #{op['op'].inspect} must be one of #{ops.join(', ')}" unless ops.include?(op['op'])
      errors << "interaction #{i}: target is required for #{op['op']}" if !%w[wait key].include?(op['op']) && op['target'].to_s.empty?
      errors.concat(op_shape_errors(op).map { |e| "interaction #{i}: #{e}" })
      next errors.concat(anchor_shape_errors(op).map { |e| "interaction #{i}: #{e}" }) if op.key?('at')

      t = op['t_ms']
      if !t.is_a?(Integer) || t.negative?
        errors << "interaction #{i}: t_ms must be a non-negative integer"
      elsif t < last
        errors << "interaction #{i}: t_ms must be non-decreasing"
      else
        last = t
      end
    end
    errors
  end

  def store_errors(scene, orders, root)
    store = scene['store']
    return [ 'store must be an object' ] unless store.is_a?(Hash)

    errors = []
    if (seed = store['seed'])
      errors << "store.seed #{seed} must be under data/" unless seed.start_with?('data/') && !seed.include?('..')
      errors << "store.seed #{seed} does not exist" if root && !File.file?(File.join(root, seed))
    end
    if (from = store['from_scene'])
      if !orders.key?(from)
        errors << "store.from_scene #{from} is not a scene"
      elsif orders[from] >= scene['order'].to_i
        errors << "store.from_scene #{from} must be an earlier scene"
      end
    end
    Array(store['patch']).each_with_index do |op, i|
      errors << "store.patch #{i}: op must be one of #{PATCH_OPS.join(', ')}" unless PATCH_OPS.include?(op['op'])
      errors << "store.patch #{i}: path is required" if op['path'].to_s.empty?
    end
    errors << 'store.prng_seed must be an integer' if store.key?('prng_seed') && !store['prng_seed'].is_a?(Integer)
    errors
  end

  # A scene that cannot be filmed yet: `pending: { reason }`. Drafts render
  # it as a placeholder card (WalkthroughDraftBoard); --final refuses it.
  def pending_errors(scene)
    pending = scene['pending']
    return [] if pending.nil? || (pending.is_a?(Hash) && pending.keys == %w[reason] && !pending['reason'].to_s.strip.empty?)

    [ 'pending must be { "reason": "<why it cannot be filmed yet>" }' ]
  end

  # -- word anchors ----------------------------------------------------------

  ANCHOR_KEYS = %w[word nth offset_ms fallback_t_ms].freeze
  SCENE_ANCHOR_KEYS = %w[start_at end_at].freeze

  # An op lands on a word of its own scene's narration with
  # at: { word:, nth: (default 1), offset_ms: (default 0) }, instead of t_ms.
  def anchor_shape_errors(op)
    at = op['at']
    return [ 'takes exactly one of t_ms or at' ] if op.key?('t_ms')
    return [ 'at must be an object { word, nth, offset_ms }' ] unless at.is_a?(Hash)

    errs = (at.keys - ANCHOR_KEYS).map { |k| "at.#{k} is not a known field (#{ANCHOR_KEYS.join(', ')})" }
    word = at['word']
    errs << 'at.word must be one spoken word' unless word.is_a?(String) && !word.strip.include?(' ') && !WalkthroughWords.normalize(word).empty?
    errs << 'at.nth must be a positive integer' if at.key?('nth') && !(at['nth'].is_a?(Integer) && at['nth'].positive?)
    errs << 'at.offset_ms must be an integer' if at.key?('offset_ms') && !at['offset_ms'].is_a?(Integer)
    errs << 'at.fallback_t_ms must be a non-negative integer' if at.key?('fallback_t_ms') && !(at['fallback_t_ms'].is_a?(Integer) && !at['fallback_t_ms'].negative?)
    errs
  end

  # Ops that take a t_ms from an anchor: interaction ops and element steps.
  def anchored_ops(scene)
    WalkthroughLive.all_interactions(scene).select { |op| op.is_a?(Hash) && op.key?('at') } + WalkthroughElement.anchored_steps(scene)
  end

  # Any anchor in the scene: an op, or an element beat's land_at or exit_at.
  def anchored?(scene) = anchored_ops(scene).any? || WalkthroughElement.anchored_beats(scene).any?

  # An anchored op (or element beat) not yet resolved by resolve_anchors.
  def unresolved?(scene) = anchored_ops(scene).any? { |op| !op.key?('t_ms') } || !WalkthroughElement.resolved?(scene)

  # Back to the authored shape: exactly one of t_ms or at on every op, and
  # no resolved time beside an anchored beat.
  def unresolve!(scene)
    anchored_ops(scene).each { |op| op.delete('t_ms') }
    WalkthroughElement.strip_resolved!(scene)
  end

  # Scene windows are not anchorable in v1, and an anchor resolves only
  # against its own scene's narration.
  def anchor_scene_errors(scene)
    errs = SCENE_ANCHOR_KEYS.filter_map { |k| "#{k} is not supported; scene placement is derived (anchor ops with at)" if scene.key?(k) }
    narrated = !scene.dig('narration', 'text').to_s.strip.empty?
    errs << 'an op with at needs this scene to have narration' if !narrated && anchored?(scene)
    errs
  end

  # Gives every anchored op its scene-local t_ms from the scene's cached
  # narration alignment: narration start plus the word's start plus
  # offset_ms, snapped once to the nearest frame. A negative time clamps to
  # 0 with a warning. Raises ValidationError on a missing word or
  # alignment, a time past the scene's end, or ops out of order; returns
  # the warnings. Run after narration (measured_ms set), before capture.
  def resolve_anchors(board, cache)
    warnings = []
    errors = []
    scenes(board).each do |scene|
      next unless anchored?(scene)

      label = "scene #{scene['id'].inspect}"
      begin
        warnings.concat(resolve_scene(board, scene, cache).map { |w| "#{label}: #{w}" })
      rescue WalkthroughWords::Missing, ValidationError => e
        errors << "#{label}: #{e.message}"
      end
    end
    raise ValidationError, errors.join("\n") unless errors.empty?

    warnings
  end

  def resolve_scene(board, scene, cache)
    words = scene_words(board, scene, cache)
    duration = WalkthroughLive.duration_ms(board, scene)
    warnings = []
    interaction_lists(scene).each do |prefix, ops|
      ops.each_with_index do |op, i|
        next unless op.is_a?(Hash) && op.key?('at')

        ms, warning = anchor_ms(scene, words, op['at'])
        warnings << "#{prefix}interaction #{i} #{warning}" if warning
        op['t_ms'] = snap_ms(ms, fps(board))
        next if PrototypeCapture.frame_at(op['t_ms'], fps(board)) < PrototypeCapture.frame_count(duration, fps(board))

        raise ValidationError, "#{prefix}interaction #{i} (at #{op['at']['word'].inspect}) resolves to #{op['t_ms']} ms, past the last frame of the scene's #{duration} ms"
      end
      order_errors(ops).each { |e| raise ValidationError, "#{prefix}#{e}" }
    end
    timeline_errors(scene, board).each { |e| raise ValidationError, e }
    warnings.concat(resolve_element(board, scene, words)) if WalkthroughElement.element?(scene)
    warnings
  end

  # An element scene's anchored steps take a t_ms like an op; its anchored
  # beat times are resolved beside the anchor, then every beat window is
  # checked against the scene (bounds, order, clamps as warnings).
  def resolve_element(board, scene, words)
    rate = fps(board)
    warnings = WalkthroughElement.steps(scene).each_with_index.filter_map do |step, i|
      next unless step.key?('at')

      ms, warning = anchor_ms(scene, words, step['at'])
      step['t_ms'] = snap_ms(ms, rate)
      "element step #{i} #{warning}" if warning
    end
    warnings + WalkthroughElement.resolve!(scene, board) do |at|
      ms, warning = anchor_ms(scene, words, at)
      [ snap_ms(ms, rate), warning ]
    end
  rescue WalkthroughElement::TimingError => e
    raise ValidationError, e.message
  end

  # Scene-local ms of an anchor, clamped at 0 with a warning.
  def anchor_ms(scene, words, at)
    ms = PrototypeCapture.narration_start_ms(scene) + WalkthroughWords.at(words, at['word'], at['nth'] || 1) + at['offset_ms'].to_i
    return [ ms, nil ] unless ms.negative?

    [ 0, "(at #{at['word'].inspect}) resolves to #{ms} ms; clamped to 0" ]
  end

  # The ms of the frame nearest ms, rounded up so frame_at maps it back to
  # that same frame.
  def snap_ms(ms, fps) = ((ms * fps / 1000.0).round * 1000.0 / fps).ceil

  def interaction_lists(scene)
    list = scene['interactions']
    list.is_a?(Hash) ? list.map { |device, ops| [ "#{device} ", Array(ops) ] } : [ [ '', Array(list) ] ]
  end

  # Ordering after resolution, naming both ops.
  def order_errors(ops)
    ops.each_cons(2).with_index.filter_map do |(a, b), i|
      next unless a['t_ms'].is_a?(Integer) && b['t_ms'].is_a?(Integer) && b['t_ms'] < a['t_ms']

      "interaction #{i + 1} at #{b['t_ms']} ms is before interaction #{i} at #{a['t_ms']} ms; t_ms must be non-decreasing"
    end
  end

  def scene_words(board, scene, cache)
    path = WalkthroughCache.path(cache, :audio, audio_key(board, scene), 'alignment.json')
    raise ValidationError, "no narration alignment at #{path} to resolve at anchors (narrate the scene first)" unless File.file?(path)

    WalkthroughWords.from_alignment(JSON.parse(File.read(path)))
  end

  # A copy with every anchored op's resolved t_ms dropped, so the authored
  # board keeps exactly one of t_ms or at.
  def authored(board)
    copy = JSON.parse(JSON.generate(board))
    scenes(copy).each { |scene| unresolve!(scene) }
    copy
  end

  # A deep copy resolved against whatever alignments are cached; a scene
  # that cannot resolve keeps its anchors unresolved, so its frames key
  # cannot be computed and it reports stale until narrated.
  def resolved_copy(board, cache)
    copy = JSON.parse(JSON.generate(board))
    scenes(copy).each do |scene|
      next unless anchored?(scene)

      begin
        resolve_scene(copy, scene, cache)
      rescue WalkthroughWords::Missing, ValidationError
        unresolve!(scene)
      end
    end
    copy
  end

  # -- durations and timeline ----------------------------------------------

  # duration_ms = max(min_ms, narration_start_ms + measured_ms + pad_ms), per
  # scene id; a scene that taps to navigate is trimmed to its cut plus the
  # next scene's overlap (WalkthroughLive.duration_ms).
  def derive_durations(board)
    scenes(board).to_h { |s| [ s['id'], WalkthroughLive.duration_ms(board, s) ] }
  end

  # Scene start offsets in frames. Any transition but a cut overlaps the
  # previous scene by its ms; a cut starts at the previous scene's end.
  def timeline(board)
    fps = fps(board)
    durations = derive_durations(board)
    cursor = 0
    entries = scenes(board).each_with_index.map do |scene, i|
      frames = PrototypeCapture.frame_count(durations[scene['id']], fps)
      transition = WalkthroughTransition.resolve(board, scene, i)
      overlap = i.positive? && WalkthroughTransition.overlaps?(transition) ? PrototypeCapture.frame_at(transition['ms'].to_i, fps) : 0
      start = [ cursor - overlap, 0 ].max
      cursor = start + frames
      { 'id' => scene['id'], 'start_frame' => start, 'frames' => frames, 'duration_ms' => durations[scene['id']],
        'transition' => transition }
    end
    { 'fps' => fps, 'total_frames' => cursor, 'total_ms' => (cursor * 1000.0 / fps).round, 'scenes' => entries }
  end

  # -- keys ----------------------------------------------------------------

  def audio_key(board, scene)
    require_relative 'elevenlabs' # elevenlabs.rb requires this file; load it on first use
    voice = board['voice'] || {}
    ElevenLabs.audio_key(text: scene.dig('narration', 'text').to_s, voice_id: voice['voice_id'], model: voice['model'],
                         output_format: voice['output_format'], settings: voice['settings'] || {},
                         pronunciations: voice['pronunciations'])
  end

  def asset_keys(scene, root, final: false)
    Array(scene['images']).map do |img|
      refs = Array(img['refs']).map { |ref| File.join(root, ref) }
      PrototypeImagegen.asset_key(prompt: img['prompt'].to_s, size: img['size'] || DEFAULT_IMAGE_SIZE,
                                  quality: final ? PrototypeImagegen::QUALITY_FINAL : (img['quality'] || PrototypeImagegen::QUALITY_DRAFT), refs: refs,
                                  model: img['model'] || PrototypeImagegen::MODEL)
    end
  end

  # Recomputed deps per scene id. frames_key is nil when it cannot be
  # computed yet (a from_scene dependency not captured, or a missing screen).
  def recompute_keys(board, root, final: false)
    board = resolved_copy(board, File.join(root, '.cache')) if scenes(board).any? { |s| anchored?(s) }
    memo = {}
    scenes(board).to_h do |scene|
      frames = begin
        unresolved?(scene) ? nil : prepare_frames(board, scene, root, memo, final: final)[:key]
      rescue ArgumentError, PrototypeCapture::UnsupportedContentError, Errno::ENOENT, TypeError
        nil
      end
      keys = { 'frames_key' => frames, 'audio_key' => audio_key(board, scene), 'asset_keys' => asset_keys(scene, root, final: final) }
      keys.merge!(broll_keys(board, scene, root)) if broll?(scene)
      [ scene['id'], keys ]
    end
  end

  # The frames prep for a screen scene: live scenes key by URL, persona,
  # session parent, and steps; prototype scenes by their inlined screen.
  def prepare_frames(board, scene, root, memo = {}, final: false)
    return WalkthroughLive.prepare(board, scene, root, memo) if live?(scene)

    PrototypeCapture.prepare(board, scene, root, memo, final: final)
  end

  # An ai-broll scene's clip key (which includes the model) and its frames
  # key. Frames come from the cached clip when present, else from the
  # scene's fallback over the source still, so a failed generation is a
  # different (stable) key rather than a stale one.
  def broll_keys(board, scene, root)
    spec = broll_spec(scene)
    args = { source_image: File.join(root, spec['source_image'].to_s), prompt: spec['prompt'].to_s, seconds: spec['seconds'],
             model: spec['model'] }
    clip = BRoll.asset_key(**args)
    mode = BRoll.mode_for(File.join(root, '.cache'), spec['fallback'], **args)
    frames = PrototypeCapture.frame_count(PrototypeCapture.scene_duration(scene), fps(board))
    source_sha = PrototypeCapture.sha256_file(args[:source_image])
    source_sha = Digest::SHA256.hexdigest(source_sha + PrototypeCapture.sha256_file(File.join(root, spec['overlay']))) if spec['overlay']
    { 'frames_key' => BRoll.frames_key(mode: mode, source_sha: source_sha,
                                       viewport: board['viewport'] || PrototypeCapture::DEFAULT_VIEWPORT, fps: fps(board),
                                       frames: frames, clip_key: mode == 'generated' ? clip : nil),
      'broll_key' => clip }
  rescue Errno::ENOENT, TypeError
    { 'frames_key' => nil, 'broll_key' => nil }
  end

  # Scenes whose authored deps differ from the recomputed ones, with the
  # asset kinds needing regeneration: [{ 'id' =>, 'kinds' => [...] }].
  def stale(board, root, keys = recompute_keys(board, root))
    scenes(board).filter_map do |scene|
      authored = scene['deps'] || {}
      fresh = keys[scene['id']]
      kinds = KEY_KINDS.filter_map { |field, kind| kind if fresh.key?(field) && (fresh[field].nil? || authored[field] != fresh[field]) }
      kinds.empty? ? nil : { 'id' => scene['id'], 'kinds' => kinds }
    end
  end

  # Rewrites each scene's deps to the recomputed keys (validate --fix).
  def fix_keys(board, root, keys = recompute_keys(board, root))
    board['scenes'].each { |scene| scene['deps'] = keys[scene['id']] }
    board
  end

  # -- tokens.css hash ----------------------------------------------------

  # The canonical tokens.css for a walkthrough at `root`: walking up from
  # root, the first directory whose CHANGE.md-configured tokens path (default
  # design/tokens.css) or bare tokens.css exists. The walk stops at the repo
  # root (a directory holding .git or CHANGE.md). nil when none is found.
  #
  # A board naming a design target (spec 0.18.0) pins the target kit's
  # compiled dist/kit.css instead, so a theme change that reaches the kit
  # changes the hash; nil until the kit is built. A board with no target is
  # resolved exactly as before.
  def canonical_tokens(root, board = nil)
    target = board.is_a?(Hash) ? board['target'] : nil
    return kit_css(root, target) if target.is_a?(String) && !target.empty?

    dir = File.expand_path(root)
    loop do
      configured = begin
        DesignConfig.load(dir).default.tokens
      rescue StandardError
        DesignConfig::DEFAULT_TOKENS
      end
      found = [ configured, 'tokens.css' ].map { |rel| File.join(dir, rel) }.find { |f| File.file?(f) }
      return found if found
      return nil if %w[.git CHANGE.md].any? { |m| File.exist?(File.join(dir, m)) }

      parent = File.dirname(dir)
      return nil if parent == dir

      dir = parent
    end
  end

  # The target kit's dist/kit.css, from the nearest CHANGE.md above root.
  def kit_css(root, target)
    repo = repo_root(root) or return nil
    config = DesignConfig.load(repo).target(target)
    return nil unless config.target.kit?

    path = File.join(repo, config.target.kit, 'dist', 'kit.css')
    File.file?(path) ? path : nil
  end

  def repo_root(root)
    dir = File.expand_path(root)
    loop do
      return dir if File.file?(File.join(dir, 'CHANGE.md'))

      parent = File.dirname(dir)
      return nil if parent == dir

      dir = parent
    end
  end

  def tokens_sha256(path) = Digest::SHA256.file(path).hexdigest

  # tokens_css_sha256 is computed, never hand-written. Reports a missing or
  # stale hash against the canonical tokens.css; silent when none exists.
  def tokens_hash_errors(board, tokens_path)
    return [] unless tokens_path && File.file?(tokens_path)

    recorded = board['tokens_css_sha256']
    return [ "tokens_css_sha256 missing; run validate --fix to compute it from #{tokens_path}" ] if recorded.nil?
    return [] if recorded == tokens_sha256(tokens_path)

    [ "tokens_css_sha256 stale against #{tokens_path}; run validate --fix to recompute it" ]
  end

  # Writes tokens_css_sha256 from the canonical tokens.css (validate --fix).
  # Run before fix_keys so frames keys pick up the new hash.
  def fix_tokens_hash(board, tokens_path)
    board['tokens_css_sha256'] = tokens_sha256(tokens_path) if tokens_path && File.file?(tokens_path)
    board
  end

  # -- storyboard.md -------------------------------------------------------

  def render_md(board)
    durations = derive_durations(board)
    out = [ "<!-- #{MD_HEADER} -->", '', "# #{board['title']}", '' ]
    unless Array(board['hypotheses']).empty?
      out << '## Hypotheses' << ''
      board['hypotheses'].each { |h| out << "- #{h['id']} (#{h['dimension']}): #{h['text']}" }
      out << ''
    end
    scenes(board).each { |scene| out.concat(scene_md(scene, durations[scene['id']])) }
    "#{out.join("\n").rstrip}\n"
  end

  def broll_md(scene)
    spec = broll_spec(scene)
    [ "- B-roll: #{spec['source_image']}, #{spec['seconds']}s, #{spec['model']}, fallback #{spec['fallback']}",
      "- B-roll prompt: #{spec['prompt']}" ]
  end

  # What the scene films: its b-roll, its element beats, or its screen.
  def screen_md(scene)
    return broll_md(scene) if broll?(scene)
    return WalkthroughElement.md(scene) if WalkthroughElement.element?(scene)

    [ "- Screen: #{scene.dig('screen', 'html') || scene.dig('screen', 'url')}" ]
  end

  def scene_md(scene, duration)
    out = [ "## #{scene['order']}. #{scene['title']} (`#{scene['id']}`)", '' ]
    out << "- Duration: #{duration} ms"
    out.concat(screen_md(scene))
    out << "- Persona: #{scene['persona']}" if scene['persona']
    out << "- Session from: #{scene['session_from_scene']}" if scene['session_from_scene']
    out << "- User goal: #{scene['user_goal']}" if scene['user_goal']
    out << "- Action: #{scene['action']}" if scene['action']
    out << "- Emphasis: #{scene['emphasis']}" if scene['emphasis']
    out << "- Starts from: #{scene.dig('store', 'from_scene')}" if scene.dig('store', 'from_scene')
    out << "- Hypotheses: #{scene['hypotheses'].join(', ')}" unless Array(scene['hypotheses']).empty?
    out << "- Heuristics shown: #{scene['heuristics_shown'].join(', ')}" unless Array(scene['heuristics_shown']).empty?
    Array(scene['requirements']).each { |r| out << "- Requirement: #{r['source']}#{r['anchor']}" }
    Array(scene['assumptions']).each { |a| out << "- Assumption #{a['id']}: #{a['text']}" }
    out.concat(WalkthroughDiagram.md(scene)) if WalkthroughDiagram.diagram?(scene)
    out << '' << "> #{scene.dig('narration', 'text')}" if scene.dig('narration', 'text')
    out << ''
  end
end

if __FILE__ == $PROGRAM_NAME
  # Not yet a loaded feature when run as a script; mark it so elevenlabs.rb
  # (loaded for audio keys) does not load this file a second time.
  $LOADED_FEATURES << File.expand_path(__FILE__)
  usage = 'usage: walkthrough_storyboard.rb validate <json> [--fix] [--tokens PATH] | render-md <json> | stale <json>'
  cmd, path = ARGV
  abort(usage) unless cmd && path
  tokens_flag = ARGV.index('--tokens')

  board = WalkthroughStoryboard.load(path)
  root = File.dirname(File.expand_path(path))
  case cmd
  when 'validate'
    tokens = tokens_flag ? ARGV[tokens_flag + 1] : WalkthroughStoryboard.canonical_tokens(root, board)
    abort("--tokens #{tokens.inspect} is not a file") if tokens_flag && !(tokens && File.file?(tokens))
    fix = ARGV.include?('--fix')
    # Diagram screens are generated; --fix rewrites them before validating so drift is repaired, not reported.
    WalkthroughDiagram.write_screens(board, root) if fix
    errors = WalkthroughStoryboard.validate(board, root: root)
    errors += WalkthroughStoryboard.tokens_hash_errors(board, tokens) unless fix
    unless errors.empty?
      warn errors.join("\n")
      exit 1
    end
    WalkthroughStoryboard.warnings(board).each { |w| warn "warning: #{w}" }
    if fix
      WalkthroughStoryboard.fix_tokens_hash(board, tokens)
      WalkthroughStoryboard.fix_keys(board, root)
      File.write(path, "#{JSON.pretty_generate(board)}\n")
      puts 'valid; deps rewritten'
    else
      stale = WalkthroughStoryboard.stale(board, root)
      stale.each { |s| warn "stale #{s['id']}: #{s['kinds'].join(', ')}" }
      puts stale.empty? ? 'valid' : 'valid; stale keys reported (run with --fix to rewrite)'
    end
  when 'render-md'
    WalkthroughStoryboard.validate!(board, root: root)
    out = File.join(root, 'storyboard.md')
    File.write(out, WalkthroughStoryboard.render_md(board))
    puts out
  when 'stale'
    stale = WalkthroughStoryboard.stale(board, root)
    stale.each { |s| puts "#{s['id']}: #{s['kinds'].join(', ')}" }
    puts 'nothing stale' if stale.empty?
  else
    abort(usage)
  end
end
