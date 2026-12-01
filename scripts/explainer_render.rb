#!/usr/bin/env ruby
# frozen_string_literal: true

require 'base64'
require 'cgi'
require 'csv'
require 'digest'
require 'fileutils'
require 'json'
require 'optparse'
require_relative 'browserless_pdf'
require_relative 'chart_render'
require_relative 'explainer_check'
require_relative 'plan_visuals'

# Renders a checked explainer.json into one self-contained explainer.html (CSS
# inline, every SVG embedded, no external fetch) and, by default, a 16:9 PDF
# through the pinned browserless container. Each slide is a fixed 1280x720
# box; the page marks any slide whose content overflows its box, and the PDF
# step fails naming it. Claims carry footnote numbers; assumptions render in
# muted italics; the last slide lists every footnote with its trace.
class ExplainerRender
  HTML = 'explainer.html'
  PDF = 'explainer.pdf'
  INCOMPLETE = 5
  # Embedded SVG must not run code or reach outside its own document.
  UNSAFE_SVG = [
    [ /<script\b/i, 'a <script> element' ],
    [ /<foreignObject\b/i, 'a <foreignObject> element' ],
    [ /\son[a-z]+\s*=/i, 'an on* event attribute' ],
    [ /\s(?:xlink:)?href\s*=\s*["'](?!#)/i, 'an href that is not a same-document #id' ],
    [ /url\(\s*["']?(?!#)/i, 'a CSS url() that is not a same-document #id' ]
  ].freeze

  MANIFEST = 'manifest.json'
  CARDS = 'cards.csv'
  Error = Class.new(StandardError)
  Unknown = Class.new(Error)

  def initialize(explainer, sources, repo: nil)
    @explainer = explainer
    @sources = sources
    @root = ExplainerCheck.plan_root(sources)
    @stakeholder = explainer['audience'] == 'stakeholder'
    @roles = ChartPalette.roles(repo:)
    @notes = {}
  end

  def html
    slides = @explainer['slides'].map { |slide| slide_html(slide) }
    <<~HTML
      <!doctype html>
      <html lang="en">
      <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>#{esc(@explainer['title'])}</title>
      <style>
      #{css}#{selfcheck_css if quiz.any?}
      </style>
      </head>
      <body>
      #{slides.join("\n")}#{"\n#{selfcheck_html}" if quiz.any?}
      <script>
      #{ready_js}</script>#{"\n<script>\n#{selfcheck_js}</script>" if quiz.any?}
      </body>
      </html>
    HTML
  end

  # Writes explainer.html into dir and returns its path.
  def write_html(dir)
    path = File.join(dir, HTML)
    File.write(path, html)
    path
  end

  # Anki-style rows (front, back, source), one per quiz item.
  def cards_csv
    CSV.generate do |csv|
      csv << %w[front back source]
      quiz.each do |item|
        csv << [ item['q'], "#{item['answer'].to_s.chomp('.')}. #{item['explain']}", item['source'] ].map { |cell| csv_safe(cell) }
      end
    end
  end

  # OWASP CSV injection: a cell a spreadsheet would read as a formula gets a
  # leading single quote.
  def csv_safe(cell)
    text = cell.to_s
    text.match?(/\A[=+\-@\t\r]/) ? "'#{text}" : text
  end

  def quiz = Array(@explainer['quiz'])

  private

  # The interactive self-check after the slides: one question at a time, the
  # reader picks, sees right or wrong, the one-line explain and a link to the
  # slide that cites it. Hidden in print, so the PDF is the slides alone.
  def selfcheck_html
    items = quiz.each_with_index.map do |item, at|
      buttons = choices(item, at).map do |choice|
        %(<button type="button" class="choice" data-right="#{choice == item['answer']}">#{esc(choice)}</button>)
      end
      %(<li class="q" id="q#{at + 1}"#{' hidden' unless at.zero?}><p class="ask">#{at + 1} of #{quiz.size}. #{esc(item['q'])}</p>) +
        %(<div class="choices" role="group" aria-label="Answers">#{buttons.join}</div>) +
        %(<p class="verdict" aria-live="polite" data-answer="#{esc(item['answer'])}" data-explain="#{esc(item['explain'])}"></p>) +
        %(<p class="back" hidden><a href="##{esc(item['slide'])}">See the slide</a></p>) +
        %(<button type="button" class="next" hidden>#{at + 1 == quiz.size ? 'Show score' : 'Next question'}</button></li>)
    end
    %(<section class="selfcheck" aria-labelledby="selfcheck-h"><h2 id="selfcheck-h">Check yourself</h2>) +
      %(<ol class="quiz">#{items.join}</ol><p class="score" tabindex="-1" aria-live="polite" hidden></p></section>)
  end

  # The answer plus up to three other answers from the quiz, unless the item
  # lists its own choices; ordered by digest so the answer moves around.
  def choices(item, at)
    list = item['choices'] || ([ item['answer'] ] + quiz.map { |other| other['answer'] }.reject { |a| a == item['answer'] }.uniq.first(3))
    list.sort_by { |choice| Digest::SHA256.hexdigest("#{at}:#{choice}") }
  end

  def selfcheck_js
    <<~JS
      (function () {
        var right = 0, items = document.querySelectorAll(".selfcheck .q");
        items.forEach(function (item, at) {
          var verdict = item.querySelector(".verdict"), next = item.querySelector(".next");
          item.querySelectorAll(".choice").forEach(function (button) {
            button.addEventListener("click", function () {
              var ok = button.getAttribute("data-right") === "true";
              if (ok) right += 1;
              item.querySelectorAll(".choice").forEach(function (b) {
                b.disabled = true;
                if (b.getAttribute("data-right") === "true") b.classList.add("right");
              });
              if (!ok) button.classList.add("wrong");
              verdict.textContent = (ok ? "Right. " : "Not quite: the answer is " + verdict.getAttribute("data-answer") + ". ") +
                verdict.getAttribute("data-explain");
              item.querySelector(".back").hidden = false;
              next.hidden = false;
              next.focus();
            });
          });
          next.addEventListener("click", function () {
            item.hidden = true;
            var following = items[at + 1];
            if (following) { following.hidden = false; following.querySelector(".choice").focus(); return; }
            var score = document.querySelector(".selfcheck .score");
            score.textContent = right + " of " + items.length + " right.";
            score.hidden = false;
            score.focus();
          });
        });
      })();
    JS
  end

  def slide_html(slide)
    body = case slide['kind']
    when 'sources' then sources_html
    when 'title' then title_html(slide)
    else content_html(slide)
    end
    %(<section class="slide #{esc(slide['kind'])}" id="#{esc(slide['id'])}" data-slide="#{esc(slide['id'])}">#{body}</section>)
  end

  def title_html(slide)
    %(<div class="title-block"><h1>#{esc(slide['heading'])}#{marks(Array(slide['sources']))}</h1>#{claims_html(slide)}</div>)
  end

  def content_html(slide)
    visual = slide['visual'] ? %(<figure>#{svg_img(slide['visual'])}</figure>) : ''
    heading = %(<h2>#{esc(slide['heading'])}#{marks(Array(slide['sources']))}</h2>)
    %(#{heading}<div class="body#{' with-visual' unless visual.empty?}">#{claims_html(slide)}#{visual}</div>)
  end

  def claims_html(slide)
    claims = Array(slide['claims'])
    return '' if claims.empty?

    items = claims.map do |claim|
      %(<li class="#{esc(claim['kind'])}">#{esc(claim['text'])}#{marks(Array(claim['sources']))}</li>)
    end
    %(<ul class="claims">#{items.join}</ul>)
  end

  def marks(traces)
    return '' if traces.empty?

    numbers = traces.map { |trace| @notes[trace] ||= @notes.size + 1 }
    # Stakeholder slides hide code-level traces; the sources slide keeps them.
    numbers = traces.reject { |trace| trace.match?(ExplainerCheck::CODE_TRACE) }.map { |trace| @notes[trace] } if @stakeholder
    return '' if numbers.empty?

    %(<sup>#{numbers.join(',')}</sup>)
  end

  def sources_html
    rows = @notes.map do |trace, number|
      %(<li value="#{number}"><code>#{esc(trace)}</code>#{label(trace)}</li>)
    end
    heading = @explainer['slides'].last['heading']
    %(<h2>#{esc(heading)}</h2><ol class="notes">#{rows.join}</ol>)
  end

  def label(trace)
    slug = trace[ExplainerCheck::PLAN_TRACE, 1]
    title = Array(@sources['headings']).find { |h| h['slug'] == slug }&.fetch('title')
    title ? %( <span class="note-title">#{esc(title)}</span>) : ''
  end

  # The SVG bytes as-is, embedded as a data URI: no fetch, its own theme
  # media query still applies, and its ids and styles stay its own.
  def svg_img(visual)
    source = File.read(File.expand_path(visual, @root))
    UNSAFE_SVG.each { |pattern, what| raise Error, "#{visual}: refusing to embed #{what}" if source.match?(pattern) }
    alt = [ source[%r{<title\b[^>]*>(.*?)</title>}m, 1], source[%r{<desc\b[^>]*>(.*?)</desc>}m, 1] ].compact.join('. ')
    %(<img src="data:image/svg+xml;base64,#{Base64.strict_encode64(source)}" alt="#{esc(CGI.unescapeHTML(alt))}">)
  end

  def css
    <<~CSS
      :root { #{vars(@roles[:light])} }
      @media (prefers-color-scheme: dark) { :root { #{vars(@roles[:dark])} } }
      @page { size: #{BrowserlessPdf::SLIDE_16_9[:width]} #{BrowserlessPdf::SLIDE_16_9[:height]}; margin: 0; }
      * { box-sizing: border-box; }
      html, body { margin: 0; background: var(--rule); color: var(--ink); font: 24px/1.4 system-ui, -apple-system, "Segoe UI", sans-serif; }
      body { padding: 24px 0; }
      .slide { width: 1280px; height: 720px; margin: 0 auto 24px; padding: 56px 72px; background: var(--bg);
        overflow: hidden; overflow-wrap: anywhere; display: flex; flex-direction: column; page-break-after: always; break-after: page; }
      h1 { font-size: 56px; line-height: 1.15; margin: 0 0 24px; color: var(--ink); }
      h2 { font-size: 40px; line-height: 1.2; margin: 0 0 28px; color: var(--ink); border-bottom: 3px solid var(--accent); padding-bottom: 12px; }
      .title-block { margin: auto 0; }
      .title .claims { font-size: 28px; color: var(--muted); list-style: none; padding: 0; }
      .body { display: flex; gap: 40px; flex: 1; min-height: 0; }
      .body.with-visual .claims { flex: 0 0 34%; font-size: 22px; }
      .claims { margin: 0; padding-left: 1.1em; }
      .claims li { margin: 0 0 14px; }
      .claims li.assumption { color: var(--muted); font-style: italic; }
      sup { color: var(--accent); font-size: 0.6em; margin-left: 2px; }
      figure { flex: 1; margin: 0; min-width: 0; min-height: 0; display: flex; align-items: center; justify-content: center; }
      figure img { max-width: 100%; max-height: 100%; }
      .notes { font-size: 17px; line-height: 1.35; columns: 2; column-gap: 48px; margin: 0; padding-left: 2em; }
      .notes li { break-inside: avoid; margin: 0 0 6px; }
      .notes code { color: var(--link); }
      .note-title { color: var(--muted); }
      @media print {
        html, body { background: var(--bg); padding: 0; }
        .slide { margin: 0; }
      }
    CSS
  end

  # Only a deck with a quiz carries these, so a quiz-free deck is unchanged.
  def selfcheck_css
    <<~CSS
      .selfcheck { width: 1280px; max-width: 100%; margin: 0 auto 24px; padding: 40px 72px; background: var(--bg); }
      .quiz { list-style: none; margin: 0; padding: 0; }
      .ask { margin: 0 0 20px; }
      .choices { display: flex; flex-direction: column; gap: 12px; align-items: flex-start; }
      .choice, .next { font: inherit; color: var(--ink); background: var(--bg); border: 2px solid var(--muted);
        border-radius: 8px; padding: 10px 18px; cursor: pointer; text-align: left; }
      .choice:focus-visible, .next:focus-visible, .score:focus-visible { outline: 3px solid var(--accent); outline-offset: 2px; }
      .choice.right { border-color: var(--accent); font-weight: 600; }
      .choice.wrong { text-decoration: line-through; color: var(--muted); }
      .choice:disabled { cursor: default; }
      .verdict { margin: 20px 0; }
      .verdict a { color: var(--link); }
      .next { margin-top: 4px; }
      [hidden] { display: none !important; }
      @media print { .selfcheck { display: none; } }
    CSS
  end

  def vars(roles) = roles.map { |name, hex| "#{name}: #{hex};" }.join(' ')

  # Marks every slide whose content is taller or wider than its box, then
  # tells the PDF step the page is drawn.
  def ready_js
    <<~JS
      (function () {
        var over = [];
        document.querySelectorAll(".slide").forEach(function (slide) {
          var boxes = [slide].concat(Array.prototype.slice.call(slide.querySelectorAll("*")));
          var bad = boxes.some(function (el) {
            return el.scrollHeight > el.clientHeight + 1 && getComputedStyle(el).overflow !== "visible" ||
              el.scrollWidth > el.clientWidth + 1 && el !== slide && getComputedStyle(el).overflowX !== "visible";
          }) || slide.scrollHeight > slide.clientHeight + 1 || slide.scrollWidth > slide.clientWidth + 1;
          if (bad) over.push(slide.getAttribute("data-slide"));
        });
        if (over.length) document.body.setAttribute("data-cf-overflow", over.join(","));
        document.body.setAttribute("data-cf-ready", "");
      })();
    JS
  end

  def esc(text) = CGI.escapeHTML(text.to_s)

  public

  # Checks, builds a generation in a sibling <out>.next (explainer.json,
  # sources.json, explainer.html, cards.csv when asked, the PDF unless
  # html_only, manifest.json),
  # then swaps it in so a crash never leaves a half-written deck. Only the
  # deck inputs are carried over, so quiz.json and roast results taken against
  # the old deck are dropped. Returns the process exit code: 0 done, 1 check
  # findings, 5 HTML published but no PDF.
  def self.run(file, out:, repo: nil, html_only: false, cards: false, session: nil, io: $stdout)
    explainer, sources = ExplainerCheck.load(file)
    found = ExplainerCheck.findings(explainer, sources)
    unless found.empty?
      found.each { |line| io.puts line }
      io.puts 'refusing to render: explainer_check found problems'
      return 1
    end
    stage = stage_dir(out)
    carry_inputs(file, stage)
    renderer = new(explainer, sources, repo:)
    renderer.write_html(stage)
    if cards && renderer.quiz.any?
      File.write(File.join(stage, CARDS), renderer.cards_csv)
    elsif cards
      warn 'explainer_render: --cards skipped, the deck has no quiz'
    end
    pdf = html_only || render_pdf(stage, session, io)
    File.write(File.join(stage, MANIFEST), "#{JSON.pretty_generate(renderer.manifest(File.join(stage, 'explainer.json'), pdf: pdf == true))}\n")
    publish(stage, out)
    io.puts File.join(out, HTML)
    pdf == :failed ? INCOMPLETE : 0
  end

  def self.stage_dir(out)
    base = out.to_s.chomp('/')
    [ "#{base}.next", "#{base}.prev" ].each { |leftover| FileUtils.rm_rf(leftover) }
    FileUtils.mkdir_p("#{base}.next")
    "#{base}.next"
  end

  def self.carry_inputs(file, stage)
    FileUtils.cp(file, File.join(stage, 'explainer.json'))
    FileUtils.cp(File.join(File.dirname(file), ExplainerSources::FILE), File.join(stage, ExplainerSources::FILE))
  end

  # true when the PDF rendered, :failed (reported on io) when it did not.
  def self.render_pdf(stage, session, io)
    io.puts BrowserlessPdf.render(stage, html_name: HTML, out_name: PDF, session:,
                                         format: BrowserlessPdf::SLIDE_16_9, margin: BrowserlessPdf::ZERO_MARGIN)
    true
  rescue StandardError => e
    io.puts "incomplete: PDF not rendered (#{e.message[0, 200]})"
    :failed
  end

  def self.publish(stage, out)
    base = out.to_s.chomp('/')
    FileUtils.mkdir_p(File.dirname(base))
    File.rename(base, "#{base}.prev") if File.exist?(base)
    File.rename(stage, base)
    FileUtils.rm_rf("#{base}.prev")
  end

  # What this deck was drawn against: the plan digest sources.json recorded
  # (a PR source carries its head sha), the sha256 of each embedded SVG and of
  # explainer.json. `check` compares these with the live files.
  def manifest(explainer_file, pdf:)
    visuals = @explainer['slides'].filter_map { |slide| slide['visual'] }.uniq.to_h do |visual|
      [ visual, Digest::SHA256.file(File.expand_path(visual, @root)).hexdigest ]
    end
    source = @sources['source']
    { 'version' => 1, 'source' => source.slice('kind', 'plan_dir', 'repo', 'root', 'number', 'base', 'head'),
      'plan_sha256' => source['plan_digest'].to_s.delete_prefix('sha256:'),
      'explainer_sha256' => Digest::SHA256.file(explainer_file).hexdigest,
      'visuals' => visuals.transform_values { |sha| { 'svg_sha256' => sha } }, 'pdf' => pdf }.compact
  end

  # Why a rendered deck is out of date, as a list; empty means current. A PR
  # source asks gh for the head sha and raises Unknown when it cannot.
  def self.stale_reasons(dir, gh: PlanVisuals::Gh.new, repo: nil)
    path = File.join(dir, MANIFEST)
    raise Error, "no #{MANIFEST} in #{dir}" unless File.file?(path)

    manifest = JSON.parse(File.read(path))
    reasons = []
    reasons << 'explainer.json changed' unless digest(File.join(dir, 'explainer.json')) == manifest['explainer_sha256']
    source = manifest['source'].to_h
    reasons.concat(source_reasons(source, manifest, gh, repo))
    root = File.expand_path(source['plan_dir'].to_s.sub(/\A~(?=\/|\z)/, Dir.home))
    manifest.fetch('visuals', {}).each do |visual, entry|
      reasons << "#{visual} changed" unless digest(File.expand_path(visual, root)) == entry['svg_sha256']
    end
    reasons
  rescue JSON::ParserError => e
    raise Error, "bad #{MANIFEST}: #{e.message[0, 120]}"
  end

  def self.source_reasons(source, manifest, gh, repo)
    return pr_reasons(source, gh, repo) if source['kind'] == 'pr'
    return [] unless source['kind'] == 'plan'

    plan = File.expand_path(File.join(source['plan_dir'].to_s.sub(/\A~(?=\/|\z)/, Dir.home), 'plan.md'))
    digest = File.file?(plan) ? PlanVisuals.plan_digest(plan) : nil
    digest == manifest['plan_sha256'] ? [] : [ 'plan.md changed' ]
  end

  # The PR's own repo, recorded at render time, unless --repo overrides it,
  # so check asks the right repo whatever the cwd.
  def self.pr_reasons(source, gh, repo)
    repo ||= source['repo']
    args = [ 'gh', 'pr', 'view', source['number'].to_s, '--json', 'headRefOid', '-q', '.headRefOid' ]
    args += [ '--repo', repo ] if repo
    out, ok = gh.run(*args)
    raise Unknown, "cannot reach gh: #{out.to_s.strip[0, 120]}" unless ok

    out.strip == source['head'] ? [] : [ 'PR head moved' ]
  end

  def self.digest(path) = File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil

  # explainer_render.rb check DIR: 0 current, 1 stale (reasons printed),
  # 3 unknown (a PR head could not be read), 2 usage.
  def self.check_main(argv, gh: PlanVisuals::Gh.new, io: $stdout)
    repo = nil
    OptionParser.new { |o| o.on('--repo REPO') { |v| repo = v } }.parse!(argv)
    unless argv.size == 1 && File.directory?(argv.first)
      warn 'usage: explainer_render.rb check DIR [--repo OWNER/NAME]'
      return 2
    end
    reasons = stale_reasons(argv.first, gh:, repo:)
    reasons.each { |reason| io.puts "stale: #{reason}" }
    io.puts 'current' if reasons.empty?
    reasons.empty? ? 0 : 1
  rescue Unknown => e
    io.puts "unknown: #{e.message}"
    3
  rescue Error, OptionParser::ParseError => e
    warn e.message
    2
  end

  def self.main(argv)
    return check_main(argv.drop(1)) if argv.first == 'check'

    opts = {}
    OptionParser.new do |o|
      o.on('--out DIR') { |v| opts[:out] = v }
      o.on('--repo DIR') { |v| opts[:repo] = v }
      o.on('--html-only') { opts[:html_only] = true }
      o.on('--pdf', 'the default, stated explicitly') { opts[:pdf] = true }
      o.on('--cards') { opts[:cards] = true }
    end.parse!(argv)
    unless argv.size == 1 && File.file?(argv.first) && !(opts[:pdf] && opts[:html_only])
      warn 'usage: explainer_render.rb explainer.json [--out DIR] [--repo DIR] [--pdf | --html-only] [--cards]'
      return 2
    end
    run(argv.first, out: opts[:out] || File.dirname(File.expand_path(argv.first)), repo: opts[:repo], html_only: opts[:html_only],
                    cards: opts[:cards])
  rescue Error, ExplainerSources::Error, OptionParser::ParseError => e
    warn e.message
    2
  end
end

exit ExplainerRender.main(ARGV) if $PROGRAM_NAME == __FILE__
