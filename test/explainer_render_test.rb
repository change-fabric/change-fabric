# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "base64"
require_relative "../scripts/explainer_render"

# The deck page: one self-contained HTML file with footnoted claims, muted
# italic assumptions, embedded SVGs, palette variables and no external fetch,
# printed to a 16:9 PDF through the session seam.
class ExplainerRenderTest < Minitest::Test
  FIXTURES = File.expand_path("fixtures/explainer", __dir__)
  PLAN = File.join(FIXTURES, "plan")

  FakeSession = Struct.new(:result, :code) do
    def run_function(source)
      self.code = source
      result
    end
  end

  def deck = JSON.parse(File.read(File.join(FIXTURES, "explainer.json")))

  def sources = @sources ||= ExplainerSources.for_plan(PLAN)

  def html = @html ||= ExplainerRender.new(deck, sources).html

  def with_run_dir(explainer = deck)
    Dir.mktmpdir do |dir|
      ExplainerSources.write(sources, dir)
      file = File.join(dir, "explainer.json")
      File.write(file, JSON.generate(explainer))
      yield dir, file
    end
  end

  def test_stakeholder_audience_hides_code_traces_on_slides_but_not_on_the_sources_slide
    trace = "scripts/x.rb:3@#{"b" * 40}"
    sources = { "source" => { "kind" => "pr", "base" => "c" * 40, "head" => "b" * 40 }, "headings" => [], "files" => [] }
    claims = ->(kind) { [ { "text" => "A change.", "kind" => kind, "sources" => [ trace ] } ] }
    explainer = ->(audience) { { "audience" => audience, "title" => "T", "slides" => [ { "id" => "s1", "kind" => "claims", "heading" => "H", "claims" => claims.("fact") }, { "id" => "s2", "kind" => "sources", "heading" => "Sources" } ] } }
    technical = ExplainerRender.new(explainer.("technical"), sources).html
    stakeholder = ExplainerRender.new(explainer.("stakeholder"), sources).html
    assert_includes technical, "<sup>1</sup>"
    refute_includes stakeholder, "<sup>"
    assert_includes stakeholder, "<code>#{trace}</code>"
  end

  def test_one_section_per_slide
    assert_equal 6, html.scan('<section class="slide').size
  end

  def test_claims_carry_footnotes_and_the_sources_slide_lists_them
    assert_includes html, "<sup>1</sup>"
    sources_slide = html[/<section class="slide sources".*?<\/section>/m]
    assert_includes sources_slide, "<code>plan.md#context:L13</code>"
    assert_includes sources_slide, '<span class="note-title">Context</span>'
  end

  def test_assumptions_are_muted_italics
    assert_includes html, '<li class="assumption">Most reads should become cache hits.'
    assert_match(/\.claims li\.assumption \{ color: var\(--muted\); font-style: italic; \}/, html)
  end

  def test_svg_is_embedded_not_fetched
    svg = File.read(File.join(PLAN, "diagrams/flow.svg"))
    assert_includes html, "data:image/svg+xml;base64,#{Base64.strict_encode64(svg)}"
    assert_includes html, 'alt="Read-through cache flow. A catalog read checks'
    refute_match(%r{(?:src|href)="(?!data:)}, html)
    refute_match(%r{https?://}, html.gsub(/data:image\/svg\+xml;base64,[A-Za-z0-9+\/=]+/, ""))
  end

  def test_palette_variables_for_both_themes
    assert_match(/:root \{ --bg: #\h{6};.*--accent: #\h{6};/, html)
    assert_match(/@media \(prefers-color-scheme: dark\) \{ :root \{ --bg:/, html)
  end

  def test_slides_are_fixed_16_by_9_boxes
    assert_includes html, "width: 1280px; height: 720px;"
    assert_includes html, "@page { size: 13.333in 7.5in; margin: 0; }"
    assert_includes html, 'setAttribute("data-cf-ready"'
  end

  def test_refuses_an_svg_that_could_run_or_fetch
    [
      "<script>alert(1)</script>",
      "<foreignObject></foreignObject>",
      '<rect onload="x()"/>',
      '<image href="https://example.org/a.png"/>',
      "<style>rect { fill: url(https://example.org/a) }</style>"
    ].each do |bad|
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, "diagrams"))
        File.write(File.join(root, "diagrams/flow.svg"), "<svg>#{bad}</svg>")
        render = ExplainerRender.new(deck, sources.merge("source" => sources["source"].merge("plan_dir" => root)))
        assert_raises(ExplainerRender::Error, bad) { render.html }
      end
    end
  end

  def test_run_writes_html_and_a_16_by_9_pdf
    with_run_dir do |dir, file|
      session = FakeSession.new({ "pdf" => Base64.strict_encode64("%PDF"), "images" => { "total" => 1, "broken" => 0 } })
      out = StringIO.new
      assert_equal 0, ExplainerRender.run(file, out: dir, session:, io: out)
      assert File.exist?(File.join(dir, "explainer.html"))
      assert_equal "%PDF", File.binread(File.join(dir, "explainer.pdf"))
      assert_includes session.code, 'width: "13.333in", height: "7.5in"'
      assert_includes session.code, '"file:///cf-run/explainer.html"'
    end
  end

  def test_an_overflowing_slide_keeps_the_html_and_exits_incomplete
    with_run_dir do |dir, file|
      session = FakeSession.new({ "pdf" => Base64.strict_encode64("%PDF"), "images" => { "total" => 0, "broken" => 0 }, "overflow" => "s3" })
      out = StringIO.new
      assert_equal ExplainerRender::INCOMPLETE, ExplainerRender.run(file, out: dir, session:, io: out)
      assert_includes out.string, "incomplete: PDF not rendered"
      assert_includes out.string, "s3"
      assert File.exist?(File.join(dir, "explainer.html"))
      refute File.exist?(File.join(dir, "explainer.pdf"))
    end
  end

  def test_refuses_a_deck_that_fails_the_check
    bad = deck
    bad["slides"][1]["claims"][0]["sources"] = [ "plan.md#nowhere:L1" ]
    with_run_dir(bad) do |dir, file|
      out = StringIO.new
      assert_equal 1, ExplainerRender.run(file, out: dir, html_only: true, io: out)
      assert_includes out.string, "refusing to render"
      refute File.exist?(File.join(dir, "explainer.html"))
    end
  end

  def test_html_only_skips_the_pdf
    with_run_dir do |dir, file|
      assert_equal 0, ExplainerRender.run(file, out: dir, html_only: true, io: StringIO.new)
      refute File.exist?(File.join(dir, "explainer.pdf"))
    end
  end

  GoodGh = Struct.new(:head) do
    def run(*) = [ "#{head}\n", true ]
  end

  DownGh = Class.new do
    def run(*) = [ "network down", false ]
  end

  def render_fixture(dir, file)
    session = FakeSession.new({ "pdf" => Base64.strict_encode64("%PDF"), "images" => { "total" => 1, "broken" => 0 } })
    assert_equal 0, ExplainerRender.run(file, out: dir, session:, io: StringIO.new)
  end

  def with_plan_copy
    Dir.mktmpdir do |root|
      FileUtils.cp_r(File.join(PLAN, "."), root)
      src = ExplainerSources.for_plan(root)
      out = File.join(root, "explainer")
      ExplainerSources.write(src, out)
      File.write(File.join(out, "explainer.json"), JSON.generate(deck))
      yield root, out
    end
  end

  def test_render_writes_a_manifest_in_the_build_manifest_shape
    with_plan_copy do |root, out|
      render_fixture(out, File.join(out, "explainer.json"))
      manifest = JSON.parse(File.read(File.join(out, "manifest.json")))
      assert_equal PlanVisuals.plan_digest(File.join(root, "plan.md")), manifest["plan_sha256"]
      assert_equal Digest::SHA256.file(File.join(root, "diagrams/flow.svg")).hexdigest, manifest.dig("visuals", "diagrams/flow.svg", "svg_sha256")
      assert_equal Digest::SHA256.file(File.join(out, "explainer.json")).hexdigest, manifest["explainer_sha256"]
      assert_equal true, manifest["pdf"]
      refute File.exist?("#{out}.next")
      refute File.exist?("#{out}.prev")
    end
  end

  def test_a_fresh_render_is_current_and_editing_the_plan_makes_it_stale
    with_plan_copy do |root, out|
      render_fixture(out, File.join(out, "explainer.json"))
      assert_empty ExplainerRender.stale_reasons(out)
      assert_equal 0, ExplainerRender.check_main([ out ], io: StringIO.new)
      File.write(File.join(root, "plan.md"), "A new first line.\n#{File.read(File.join(root, "plan.md"))}")
      assert_equal [ "plan.md changed" ], ExplainerRender.stale_reasons(out)
      io = StringIO.new
      assert_equal 1, ExplainerRender.check_main([ out ], io:)
      assert_includes io.string, "stale: plan.md changed"
    end
  end

  def test_a_changed_svg_or_deck_is_stale
    with_plan_copy do |root, out|
      render_fixture(out, File.join(out, "explainer.json"))
      File.write(File.join(root, "diagrams/flow.svg"), "#{File.read(File.join(root, "diagrams/flow.svg"))}<!-- x -->")
      File.write(File.join(out, "explainer.json"), "#{File.read(File.join(out, "explainer.json"))} ")
      assert_equal [ "explainer.json changed", "diagrams/flow.svg changed" ], ExplainerRender.stale_reasons(out)
    end
  end

  def test_regeneration_drops_quiz_and_roast_results
    with_plan_copy do |_root, out|
      render_fixture(out, File.join(out, "explainer.json"))
      File.write(File.join(out, "quiz.json"), "{}")
      FileUtils.mkdir_p(File.join(out, "roast"))
      render_fixture(out, File.join(out, "explainer.json"))
      refute File.exist?(File.join(out, "quiz.json"))
      refute File.exist?(File.join(out, "roast"))
    end
  end

  def test_a_leftover_next_dir_from_a_crash_is_cleared
    with_plan_copy do |_root, out|
      FileUtils.mkdir_p("#{out}.next")
      File.write(File.join("#{out}.next", "junk"), "x")
      render_fixture(out, File.join(out, "explainer.json"))
      refute File.exist?("#{out}.next")
    end
  end

  def test_a_failed_pdf_still_publishes_html_with_pdf_false
    with_plan_copy do |_root, out|
      session = FakeSession.new({ "pdf" => "x", "images" => { "total" => 0, "broken" => 0 }, "overflow" => "s2" })
      assert_equal ExplainerRender::INCOMPLETE, ExplainerRender.run(File.join(out, "explainer.json"), out:, session:, io: StringIO.new)
      assert File.exist?(File.join(out, "explainer.html"))
      assert_equal false, JSON.parse(File.read(File.join(out, "manifest.json")))["pdf"]
    end
  end

  def pr_manifest(dir, head)
    File.write(File.join(dir, "explainer.json"), "{}")
    manifest = { "source" => { "kind" => "pr", "number" => 7, "head" => head }, "explainer_sha256" => Digest::SHA256.hexdigest("{}"), "visuals" => {} }
    File.write(File.join(dir, "manifest.json"), JSON.generate(manifest))
  end

  def test_pr_head_moved_is_stale_and_unreachable_gh_is_unknown
    Dir.mktmpdir do |dir|
      pr_manifest(dir, "aaa")
      assert_empty ExplainerRender.stale_reasons(dir, gh: GoodGh.new("aaa"))
      assert_equal [ "PR head moved" ], ExplainerRender.stale_reasons(dir, gh: GoodGh.new("bbb"))
      io = StringIO.new
      assert_equal 3, ExplainerRender.check_main([ dir ], gh: DownGh.new, io:)
      assert_includes io.string, "unknown:"
    end
  end

  # A PR or range source has no plan_dir: the manifest carries none, and check
  # neither reads a plan.md nor resolves visuals against the cwd.
  def test_a_source_without_a_plan_dir_builds_and_checks_its_manifest
    Dir.mktmpdir do |dir|
      file = File.join(dir, "explainer.json")
      explainer = { "slides" => [ { "id" => "s1", "kind" => "sources", "heading" => "Sources" } ] }
      File.write(file, JSON.generate(explainer))
      { "pr" => { "number" => 7, "head" => "aaa" }, "range" => { "base" => "b0", "head" => "h1" } }.each do |kind, fields|
        source = { "kind" => kind, "repo" => "o/r", "root" => dir }.merge(fields)
        manifest = ExplainerRender.new(explainer, { "source" => source }).manifest(file, pdf: true)
        refute manifest["source"].key?("plan_dir")
        assert_empty manifest["visuals"]
        File.write(File.join(dir, "manifest.json"), JSON.generate(manifest))
        Dir.chdir(Dir.mktmpdir) do
          assert_empty ExplainerRender.stale_reasons(dir, gh: GoodGh.new("aaa")), kind
        end
      end
      io = StringIO.new
      assert_equal 0, ExplainerRender.check_main([ dir ], gh: DownGh.new, io:)
      assert_includes io.string, "current"
      File.write(file, "{}")
      assert_equal [ "explainer.json changed" ], ExplainerRender.stale_reasons(dir, gh: DownGh.new)
    end
  end

  # --pdf is the default said out loud; with --html-only it is a usage error.
  def test_pdf_flag_is_the_explicit_default
    with_run_dir do |_dir, file|
      calls = []
      real = ExplainerRender.method(:run)
      ExplainerRender.define_singleton_method(:run) { |*_args, **kw| calls << kw[:html_only] && 0 }
      begin
        assert_equal 0, ExplainerRender.main([ file, "--pdf" ])
        assert_equal 0, ExplainerRender.main([ file ])
        assert_output(nil, /--pdf \| --html-only/) { assert_equal 2, ExplainerRender.main([ file, "--pdf", "--html-only" ]) }
      ensure
        ExplainerRender.define_singleton_method(:run, real)
      end
      assert_equal [ nil, nil ], calls
    end
  end

  RecordingGh = Struct.new(:argv) do
    def run(*args)
      self.argv = args
      [ "aaa\n", true ]
    end
  end

  def test_the_manifest_keeps_the_pr_repo_and_check_asks_that_repo
    Dir.mktmpdir do |dir|
      file = File.join(dir, "explainer.json")
      explainer = { "slides" => [ { "id" => "s1", "kind" => "sources", "heading" => "Sources" } ] }
      File.write(file, JSON.generate(explainer))
      source = { "kind" => "pr", "repo" => "acme/widgets", "root" => "~/src/widgets", "number" => 7, "base" => "b0", "head" => "aaa" }
      manifest = ExplainerRender.new(explainer, { "source" => source }).manifest(file, pdf: true)
      assert_equal [ "acme/widgets", "~/src/widgets" ], manifest["source"].values_at("repo", "root")
      File.write(File.join(dir, "manifest.json"), JSON.generate(manifest))
      gh = RecordingGh.new
      assert_empty ExplainerRender.stale_reasons(dir, gh:)
      assert_equal [ "--repo", "acme/widgets" ], gh.argv.last(2)
      ExplainerRender.stale_reasons(dir, gh:, repo: "other/fork")
      assert_equal [ "--repo", "other/fork" ], gh.argv.last(2)
    end
  end

  def test_check_without_a_manifest_is_a_usage_error
    Dir.mktmpdir { |dir| assert_equal 2, ExplainerRender.check_main([ dir ], io: StringIO.new) }
  end

  QUIZ = [
    [ "How long does an entry live?", "300 seconds", "plan.md#decisions-settled-do-not-re-litigate:L8", "s3" ],
    [ "How many Redis containers per environment?", "One", "plan.md#decisions-settled-do-not-re-litigate:L7", "s3" ],
    [ "What does a miss do?", "Reads the database and fills the cache", "plan.md#decisions-settled-do-not-re-litigate:L9", "s3" ],
    [ "What does phase 1 add?", "A pinned Redis container", "plan.md#phase-1-cache-container:L18-L20", "s5" ],
    [ "What does phase 3 count?", "Hits and misses", "plan.md#phase-3-expiry-and-metrics:L26-L28", "s5" ]
  ].map { |q, a, src, slide| { "q" => q, "answer" => a, "source" => src, "explain" => "The plan settles it.", "slide" => slide } }.freeze

  def quiz_deck = deck.merge("quiz" => QUIZ)

  def test_no_quiz_no_selfcheck
    refute_includes html, "selfcheck"
  end

  def test_quiz_adds_a_selfcheck_after_the_slides_hidden_in_print
    page = ExplainerRender.new(quiz_deck, sources).html
    assert_empty ExplainerCheck.findings(quiz_deck, sources)
    check = page[/<section class="selfcheck".*?<\/section>/m]
    assert_operator page.index(check), :>, page.rindex('<section class="slide')
    assert_equal 5, check.scan('<li class="q"').size
    assert_equal 4, check.scan(' hidden><p class="ask">').size
    assert_includes check, '<button type="button" class="choice" data-right="true">300 seconds</button>'
    assert_includes check, '<a href="#s3">See the slide</a>'
    assert_match(/@media print \{.*\.selfcheck \{ display: none; \}/m, page)
    assert_includes page, 'addEventListener("click"'
    refute_match(%r{https?://}, page.gsub(/data:image\/svg\+xml;base64,[A-Za-z0-9+\/=]+/, ""))
  end

  def test_cards_csv_only_when_asked
    with_plan_copy do |_root, out|
      file = File.join(out, "explainer.json")
      File.write(file, JSON.generate(quiz_deck))
      session = FakeSession.new({ "pdf" => Base64.strict_encode64("%PDF"), "images" => { "total" => 1, "broken" => 0 } })
      assert_equal 0, ExplainerRender.run(file, out:, session:, io: StringIO.new)
      refute File.exist?(File.join(out, "cards.csv"))
      assert_equal 0, ExplainerRender.run(file, out:, cards: true, html_only: true, io: StringIO.new)
      rows = CSV.read(File.join(out, "cards.csv"))
      assert_equal %w[front back source], rows.first
      assert_equal [ "How long does an entry live?", "300 seconds. The plan settles it.", QUIZ[0]["source"] ], rows[1]
    end
  end

  def test_cards_csv_neutralizes_formula_cells
    risky = [ "=1+1", "+1", "-1", "@SUM(A1)", "\tx", "\rx" ]
    items = risky.map { |cell| { "q" => cell, "answer" => cell, "source" => "s", "explain" => "ok" } }
    rows = CSV.parse(ExplainerRender.new(deck.merge("quiz" => items), sources).cards_csv)
    rows.drop(1).each_with_index do |row, at|
      assert_equal "'#{risky[at]}", row[0]
      assert_equal "'#{risky[at]}. ok", row[1]
    end
    assert_equal "s", rows[1][2]
  end

  def test_cards_on_a_deck_without_a_quiz_warns_and_exits_zero
    with_run_dir do |dir, file|
      out = File.join(dir, "out")
      _, err = capture_io do
        assert_equal 0, ExplainerRender.run(file, out:, cards: true, html_only: true, io: StringIO.new)
      end
      assert_equal "explainer_render: --cards skipped, the deck has no quiz\n", err
      refute File.exist?(File.join(out, "cards.csv"))
    end
  end

  def test_quiz_script_is_its_own_block_apart_from_the_overflow_check
    page = ExplainerRender.new(quiz_deck, sources).html
    blocks = page.scan(%r{<script>(.*?)</script>}m).flatten
    assert_equal 2, blocks.size
    assert_includes blocks[0], "data-cf-ready"
    refute_includes blocks[0], "selfcheck"
    assert_includes blocks[1], "selfcheck"
    refute_includes blocks[1], "data-cf-ready"
    assert_equal 1, html.scan("<script>").size
  end
end
