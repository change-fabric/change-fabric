# frozen_string_literal: true

require 'fileutils'
require 'json'
require_relative 'resource_gate'
require_relative 'walkthrough_cache'
require_relative 'walkthrough_deliverables'

# The render split for the AWS render box (plan phase 3). One render can run in
# three pieces: --generate-only (local: every paid step, then
# .cache/remote-inputs.json), --remote-task (keyless capture and assembly, on
# the task: never a paid call, never a live session, no storyboard, manifest or
# ux-lint writeback) and --roast-only (local: the roast over the delivered
# mp4). Mixed into WalkthroughRender::Run; every method here reads the Run's
# state, so the two files read as one class.
module WalkthroughRenderSplit
  # Exit codes the CLI maps these to.
  REFUSED_EXIT = 2
  BELOW_FLOOR_EXIT = 3
  PAID_MISS_EXIT = 4
  INPUTS_FILE = 'remote-inputs.json'
  GATE_OP = 'walkthrough_render'

  # A refusal before any work (exit 2): an uncached live scene on the task, a
  # frames key that cannot be computed, no delivered mp4 to roast.
  class Refused < StandardError; end

  # A provider call that would spend, reached on the task (exit 4).
  class PaidMissOnTask < StandardError; end

  # The machine is under the op's floor (exit 3); the message names --remote.
  class BelowResourceFloor < StandardError; end

  def self.exit_code_for(error)
    case error
    when Refused then REFUSED_EXIT
    when BelowResourceFloor then BELOW_FLOOR_EXIT
    when PaidMissOnTask then PAID_MISS_EXIT
    end
  end

  # The CLI's gate: the repo's resource gate over walkthrough_render:1, with
  # the safe reclaim a stalled disk gets first.
  def self.default_gate(root)
    lambda do
      ResourceGate.build_gate(File.realpath(root), { session: ENV.fetch('CF_SESSION_ID', nil) }, ENV)
                  .check(batches: [ [ { op: GATE_OP, count: 1 } ] ], reclaim_safe: true)
    end
  end

  # Replaces every provider that costs money or opens a live session, so a
  # task that reaches one stops before any network call. Wins over injected
  # providers: the task has no key and no live app.
  def self.task_providers
    paid = %i[tts music image broll roast].to_h do |name|
      [ name, ->(*, **) { raise PaidMissOnTask, "#{name} would be a paid call on the render task; the local machine pays (rerun --generate-only)" } ]
    end
    live = %i[live_login live_capture live_browser].to_h do |name|
      [ name, ->(*, **) { raise Refused, "#{name}: the render task never opens a live session" } ]
    end
    paid.merge(live)
  end

  private

  # -- gate -----------------------------------------------------------------

  def resource_gate!
    return unless @resource_gate

    result = @resource_gate.call
    return if result.exit_code.zero?

    detail = Array(result.json[:notes]).join('; ')
    detail = result.json[:error].to_s if detail.empty?
    raise BelowResourceFloor, "below resource floor (#{detail}); rerun with --remote to render on the AWS render box"
  end

  # -- remote-task ------------------------------------------------------------

  # Before any step: every live scene must already have its frames, since the
  # task opens no live session.
  def refuse_uncached_live!
    memo = {}
    missing = scenes.select { |s| live?(s) }.reject do |scene|
      captured?(scene, prep(scene, memo))
    rescue ArgumentError
      false
    end
    return if missing.empty?

    raise Refused, "live scene(s) #{missing.map { |s| s['id'] }.join(', ')} have no committed frames; film them locally " \
                   '(the render task never opens a live session) and list them in remote-inputs.json'
  end

  # The spend gate on the task: any estimate above zero is a paid cache miss.
  def task_spend_gate!
    return unless @estimated_usd.to_f.positive?

    raise PaidMissOnTask, "the task has #{money(@estimated_usd)} of paid work uncached (narration, music, images or b-roll); " \
                          'run --generate-only locally and send the cache up'
  end

  # -- generate-only ------------------------------------------------------------

  # Finishes a --generate-only run: keys, manifest, music, the local writeback,
  # and remote-inputs.json. Capture and assembly are the task's.
  def finish_generate_only
    keys = WalkthroughStoryboard.recompute_keys(@board, @root, final: @final)
    refuse_uncomputable_frames!(keys)
    WalkthroughStoryboard.fix_keys(@board, @root, keys) unless @final
    manifest = WalkthroughManifest.build(@board, @root, keys: keys)
    generate_music(manifest.dig('timeline', 'total_ms'))
    File.write(@board_path, "#{JSON.pretty_generate(authored_board)}\n")
    WalkthroughManifest.write(manifest, @root)
    path = write_remote_inputs(keys, manifest)
    say("remote inputs #{relative(path)}")
    { manifest: manifest, remote_inputs: path }
  end

  def refuse_uncomputable_frames!(keys)
    bad = scenes.reject { |s| live?(s) }.select { |s| keys.dig(s['id'], 'frames_key').nil? }.map { |s| s['id'] }
    return if bad.empty?

    raise Refused, "scene(s) #{bad.join(', ')} have no frames key before capture (a from_scene dependency or a missing screen); " \
                   '--generate-only cannot describe them for the render task'
  end

  def write_remote_inputs(keys, manifest)
    body = remote_inputs(keys, manifest.dig('timeline', 'total_ms'))
    path = File.join(@cache, INPUTS_FILE)
    FileUtils.mkdir_p(@cache)
    tmp = "#{path}.tmp-#{Process.pid}-#{rand(1 << 32)}"
    File.write(tmp, "#{JSON.pretty_generate(body)}\n")
    File.rename(tmp, path)
    path
  end

  def remote_inputs(keys, total_ms)
    { 'slug' => slug,
      'scenes' => scenes.map do |s|
        { 'id' => s['id'], 'kind' => scene_kind(s), 'frames_key' => keys.dig(s['id'], 'frames_key'), 'live_cached' => live?(s) && live_cached?(s) }
      end,
      'sources' => remote_sources,
      'cache' => remote_cache(keys, total_ms),
      'live_frames' => scenes.select { |s| live?(s) && live_cached?(s) }.map do |s|
        key = prep(s, {})[:key]
        { 'scene' => s['id'], 'frames_key' => key, 'path' => relative(File.join(@cache, 'frames', key)) }
      end }
  end

  def scene_kind(scene)
    return 'broll' if broll?(scene)

    live?(scene) ? 'live' : 'screen'
  end

  def live_cached?(scene)
    captured?(scene, prep(scene, {}))
  rescue ArgumentError
    false
  end

  # Files the storyboard names that the render reads from the walkthrough dir.
  def remote_sources
    named = scenes.flat_map do |s|
      [ s.dig('screen', 'html'), s.dig('store', 'seed'), s.dig('sfx', 'file'), s.dig('broll', 'source_image'), s.dig('broll', 'overlay'),
        *Array(s['images']).flat_map { |img| Array(img['refs']) } ]
    end
    (%w[storyboard.json manifest.json screens/mock-store.js] + named).compact.uniq
                                                                      .select { |rel| File.file?(File.join(@root, rel)) }.sort
  end

  # Paid-step outputs the task reads from the cache: audio with its alignment,
  # generated images, the music bed, b-roll clips and their frames.
  def remote_cache(keys, total_ms)
    entries = scenes.flat_map { |s| scene_cache_entries(s, keys) }
    entries << cache_entry('music', ElevenLabs.music_key(music_block, music_ms(total_ms)), 'mp3') if @board['music']
    entries.compact.uniq.sort_by { |e| [ e['category'], e['key'], e['path'] ] }
  end

  def scene_cache_entries(scene, keys)
    out = []
    key = WalkthroughStoryboard.audio_key(@board, scene) if narrated?(scene)
    out += [ cache_entry('audio', key, 'mp3'), cache_entry('audio', key, 'alignment.json') ] if key
    image_requests(scene).each do |req|
      out << cache_entry('images', PrototypeImagegen.asset_key(**req.slice(:prompt, :size, :quality, :refs, :model)), 'png')
    end
    out.concat(broll_cache_entries(scene, keys)) if broll?(scene)
    out
  end

  def broll_cache_entries(scene, keys)
    clip = BRoll.asset_key(**broll_args(scene))
    frames = keys.dig(scene['id'], 'frames_key')
    [ cache_entry('broll', clip, 'mp4'), frames && frames_dir_entry(frames) ]
  end

  def frames_dir_entry(key)
    path = File.join(@cache, 'frames', key)
    return nil unless File.file?(File.join(path, 'cursor.json'))

    { 'category' => 'frames', 'key' => key, 'path' => relative(path) }
  end

  def cache_entry(category, key, ext)
    path = WalkthroughCache.path(@cache, category, key, ext)
    File.file?(path) ? { 'category' => category.to_s, 'key' => key, 'path' => relative(path) } : nil
  end

  # -- roast-only -----------------------------------------------------------------

  # One roast round over the newest delivered mp4 (or the final), as the
  # local render would run it after delivery. Reads the manifest the
  # generate-only step wrote; touches no frames and no provider but the critic.
  def roast_only_call
    WalkthroughStoryboard.validate!(@board, root: @root)
    raise Refused, '--roast-only with --no-roast has nothing to do' unless @gates[:roast]

    mp4 = delivered_mp4
    manifest = delivered_manifest
    keys = manifest['scenes'].to_h { |e| [ e['id'], e.slice('frames_key', 'audio_key', 'asset_keys', 'broll_key') ] }
    @content_key = content_key(keys)
    rescope_roast!(keys) unless @final
    draft_roast(manifest, mp4, [])
    { manifest: manifest, mp4: mp4 }
  end

  def delivered_mp4
    mp4 = @final ? File.join(@root, "#{slug}-final.mp4") : WalkthroughDeliverables.newest_draft(@root)
    return mp4 if mp4 && File.file?(mp4)

    raise Refused, "no delivered #{@final ? "#{slug}-final.mp4" : "#{slug}-draft-NN.mp4"} in #{@root} to roast; pull the render task's output first"
  end

  def delivered_manifest
    JSON.parse(File.read(File.join(@root, 'manifest.json')))
  rescue Errno::ENOENT, JSON::ParserError
    raise Refused, "manifest.json in #{@root} is missing or unreadable; run --generate-only first"
  end
end
