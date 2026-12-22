# frozen_string_literal: true

require_relative "pulse_helper"
require_relative "../scripts/supervisor_transcript"

class SupervisorTranscriptTest < Minitest::Test
  include PulseHome

  def path(agent = "a1", under: "subagents")
    base = File.join(@home, ".claude", "projects", "-proj")
    agent == "main" ? File.join(base, "s1.jsonl") : File.join(base, "s1", under, "agent-#{agent}.jsonl")
  end

  def write(text, **)
    FileUtils.mkdir_p(File.dirname(path(**)))
    File.write(path(**), text)
  end

  def row(type, minute, content) = "#{JSON.generate("type" => type, "timestamp" => t(minute).iso8601(3), "message" => { "content" => content })}\n"

  def transcript(agent = "a1") = SupervisorTranscript.new(session: "s1", agent_id: agent)

  def unreadable(&) = assert_raises(SupervisorTranscript::Unreadable, &)

  def test_the_latest_message_is_the_last_activity
    write(row("user", 0, "go") + row("assistant", 3, [ { "type" => "text", "text" => "x" } ]) +
          "#{JSON.generate("type" => "api-request", "timestamp" => t(9).iso8601)}\n")
    assert_equal t(3), transcript.last_activity_at
  end

  def test_finds_workflow_agents_and_the_main_agent
    write(row("user", 1, "x"), under: "subagents/workflows/wf_1")
    assert_equal t(1), transcript.last_activity_at
    FileUtils.mkdir_p(File.dirname(path("main")))
    File.write(path("main"), row("user", 2, "x"))
    assert_equal t(2), transcript("main").last_activity_at
  end

  def test_anything_unexpected_is_unreadable
    unreadable { transcript.last_activity_at }
    [ "", "[]\n#{row("user", 0, "x")}", "{bad\n#{row("user", 0, "x")}", "#{JSON.generate("type" => "user")}\n",
      "#{JSON.generate("type" => "user", "timestamp" => "soon")}\n", "#{JSON.generate("kind" => "new")}\n" ].each do |text|
      write(text)
      unreadable { transcript.last_activity_at }
    end
    unreadable { transcript("../../x").last_activity_at }
    unreadable { transcript("*").last_activity_at }
  end

  def test_a_half_written_last_line_is_ignored
    write("#{row("user", 4, "x")}{\"type\":\"assis")
    assert_equal t(4), transcript.last_activity_at
  end

  def test_only_the_tail_is_read
    write("{bad\n#{row("user", 0, "y" * SupervisorTranscript::TAIL_BYTES)}#{row("user", 5, "x")}")
    assert_equal t(5), transcript.last_activity_at
    write(row("user", 0, "y" * SupervisorTranscript::TAIL_BYTES))
    unreadable { transcript.last_activity_at }
  end

  def test_the_excerpt_drops_tool_output_input_and_thinking
    write(row("user", 0, "goal") +
          row("assistant", 1, [ { "type" => "thinking", "thinking" => "SECRET1" }, { "type" => "text", "text" => "trying" },
                                { "type" => "tool_use", "name" => "Bash", "input" => { "command" => "SECRET2" } } ]) +
          row("user", 2, [ { "type" => "tool_result", "content" => "SECRET3" } ]))
    assert_equal "user: goal\nassistant: trying\n[tool call: Bash]", transcript.excerpt
  end

  def test_the_excerpt_is_bounded_by_entries_and_raises_over_the_byte_bound
    write((0..9).map { |i| row("user", i, "m#{i}") }.join)
    assert_equal (2..9).map { |i| "user: m#{i}" }.join("\n"), transcript.excerpt
    write(row("user", 0, "y" * 9000))
    assert_raises(SupervisorTranscript::InputTooLarge) { transcript.excerpt }
  end
end
