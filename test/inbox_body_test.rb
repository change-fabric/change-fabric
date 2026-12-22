# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"
require_relative "support/team_inbox"

# A body that is missing or empty must stop the send, and reading one must
# never hang on a stdin that nobody writes to.
class InboxBodyTest < Minitest::Test
  include TeamHomes

  Body = InboxStore::Body
  SCRIPT = File.expand_path("../scripts/inbox_store.rb", __dir__)

  def setup
    super
    Body.waits = { piped: 0.05, asked: 0.3, idle: 0.1 }
  end

  def teardown
    Body.waits = nil
    super
  end

  def with_pipe(text = nil, close: true)
    reader, writer = IO.pipe
    writer.write(text) if text
    writer.close if close
    yield reader, writer
  ensure
    [ reader, writer ].each { |io| io.close unless io.closed? }
  end

  def refused(opts, **rest) = assert_raises(Body::Refused) { Body.new(opts, input: rest.delete(:input)).read(**rest) }.code

  def test_piped_text_is_the_body_with_or_without_a_dash
    [ {}, { "body-file" => "-" }, { "body-file" => "/dev/stdin" } ].each do |opts|
      with_pipe("h\u00E9llo\n") { |input| assert_equal "h\u00E9llo\n", Body.new(opts, input: input).read }
    end
  end

  def test_a_dash_waits_for_a_slow_writer
    with_pipe(close: false) do |input, writer|
      slow = Thread.new { sleep(0.15) && writer.write("late") && writer.close }
      assert_equal "late", Body.new({ "body-file" => "-" }, input: input).read
      slow.join
    end
  end

  def test_an_open_stdin_with_no_data_is_refused_and_never_hangs
    [ {}, { "body-file" => "-" } ].each do |opts|
      with_pipe(close: false) { |input| assert_equal "empty_body", refused(opts, input: input) }
    end
  end

  def test_text_that_stops_before_its_end_is_not_sent_cut_short
    with_pipe("half", close: false) { |input| assert_equal "body_cut_off", refused({}, input: input) }
  end

  def test_a_terminal_is_not_read
    terminal = Object.new
    def terminal.closed? = false
    def terminal.tty? = true
    assert_equal "empty_body", refused({}, input: terminal)
  end

  def test_endless_text_is_refused
    with_pipe(close: false) do |input, writer|
      feed = Thread.new { loop { writer.write("x" * 65_536) } rescue nil } # rubocop:disable Style/RescueModifier
      assert_equal "body_too_large", refused({}, input: input)
      feed.kill
    end
  end

  def test_a_missing_empty_or_unusable_file_is_refused_also_for_a_file_send
    empty = File.join(@base, "empty.txt").tap { |path| File.write(path, " \n") }
    [ false, true ].each do |optional|
      assert_equal "no_such_file", refused({ "body-file" => "/nope" }, input: nil, optional: optional)
      assert_equal "no_such_file", refused({ "body-file" => @base }, input: nil, optional: optional)
      assert_equal "no_such_file", refused({ "body-file" => nil }, input: nil, optional: optional)
      assert_equal "empty_body", refused({ "body-file" => empty }, input: nil, optional: optional)
      assert_equal "bad_flag", refused({ "body" => "text" }, input: nil, optional: optional)
    end
    assert_equal "bad_flag", refused({ "body-file" => empty, "no-body" => true }, input: nil)
  end

  def test_no_body_and_a_file_leave_stdin_alone
    path = File.join(@base, "b.txt").tap { |file| File.write(file, "from the file") }
    with_pipe("from the pipe") do |input|
      assert_equal "", Body.new({ "no-body" => true }, input: input).read
      assert_equal "from the file", Body.new({ "body-file" => path }, input: input).read
      assert_equal "from the pipe", input.read
    end
  end

  def test_a_file_send_may_go_without_a_message
    assert_equal "", Body.new({}, input: nil).read(optional: true)
    with_pipe("see page 2") { |input| assert_equal "see page 2", Body.new({}, input: input).read(optional: true) }
  end

  # The text may only be slow, so a file must not go out without it.
  def test_a_file_send_with_an_open_silent_stdin_is_refused
    with_pipe(close: false) do |input|
      assert_equal "stdin_silent", refused({}, input: input, optional: true)
      assert_equal "", Body.new({ "no-body" => true }, input: input).read(optional: true)
    end
  end

  def test_a_named_pipe_is_read_and_one_with_no_writer_does_not_hang
    fifo = File.join(@base, "fifo").tap { |path| File.mkfifo(path) }
    assert_equal "empty_body", refused({ "body-file" => fifo }, input: nil)
    with_pipe("from a shell substitution") do |reader|
      assert_equal "from a shell substitution", Body.new({ "body-file" => "/dev/fd/#{reader.fileno}" }, input: nil).read
    end
  end

  def test_text_that_is_not_utf8_is_refused
    path = File.join(@base, "latin").tap { |file| File.binwrite(file, "caf\xE9".b) }
    assert_equal "bad_encoding", refused({ "body-file" => path }, input: nil)
  end

  def with_stdin(io)
    old = $stdin
    $stdin = io
    yield
  ensure
    $stdin = old
  end

  def test_a_team_send_with_no_text_reaches_nobody
    %w[alice.desk bob.desk].each { |agent| join(agent) }
    with_stdin(File.open(File::NULL)) do
      result = cli("bob.desk", "send", "--to", "alice", "--subject", "plan")
      assert_equal "empty_body", result["error"]
      refute result.key?("sent")
      assert_equal "no_such_file", cli("bob.desk", "send", "--to", "alice", "--subject", "plan", "--body-file", "/nope")["error"]
    end
    with_pipe("the plan") do |input|
      with_stdin(input) { assert_equal true, cli("bob.desk", "send", "--to", "alice", "--subject", "plan")["sent"] }
    end
  end

  # The real command, as an agent runs it.
  def command(*argv, **options)
    root = File.join(@base, "local")
    env = { "HOME" => @base, "INBOX_ROOT" => root }
    Open3.capture2(env, RbConfig.ruby, SCRIPT, "init", "--roles", "PLAN,BUILD", chdir: @base) unless Dir.exist?(root)
    out, status = Open3.capture2(env, RbConfig.ruby, SCRIPT, *argv, chdir: @base, **options)
    [ JSON.parse(out.lines.last), status.exitstatus, Dir.glob(File.join(root, "inbox", "*", "*.md")) ]
  end

  def test_append_and_announce_from_the_shell
    [ %w[append BUILD --from PLAN --subject hi], %w[announce --from PLAN --subject hi] ].each do |argv|
      result, code, files = command(*argv, stdin_data: "")
      assert_equal [ "empty_body", 1, [] ], [ result["error"], code, files ], argv.first
    end
    _, code, files = command("append", "BUILD", "--from", "PLAN", "--subject", "hi", stdin_data: "the text")
    assert_equal 0, code
    assert_includes File.read(files.first), "the text"
    assert_equal 0, command("announce", "--from", "PLAN", "--subject", "hi", "--no-body")[1]
  end
end
