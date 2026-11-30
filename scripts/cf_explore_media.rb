#!/usr/bin/env ruby
# frozen_string_literal: true

require 'base64'
require 'cgi'
require 'fileutils'
require 'json'
require 'open3'
require 'securerandom'
require 'timeout'
require_relative 'change_docker'

# The heavy half of the exploratory bundle: session.webm and handoff.pdf. Both
# run in pinned containers that are separate from the session's own browser, so
# a crashed session page cannot block the write-up:
#
#   video: the screencast frames the daemon saved, encoded to VP9 by the pinned
#          ffmpeg image (no network, the session dir mounted).
#   pdf:   an HTML render of handoff.md with the screenshots inline, printed by
#          a fresh browserless container through Page.printToPDF (page.pdf()).
#          The page is data only; every request that is not data: or about: is
#          aborted, so the renderer touches no network and no host file.
#
# Each returns a path or nil and a note saying why not; neither ever raises into
# the bundle writer, so a failed encode still leaves the markdown and screenshots.
module CfExploreMedia
  FRAME_MIN_S = 0.05
  FRAME_MAX_S = 3.0
  LAST_FRAME_S = 1.5
  SHOT_S = 1.5
  VIDEO_TIMEOUT_S = 240
  PDF_IMAGE_CAP = 30
  PDF_IMAGE_BYTES = 8 * 1024 * 1024
  PDF_BASE64_CHUNK = 0x8000
  CSS = <<~CSS
    body { font: 11pt/1.45 -apple-system, "Segoe UI", Helvetica, Arial, sans-serif; color: #1a1a1a; }
    h1 { font-size: 20pt; margin: 0 0 8pt; } h2 { font-size: 14pt; margin: 18pt 0 6pt; border-bottom: 1px solid #ccc; padding-bottom: 2pt; }
    h3 { font-size: 12pt; margin: 12pt 0 4pt; } code { font: 10pt Menlo, Consolas, monospace; background: #f1f1f1; padding: 0 2pt; }
    table { border-collapse: collapse; width: 100%; margin: 6pt 0; font-size: 9.5pt; } th, td { border: 1px solid #bbb; padding: 3pt 5pt; text-align: left; vertical-align: top; }
    th { background: #efefef; } ul, ol { margin: 4pt 0 4pt 18pt; padding: 0; } figure { margin: 8pt 0; page-break-inside: avoid; }
    figure img { max-width: 100%; border: 1px solid #ccc; } figcaption { font-size: 9pt; color: #555; }
  CSS

  module_function

  # ---- video ---------------------------------------------------------------

  # [[relative path, seconds on screen], ...] for the encoder: the screencast
  # frames when there are any, else the per-observe screenshots.
  def timeline(frames, shots)
    return shots.map { |path| [ path, SHOT_S ] } if frames.empty?

    frames.each_with_index.map do |row, i|
      following = frames[i + 1]
      gap = following ? (following['t'].to_f - row['t'].to_f) / 1000.0 : LAST_FRAME_S
      [ row['file'], gap.clamp(FRAME_MIN_S, FRAME_MAX_S) ]
    end
  end

  def concat_list(entries)
    lines = [ 'ffconcat version 1.0' ]
    entries.each do |file, seconds|
      lines << "file '#{file.gsub("'", "'\\\\''")}'" << format('duration %.3f', seconds)
    end
    lines << "file '#{entries.last.first.gsub("'", "'\\\\''")}'"
    "#{lines.join("\n")}\n"
  end

  def ffmpeg_args(list, out)
    [ '-hide_banner', '-nostdin', '-y', '-f', 'concat', '-safe', '0', '-i', list,
      '-vf', 'scale=1280:800:force_original_aspect_ratio=decrease,pad=1280:800:(ow-iw)/2:(oh-ih)/2,format=yuv420p',
      '-c:v', 'libvpx-vp9', '-b:v', '0', '-crf', '40', '-deadline', 'realtime', '-cpu-used', '8', '-an',
      '-fps_mode', 'vfr', out ]
  end

  # Returns [path or nil, note or nil]. `runner` takes an argv and returns
  # [output, status]; tests swap it so the argv is checked without Docker.
  def video(dir, frames:, shots:, runner: nil)
    FileUtils.rm_f(File.join(dir, 'session.webm')) # a failed rebuild must not leave a stale video
    entries = timeline(frames, shots)
    return [ nil, 'No video: the session captured no frames or screenshots.' ] if entries.empty?

    list = File.join(dir, '.video.ffconcat')
    tmp = File.join(dir, '.session-tmp.webm')
    File.write(list, concat_list(entries), perm: 0o600)
    argv = ChangeDocker.run_command(network: 'none', image: ChangeDocker::FFMPEG_IMAGE, args: ffmpeg_args('.video.ffconcat', '.session-tmp.webm'),
                                    mounts: { File.expand_path(dir) => '/work' }, workdir: '/work', user: :host,
                                    name: "cf-qa-explore-ffmpeg-#{SecureRandom.hex(4)}")
    output, status = (runner || method(:run_docker)).call(argv)
    return [ nil, "No video: the encoder failed (#{output.to_s.lines.last.to_s.strip[0, 160]})." ] unless status.success? && File.size?(tmp)

    final = File.join(dir, 'session.webm')
    File.rename(tmp, final)
    File.chmod(0o600, final)
    [ final, nil ]
  rescue StandardError => e
    [ nil, "No video: #{e.message[0, 160]}." ]
  ensure
    FileUtils.rm_f([ list, tmp ].compact)
  end

  def run_docker(argv)
    # Open3.capture2e waits for its child while unwinding a Timeout, so the
    # child is run by hand and killed and reaped when the deadline passes.
    Open3.popen2e(*argv, pgroup: true) do |stdin, out, wait|
      stdin.close
      reader = Thread.new { out.read }
      unless wait.join(VIDEO_TIMEOUT_S)
        begin
          Process.kill('KILL', -wait.pid)
        rescue SystemCallError
          nil
        end
        wait.join
        reader.kill
        raise Timeout::Error, "encoder exceeded #{VIDEO_TIMEOUT_S}s"
      end
      [ reader.value, wait.value ]
    end
  end

  # ---- pdf -----------------------------------------------------------------

  def inline(text) = CGI.escapeHTML(text.to_s).gsub(/`([^`]+)`/, '<code>\1</code>')

  def split_row(line) = line.strip.delete_prefix('|').delete_suffix('|').split(/(?<!\\)\|/).map { |cell| cell.strip.gsub('\\|', '|') }

  # The subset of Markdown handoff.md uses: headings, bullets, numbered items,
  # pipe tables, code spans and paragraphs. Everything is escaped first.
  def html_body(markdown)
    out = []
    lines = markdown.lines.map(&:chomp)
    i = 0
    while i < lines.size
      line = lines[i]
      case line
      when /\A(\#{1,3}) (.*)/ then out << "<h#{Regexp.last_match(1).size}>#{inline(Regexp.last_match(2))}</h#{Regexp.last_match(1).size}>"
      when /\A\| / then i = table(lines, i, out)
      when /\A- / then i = list(lines, i, out, 'ul', /\A- (.*)/)
      when /\A\d+\. / then i = list(lines, i, out, 'ol', /\A\d+\. (.*)/)
      when /\S/ then out << "<p>#{inline(line)}</p>"
      end
      i += 1
    end
    out.join("\n")
  end

  def list(lines, from, out, tag, pattern)
    items = []
    i = from
    while i < lines.size && (m = pattern.match(lines[i]))
      items << "<li>#{inline(m[1])}</li>"
      i += 1
    end
    out << "<#{tag}>#{items.join}</#{tag}>"
    i - 1
  end

  def table(lines, from, out)
    rows = []
    i = from
    while i < lines.size && lines[i].start_with?('|')
      rows << split_row(lines[i]) unless lines[i].match?(/\A\|[\s|:-]+\|\z/)
      i += 1
    end
    head, *body = rows
    out << '<table><thead><tr>' + head.map { |cell| "<th>#{inline(cell)}</th>" }.join + '</tr></thead><tbody>' +
           body.map { |row| '<tr>' + row.map { |cell| "<td>#{inline(cell)}</td>" }.join + '</tr>' }.join + '</tbody></table>'
    i - 1
  end

  # A self-contained HTML document: the markdown, then each screenshot inline as
  # a data URI (capped), so the renderer needs no file or network access.
  def html(dir, markdown, shots)
    figures = []
    budget = PDF_IMAGE_BYTES
    shots.first(PDF_IMAGE_CAP).each do |relative|
      bytes = File.binread(File.join(dir, relative))
      break if bytes.bytesize > budget

      budget -= bytes.bytesize
      figures << "<figure><img alt=\"#{CGI.escapeHTML(relative)}\" src=\"data:image/png;base64,#{Base64.strict_encode64(bytes)}\"><figcaption>#{CGI.escapeHTML(relative)}</figcaption></figure>"
    end
    omitted = shots.size - figures.size
    extra = omitted.positive? ? "<p>#{omitted} more screenshots are in the session directory and were not inlined.</p>" : ''
    gallery = figures.empty? ? '' : "<h2>Screenshots</h2>#{figures.join}#{extra}"
    "<!doctype html><html><head><meta charset=\"utf-8\"><title>Exploratory QA handoff</title><style>#{CSS}</style></head><body>#{html_body(markdown)}#{gallery}</body></html>"
  end

  # The module browserless runs. The page is not closed here: browserless owns
  # it for one call. Bytes go back as base64 through btoa, since the sandbox has
  # no Buffer.
  def pdf_module(document)
    <<~JS
      export default async function ({ page }) {
        await page.setRequestInterception(true);
        page.on("request", (req) => {
          const url = req.url();
          if (url.startsWith("data:") || url.startsWith("about:")) req.continue(); else req.abort();
        });
        await page.setContent(#{JSON.generate(document)}, { waitUntil: "load", timeout: 60000 });
        const pdf = await page.pdf({ format: "A4", printBackground: true, margin: { top: "14mm", right: "12mm", bottom: "14mm", left: "12mm" } });
        const bytes = new Uint8Array(pdf);
        let binary = "";
        for (let offset = 0; offset < bytes.length; offset += #{PDF_BASE64_CHUNK}) {
          binary += String.fromCharCode.apply(null, bytes.subarray(offset, offset + #{PDF_BASE64_CHUNK}));
        }
        return { data: btoa(binary), type: "application/json" };
      }
    JS
  end

  # Returns [path or nil, note or nil]. `renderer` takes the module source and
  # returns base64; tests swap it.
  def pdf(dir, markdown, shots, renderer: nil)
    FileUtils.rm_f(File.join(dir, 'handoff.pdf')) # a failed rebuild must not leave a stale PDF
    source = pdf_module(html(dir, markdown, shots))
    encoded = (renderer || method(:render_in_browserless)).call(source)
    return [ nil, 'No PDF: the renderer returned nothing.' ] if encoded.to_s.empty?

    path = File.join(dir, 'handoff.pdf')
    tmp = "#{path}.tmp#{Process.pid}"
    File.binwrite(tmp, Base64.decode64(encoded))
    File.chmod(0o600, tmp)
    File.rename(tmp, path)
    [ path, nil ]
  rescue StandardError => e
    [ nil, "No PDF: #{e.message[0, 160]}." ]
  end

  def render_in_browserless(source)
    ChangeDocker.with_browserless(network: nil) { |session| session.run_function(source) }
  end
end
