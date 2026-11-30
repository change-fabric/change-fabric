# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "stringio"
require_relative "../scripts/explainer_quiz"

# The opt-in quiz, driven by a fake claude binary: no network, no paid API.
class ExplainerQuizTest < Minitest::Test
  FIXTURES = File.expand_path("fixtures/explainer", __dir__)
  PLAN = File.join(FIXTURES, "plan")
  QUESTIONS = [
    [ "How many Redis containers per environment?", "One" ],
    [ "How long is the TTL?", "300 seconds" ],
    [ "What happens on a miss?", "Read the database and fill the cache" ],
    [ "How many phases are there?", "Three" ],
    [ "What does phase 1 add?", "A pinned Redis container" ]
  ].freeze

  # A fake claude: --help advertises --tools unless told otherwise; the
  # ANSWERER role prints answers, the GRADER role prints verdicts. It records
  # its argv, cwd and whether the plan text reached stdin.
  def fake(dir, correct:, tools: true)
    verdicts = JSON.generate(QUESTIONS.each_index.map { |at| { "n" => at + 1, "correct" => at < correct } })
    answers = JSON.generate(QUESTIONS.map(&:last))
    path = File.join(dir, "fakeclaude")
    File.write(path, <<~RUBY)
      #!/usr/bin/env ruby
      require "json"
      if ARGV.include?("--help")
        puts #{tools ? '"  --tools <tools>  restrict tools"' : '"usage: claude"'}
        exit 0
      end
      input = $stdin.read
      File.open(File.join(#{dir.dump}, "calls.log"), "a") { |f| f.puts JSON.generate(argv: ARGV, cwd: Dir.pwd, empty: Dir.children(Dir.pwd).empty?, role: input[/ROLE: (\\w+)/, 1], leaked: input.include?("A synthetic plan used by")) }
      puts(input.include?("ROLE: GRADER") ? #{verdicts.dump} : #{answers.dump})
    RUBY
    File.chmod(0o755, path)
    "ruby #{path}"
  end

  def deck(dir, source_kind: "plan", quiz: true)
    out = File.join(dir, "explainer")
    sources = ExplainerSources.for_plan(PLAN)
    ExplainerSources.write(sources, out)
    explainer = JSON.parse(File.read(File.join(FIXTURES, "explainer.json")))
    explainer["quiz"] = QUESTIONS.map { |q, a| { "q" => q, "answer" => a, "source" => "plan.md#decisions-settled-do-not-re-litigate:L7", "explain" => "Settled in Decisions.", "slide" => "s3" } } if quiz
    explainer["source"] = { "kind" => source_kind, "number" => 1 } unless source_kind == "plan"
    File.write(File.join(out, "explainer.json"), JSON.generate(explainer))
    out
  end

  def quiz(dir, command, io: StringIO.new)
    code = ExplainerQuiz.main([ dir, "--command", command ], io:)
    [ code, io.string ]
  end

  def quiz_json(dir) = JSON.parse(File.read(File.join(dir, "quiz.json")))

  def test_five_of_five_passes_and_writes_quiz_json
    Dir.mktmpdir do |tmp|
      out = deck(tmp)
      code, report = quiz(out, fake(tmp, correct: 5))
      assert_equal 0, code
      data = quiz_json(out)
      assert data["passed"]
      assert_equal [ 5, 5, 4, 1 ], data.values_at("score", "total", "pass_at", "samples")
      assert_match(/one sample/i, data["note"])
      assert_match(/model proxy|not whether a human/i, data["note"])
      assert_match(/pass: 5 of 5/, report)
    end
  end

  def test_four_of_five_passes
    Dir.mktmpdir do |tmp|
      out = deck(tmp)
      assert_equal 0, quiz(out, fake(tmp, correct: 4)).first
      assert_equal 4, quiz_json(out)["score"]
    end
  end

  def test_three_of_five_fails_and_still_writes_the_result
    Dir.mktmpdir do |tmp|
      out = deck(tmp)
      code, report = quiz(out, fake(tmp, correct: 3))
      assert_equal 1, code
      refute quiz_json(out)["passed"]
      assert_match(/fail: 3 of 5/, report)
      assert_includes report, "MISS"
    end
  end

  def test_answering_runs_without_tools_in_an_empty_dir_and_never_sees_the_plan
    Dir.mktmpdir do |tmp|
      out = deck(tmp)
      quiz(out, fake(tmp, correct: 5))
      calls = File.readlines(File.join(tmp, "calls.log")).map { |line| JSON.parse(line) }
      assert_equal %w[ANSWERER GRADER], calls.map { |call| call["role"] }
      calls.each do |call|
        assert_equal [ "--tools", "" ], call["argv"].each_cons(2).find { |pair| pair.first == "--tools" }
        assert_includes call["argv"], "--no-session-persistence"
        assert call["empty"], "cwd must be an empty dir"
        refute_equal PLAN, call["cwd"]
        refute call["leaked"], "plan text must not reach the model"
      end
    end
  end

  def test_a_missing_cli_exits_3_with_a_clear_message
    Dir.mktmpdir do |tmp|
      out = deck(tmp)
      _, err = capture_io { assert_equal 3, quiz(out, "/nonexistent/claude-xyz -p").first }
      assert_match(/quiz unavailable: cannot run/, err)
      refute File.exist?(File.join(out, "quiz.json"))
    end
  end

  def test_a_cli_without_a_tools_flag_exits_3_rather_than_run_unisolated
    Dir.mktmpdir do |tmp|
      out = deck(tmp)
      _, err = capture_io { assert_equal 3, quiz(out, fake(tmp, correct: 5, tools: false)).first }
      assert_match(/unisolated/, err)
      refute File.exist?(File.join(tmp, "calls.log"))
    end
  end

  def test_pr_and_range_sources_are_refused
    Dir.mktmpdir do |tmp|
      %w[pr range].each do |kind|
        out = deck(tmp, source_kind: kind)
        sources = JSON.parse(File.read(File.join(out, "sources.json")))
        File.write(File.join(out, "sources.json"), JSON.generate(sources.merge("source" => { "kind" => kind })))
        _, err = capture_io { assert_equal 2, quiz(out, fake(tmp, correct: 5)).first }
        assert_match(/quiz needs a plan source/, err)
      end
    end
  end

  def test_a_deck_without_a_quiz_exits_2
    Dir.mktmpdir do |tmp|
      out = deck(tmp, quiz: false)
      _, err = capture_io { assert_equal 2, quiz(out, fake(tmp, correct: 5)).first }
      assert_match(/no quiz/, err)
    end
  end

  def test_unparseable_model_output_exits_3
    Dir.mktmpdir do |tmp|
      out = deck(tmp)
      path = File.join(tmp, "babble")
      File.write(path, "#!/bin/sh\nif [ \"$1\" = --help ]; then echo '--tools'; exit 0; fi\ncat >/dev/null\necho nope\n")
      File.chmod(0o755, path)
      _, err = capture_io { assert_equal 3, quiz(out, "sh #{path}").first }
      assert_match(/not the JSON/, err)
    end
  end

  def test_usage_without_a_directory_exits_2
    _, err = capture_io { assert_equal 2, ExplainerQuiz.main([]) }
    assert_match(/usage/, err)
  end
end
