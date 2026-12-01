#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'optparse'
require_relative 'explainer_sources'
require_relative 'path_canon'

# The words a reader sees on a deck: every slide heading, claim text and SVG
# <text> run, minus the sources slide. Check and quiz share it so the read
# budget and the quiz see the same text.
module ExplainerText
  SVG_TEXT = %r{<text\b[^>]*>(.*?)</text>}m

  module_function

  def visible_words(explainer, root)
    explainer.fetch('slides', []).reject { |slide| slide['kind'] == 'sources' }.sum do |slide|
      words([ slide['heading'], *Array(slide['claims']).map { |claim| claim['text'] } ]) +
        svg_words(slide['visual'], root)
    end
  end

  def words(texts) = texts.compact.sum { |text| text.to_s.split.size }

  def svg_words(visual, root) = words(svg_texts(visual, root))

  # Each SVG <text> run with its tags stripped and its whitespace squeezed.
  def svg_texts(visual, root)
    path = visual && File.expand_path(visual, root)
    return [] unless path && File.file?(path)

    File.read(path).scan(SVG_TEXT).map { |(inner)| inner.gsub(/<[^>]+>/, ' ').split.join(' ') }
  end
end

# The deterministic gate on an explainer.json, run before every render. It
# proves citation structure and membership: every slide cites at least one
# trace, every trace parses and lands inside a span sources.json lists. It does
# not prove the cited text supports the claim. The 600-word read budget is a
# length budget, not comprehension evidence.
module ExplainerCheck
  SCHEMA = 1
  MIN_SLIDES = 3
  MAX_SLIDES = 10
  MAX_WORDS = 600 # 180 s at 200 words a minute
  KINDS = %w[title claims diagram chart sources].freeze
  CLAIM_KINDS = %w[fact assumption].freeze
  AUDIENCES = %w[technical stakeholder].freeze
  QUIZ_SIZE = 5
  PLAN_TRACE = /\Aplan\.md#([\p{Word}-]+):L(\d+)(?:-L(\d+))?\z/
  CODE_TRACE = /\A[^:@\s]+:\d+(?:-\d+)?@\h{7,40}\z/

  module_function

  # Findings as `slide <id>: <problem>` (or `deck: <problem>`), empty when clean.
  def findings(explainer, sources)
    root = plan_root(sources)
    found = deck_findings(explainer, sources)
    slides = explainer['slides'].is_a?(Array) ? explainer['slides'] : []
    slides.each_with_index { |slide, index| found.concat(slide_findings(slide, index, sources, root)) }
    found.concat(quiz_findings(explainer['quiz'], sources, slides)) if explainer.key?('quiz')
    words = ExplainerText.visible_words(explainer.merge('slides' => slides), root)
    found << "deck: #{words} visible words, budget #{MAX_WORDS} (180 s at 200 wpm)" if words > MAX_WORDS
    found
  end

  # The plan dir for a plan source, nil for a PR or range.
  def plan_root(sources)
    dir = sources.dig('source', 'plan_dir')
    dir && File.expand_path(dir.sub(/\A~(?=\/|\z)/, Dir.home))
  end

  # The fields that pin a deck to the sources.json it was written from.
  def identity(source)
    source = source.to_h
    source.values_at('kind', *(source['kind'] == 'plan' ? %w[plan_digest] : %w[base head]))
  end

  def deck_findings(explainer, sources)
    found = []
    found << "deck: schema must be #{SCHEMA}" unless explainer['schema'] == SCHEMA
    found << "deck: audience must be one of #{AUDIENCES.join(', ')}" unless AUDIENCES.include?(explainer['audience'])
    found << 'deck: title is missing' if explainer['title'].to_s.strip.empty?
    unless identity(explainer['source']) == identity(sources['source'])
      found << 'deck: source does not match sources.json (kind and plan_digest, or base and head; rerun explainer_sources.rb)'
    end
    found << 'deck: quiz needs a plan source' if explainer.key?('quiz') && sources.dig('source', 'kind') != 'plan'
    slides = explainer['slides']
    return found << 'deck: slides must be a list' unless slides.is_a?(Array)

    unless slides.size.between?(MIN_SLIDES, MAX_SLIDES)
      found << "deck: #{slides.size} slides, allowed #{MIN_SLIDES} to #{MAX_SLIDES}"
    end
    found << 'deck: exactly one sources slide, last' unless slides.count { |s| s['kind'] == 'sources' } == 1 && slides.last&.dig('kind') == 'sources'
    ids = slides.map { |s| s['id'] }
    found << 'deck: slide ids must be unique' unless ids.uniq.size == ids.size
    found
  end

  def slide_findings(slide, index, sources, root)
    id = slide['id'] || "##{index + 1}"
    found = []
    found << "slide #{id}: kind must be one of #{KINDS.join(', ')}" unless KINDS.include?(slide['kind'])
    found << "slide #{id}: heading is missing" if slide['heading'].to_s.strip.empty?
    return found if slide['kind'] == 'sources'

    Array(slide['claims']).each_with_index do |claim, at|
      found << "slide #{id}: claim #{at + 1} kind must be fact or assumption" unless CLAIM_KINDS.include?(claim['kind'])
      found << "slide #{id}: claim #{at + 1} has no source" if Array(claim['sources']).empty?
    end
    traces(slide).each { |trace| (problem = trace_problem(trace, sources)) && found << "slide #{id}: #{problem}" }
    found.concat(visual_findings(slide, id, sources, root))
    found << "slide #{id}: cites no source" if traces(slide).empty? && slide['visual'].nil?
    found
  end

  # A slide's own sources plus every claim's.
  def traces(slide)
    (Array(slide['sources']) + Array(slide['claims']).flat_map { |claim| Array(claim['sources']) }).uniq
  end

  # nil when the trace parses and resolves inside a listed span.
  def trace_problem(trace, sources)
    if (match = trace.to_s.match(PLAN_TRACE))
      heading = Array(sources['headings']).find { |h| h['slug'] == match[1] }
      return "#{trace}: no heading ##{match[1]} in plan.md" unless heading

      first = match[2].to_i
      last = (match[3] || match[2]).to_i
      return nil if first <= last && first >= heading['start'] && last <= heading['end']

      "#{trace}: lines outside ##{match[1]} (L#{heading['start']}-L#{heading['end']})"
    elsif trace.to_s.match?(CODE_TRACE)
      code_trace_problem(trace.to_s, sources)
    else
      "#{trace}: not a trace (plan.md#heading:La-Lb or path:line@sha)"
    end
  end

  # A path:line@sha trace must sit inside an added span at the head sha or a
  # deleted span at the base sha of a PR or range source.
  def code_trace_problem(trace, sources)
    return "#{trace}: a path:line@sha trace needs a PR or range source" if sources.dig('source', 'kind') == 'plan'

    match = trace.match(/\A([^:@\s]+):(\d+)(?:-(\d+))?@(\h+)\z/)
    first = match[2].to_i
    last = (match[3] || match[2]).to_i
    source = sources['source']
    side = if sha_prefix?(source['head'], match[4]) then [ 'path', 'added' ]
    elsif sha_prefix?(source['base'], match[4]) then [ 'old_path', 'deleted' ]
    end
    return "#{trace}: sha is neither the head nor the base in sources.json" unless side

    spans = Array(sources['files']).select { |f| f[side[0]] == match[1] }.flat_map { |f| f[side[1]] }
    return nil if first <= last && spans.any? { |a, b| first >= a && last <= b }

    "#{trace}: lines are outside every #{side[1]} span of #{match[1]} in sources.json"
  end

  # A trace may abbreviate its sha; it names this commit when it is a prefix.
  def sha_prefix?(full, short) = full.to_s[0, short.size] == short

  def visual_findings(slide, id, sources, root)
    visual = slide['visual']
    return [] if visual.nil?
    return [ "slide #{id}: a PR or range deck has no plan dir to hold visual #{visual}" ] unless root

    path = File.expand_path(visual.to_s, root)
    return [ "slide #{id}: visual #{visual} is outside the plan dir" ] unless PathCanon.strictly_within?(path, root)
    return [ "slide #{id}: visual #{visual} does not exist" ] unless File.file?(path)
    return [] if Array(sources['visuals']).any? { |v| v['path'] == visual }

    [ "slide #{id}: visual #{visual} is not listed in sources.json" ]
  end

  # Optional: 5 questions, each keyed to the Decisions or Phases section, with
  # a one-line explanation and the slide that cites the same trace, so the
  # self-check can send the reader back to it.
  def quiz_findings(quiz, sources, slides = [])
    return [ "deck: quiz must have #{QUIZ_SIZE} questions" ] unless quiz.is_a?(Array) && quiz.size == QUIZ_SIZE

    keyed = sources['sections'].to_h.values_at('decisions', 'phases').compact
    found = distractor_findings(quiz)
    found + quiz.each_with_index.flat_map do |item, at|
      trace = item['source'].to_s
      slug = trace[PLAN_TRACE, 1]
      next [ "deck: quiz #{at + 1} must cite Decisions or Phases" ] unless slug && in_section?(slug, keyed, sources)

      problem = trace_problem(trace, sources)
      [ problem && "deck: quiz #{at + 1}: #{problem}", *quiz_item_findings(item, at + 1, trace, slides) ].compact
    end
  end

  # An item without its own choices borrows the other answers as distractors,
  # so at least one must differ from its answer.
  def distractor_findings(quiz)
    answers = quiz.map { |item| item.is_a?(Hash) ? item['answer'] : nil }
    quiz.each_with_index.filter_map do |item, at|
      next if !item.is_a?(Hash) || item['choices'] || answers.any? { |a| a && a != item['answer'] }

      "deck: quiz #{at + 1} needs choices: no other answer differs from its own"
    end
  end

  # The answer, a one-line explain, and a content slide that cites the trace.
  def quiz_item_findings(item, number, trace, slides)
    found = []
    found << "deck: quiz #{number} answer is missing" if item['answer'].to_s.strip.empty?
    explain = item['explain'].to_s.strip
    found << "deck: quiz #{number} explain must be one line" if explain.empty? || explain.include?("\n")
    slide = slides.find { |s| s.is_a?(Hash) && !item['slide'].to_s.empty? && s['id'] == item['slide'] && s['kind'] != 'sources' }
    if slide.nil? then found << "deck: quiz #{number} slide must name a content slide"
    elsif !traces(slide).include?(trace) then found << "deck: quiz #{number}: slide #{slide['id']} does not cite #{trace}"
    end
    found << "deck: quiz #{number} choices must be 2 to 4 distinct options including the answer" unless choices_ok?(item)
    found
  end

  def choices_ok?(item)
    choices = item['choices']
    choices.nil? || (choices.is_a?(Array) && choices.size.between?(2, 4) && choices.uniq.size == choices.size &&
      choices.include?(item['answer']))
  end

  def in_section?(slug, keyed, sources)
    headings = Array(sources['headings'])
    target = headings.find { |h| h['slug'] == slug }
    target && keyed.any? do |key|
      section = headings.find { |h| h['slug'] == key }
      section && target['start'] >= section['start'] && target['end'] <= section['end']
    end
  end

  def load(file, sources_file = nil)
    sources_file ||= File.join(File.dirname(file), ExplainerSources::FILE)
    raise ExplainerSources::Error, "missing #{sources_file} (run explainer_sources.rb)" unless File.file?(sources_file)

    [ JSON.parse(File.read(file)), JSON.parse(File.read(sources_file)) ]
  rescue JSON::ParserError => e
    raise ExplainerSources::Error, "bad JSON: #{e.message[0, 200]}"
  end

  def main(argv)
    sources_file = nil
    OptionParser.new { |o| o.on('--sources FILE') { |v| sources_file = v } }.parse!(argv)
    unless argv.size == 1 && File.file?(argv.first)
      warn 'usage: explainer_check.rb explainer.json [--sources sources.json]'
      return 2
    end
    found = findings(*load(argv.first, sources_file))
    found.each { |line| puts line }
    found.empty? ? 0 : 1
  rescue ExplainerSources::Error, OptionParser::ParseError => e
    warn e.message
    2
  end
end

exit ExplainerCheck.main(ARGV) if $PROGRAM_NAME == __FILE__
