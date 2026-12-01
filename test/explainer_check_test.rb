# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "fileutils"
require_relative "../scripts/explainer_check"

# The deterministic deck gate: slide bounds, a resolvable citation on every
# slide, the 600-word read budget, and the deck's shape.
class ExplainerCheckTest < Minitest::Test
  FIXTURES = File.expand_path("fixtures/explainer", __dir__)
  PLAN = File.join(FIXTURES, "plan")

  def sources = @sources ||= ExplainerSources.for_plan(PLAN)

  def deck = JSON.parse(File.read(File.join(FIXTURES, "explainer.json")))

  def findings(explainer = deck) = ExplainerCheck.findings(explainer, sources)

  def claim(text, trace = "plan.md#context:L13") = { "text" => text, "kind" => "fact", "sources" => [ trace ] }

  def filler(id) = { "id" => id, "kind" => "claims", "heading" => "Filler", "claims" => [ claim("A fact.") ] }

  def test_the_fixture_deck_is_clean
    assert_empty findings
  end

  def test_the_fixture_digest_matches_the_fixture_plan
    assert_equal sources.dig("source", "plan_digest"), deck.dig("source", "plan_digest")
  end

  def test_at_most_ten_slides
    explainer = deck
    explainer["slides"].insert(1, *(1..5).map { |n| filler("x#{n}") })
    assert_equal 11, explainer["slides"].size
    assert_includes findings(explainer), "deck: 11 slides, allowed 3 to 10"
    explainer["slides"].delete_at(1)
    assert_empty findings(explainer)
  end

  def test_at_least_three_slides
    explainer = deck
    explainer["slides"] = [ explainer["slides"].first, explainer["slides"].last ]
    assert_includes findings(explainer), "deck: 2 slides, allowed 3 to 10"
  end

  def test_every_slide_must_cite_a_source
    explainer = deck
    explainer["slides"][1]["claims"] = []
    assert_includes findings(explainer), "slide s2: cites no source"
  end

  def test_a_claim_without_a_source_is_a_finding
    explainer = deck
    explainer["slides"][1]["claims"][0]["sources"] = []
    assert_includes findings(explainer), "slide s2: claim 1 has no source"
  end

  def test_traces_must_resolve_inside_their_heading
    {
      "plan.md#nowhere:L3" => "no heading #nowhere in plan.md",
      "plan.md#context:L13-L20" => "lines outside #context (L11-L15)",
      "plan.md#context:L14-L13" => "lines outside #context",
      "context line 13" => "not a trace",
      "scripts/a.rb:4@abc1234" => "needs a PR or range source"
    }.each do |trace, problem|
      explainer = deck
      explainer["slides"][1]["claims"][0]["sources"] = [ trace ]
      assert(findings(explainer).any? { |f| f.start_with?("slide s2: #{trace}") && f.include?(problem) }, trace)
    end
  end

  def test_claim_kind_is_fact_or_assumption
    explainer = deck
    explainer["slides"][1]["claims"][0]["kind"] = "opinion"
    assert_includes findings(explainer), "slide s2: claim 1 kind must be fact or assumption"
  end

  def test_one_sources_slide_last
    explainer = deck
    explainer["slides"].rotate!(-1)
    assert_includes findings(explainer), "deck: exactly one sources slide, last"
  end

  def test_read_budget_boundary
    explainer = deck
    base = ExplainerText.visible_words(explainer, PLAN)
    explainer["slides"][1]["claims"] << claim(([ "word" ] * (600 - base)).join(" "))
    assert_equal 600, ExplainerText.visible_words(explainer, PLAN)
    assert_empty findings(explainer)
    explainer["slides"][1]["claims"].last["text"] += " more"
    assert_includes findings(explainer), "deck: 601 visible words, budget 600 (180 s at 200 wpm)"
  end

  def test_svg_text_counts_toward_the_budget
    assert_equal 3, ExplainerText.svg_words("diagrams/flow.svg", PLAN)
  end

  def test_visuals_must_be_listed_files_inside_the_plan_dir
    {
      "../explainer.json" => "is outside the plan dir",
      "diagrams/missing.svg" => "does not exist",
      "plan.md" => "is not listed in sources.json"
    }.each do |visual, problem|
      explainer = deck
      explainer["slides"][3]["visual"] = visual
      assert_includes findings(explainer), "slide s4: visual #{visual} #{problem}"
    end
  end

  def test_audience_and_source_digest
    explainer = deck
    explainer["audience"] = "board"
    explainer["source"]["plan_digest"] = "sha256:0"
    assert_includes findings(explainer), "deck: audience must be one of technical, stakeholder"
    assert(findings(explainer).any? { |f| f.include?("does not match sources.json") })
  end

  def test_quiz_when_present_cites_decisions_or_phases
    explainer = deck
    good = { "q" => "Q?", "answer" => "A", "source" => "plan.md#decisions-settled-do-not-re-litigate:L8",
             "explain" => "Settled.", "slide" => "s3" }
    explainer["quiz"] = (1..5).map { |n| good.merge("answer" => "A#{n}") }
    assert_empty findings(explainer)
    explainer["quiz"][4] = good.merge("source" => "plan.md#context:L13")
    assert_includes findings(explainer), "deck: quiz 5 must cite Decisions or Phases"
    explainer["quiz"] = [ good ]
    assert_includes findings(explainer), "deck: quiz must have 5 questions"
  end

  def test_quiz_items_trace_answer_and_explain_to_a_slide
    explainer = deck
    good = { "q" => "Q?", "answer" => "A", "source" => "plan.md#decisions-settled-do-not-re-litigate:L8",
             "explain" => "Settled.", "slide" => "s3" }
    explainer["quiz"] = (1..5).map { |n| good.merge("answer" => "A#{n}") }
    explainer["quiz"][0] = good.merge("slide" => "s2")
    explainer["quiz"][1] = good.merge("slide" => "s6")
    explainer["quiz"][2] = good.merge("explain" => "")
    explainer["quiz"][3] = good.merge("choices" => [ "B", "C" ])
    explainer["quiz"][4] = good.merge("answer" => " ")
    found = findings(explainer)
    assert_includes found, "deck: quiz 1: slide s2 does not cite plan.md#decisions-settled-do-not-re-litigate:L8"
    assert_includes found, "deck: quiz 2 slide must name a content slide"
    assert_includes found, "deck: quiz 3 explain must be one line"
    assert_includes found, "deck: quiz 4 choices must be 2 to 4 distinct options including the answer"
    assert_includes found, "deck: quiz 5 answer is missing"
    explainer["quiz"] = [ good.merge("choices" => %w[A B]) ] * 5
    assert_empty findings(explainer)
    explainer["quiz"] = [ good ] * 5
    assert_includes findings(explainer), "deck: quiz 1 needs choices: no other answer differs from its own"
    explainer["quiz"][0] = good.merge("choices" => %w[A B])
    found = findings(explainer)
    refute_includes found, "deck: quiz 1 needs choices: no other answer differs from its own"
    assert_includes found, "deck: quiz 2 needs choices: no other answer differs from its own"
  end

  HEAD = "b" * 40
  BASE = "c" * 40

  def code_sources
    { "source" => { "kind" => "pr", "base" => BASE, "head" => HEAD },
      "headings" => [], "sections" => {}, "visuals" => [],
      "files" => [ { "path" => "lib/new.rb", "old_path" => "lib/old.rb", "added" => [ [ 3, 4 ] ], "deleted" => [ [ 3, 3 ] ] } ] }
  end

  def code_deck(trace)
    { "schema" => 1, "audience" => "stakeholder", "title" => "T", "source" => { "kind" => "pr", "base" => BASE, "head" => HEAD },
      "slides" => [ { "id" => "a", "kind" => "title", "heading" => "H", "claims" => [ claim("x", trace) ] },
                    { "id" => "b", "kind" => "claims", "heading" => "H", "claims" => [ claim("y", trace) ] },
                    { "id" => "c", "kind" => "claims", "heading" => "H", "claims" => [ claim("z", trace) ] },
                    { "id" => "s", "kind" => "sources", "heading" => "Sources" } ] }
  end

  def code_findings(trace) = ExplainerCheck.findings(code_deck(trace), code_sources).uniq

  def test_code_traces_must_land_in_an_added_span_at_head
    assert_empty code_findings("lib/new.rb:3-4@#{HEAD}")
    assert_empty code_findings("lib/new.rb:4@#{HEAD[0, 7]}")
    assert_match(/outside every added span/, code_findings("lib/new.rb:5@#{HEAD}").first)
  end

  def test_deleted_lines_cite_the_old_path_at_base
    assert_empty code_findings("lib/old.rb:3@#{BASE}")
    assert_match(/outside every deleted span/, code_findings("lib/new.rb:3@#{BASE}").first)
  end

  def test_a_trace_at_another_sha_is_rejected
    assert_match(/neither the head nor the base/, code_findings("lib/new.rb:3@#{"d" * 40}").first)
  end

  def test_a_pr_deck_must_match_the_sources_shas_and_cannot_carry_a_quiz_or_visual
    deck = code_deck("lib/new.rb:3@#{HEAD}")
    deck["source"]["head"] = "e" * 40
    assert(ExplainerCheck.findings(deck, code_sources).any? { |f| f.include?("source does not match") })
    deck = code_deck("lib/new.rb:3@#{HEAD}").merge("quiz" => [])
    assert_includes ExplainerCheck.findings(deck, code_sources), "deck: quiz needs a plan source"
    deck = code_deck("lib/new.rb:3@#{HEAD}")
    deck["slides"][1]["visual"] = "diagrams/flow.svg"
    assert(ExplainerCheck.findings(deck, code_sources).any? { |f| f.include?("no plan dir") })
  end

  def test_cli_exit_codes
    Dir.mktmpdir do |dir|
      ExplainerSources.write(sources, dir)
      file = File.join(dir, "explainer.json")
      File.write(file, JSON.generate(deck))
      assert_equal 0, ExplainerCheck.main([ file ])
      bad = deck
      bad["slides"].pop
      File.write(file, JSON.generate(bad))
      assert_output(/exactly one sources slide/) { assert_equal 1, ExplainerCheck.main([ file ]) }
      File.delete(File.join(dir, "sources.json"))
      assert_output(nil, /missing .*sources\.json/) { assert_equal 2, ExplainerCheck.main([ file ]) }
    end
  end
end
