# frozen_string_literal: true

require_relative "secret_intake_helpers"

# The default link is a local meta-refresh file, 0600, removed on every exit.
class SecretIntakeRedirectTest < Minitest::Test
  include SecretIntakeHelpers

  ARGV_INTAKE = %w[intake --name OPENAI_API_KEY].freeze

  # Runs a block while intake is waiting for the upload, then reports success.
  class ProbePoller
    def initialize(&probe) = @probe = probe

    def wait(_deadline)
      @probe.call
      true
    end
  end

  def pad(home) = Dir.glob(File.join(home, "pad", "secret-intake-OPENAI_API_KEY-*.html")).first
  def pad_files(home) = Dir.children(File.join(home, "pad"))

  def printed_path = @out.string[%r{^/\S+secret-intake-\S+\.html$}]

  def test_file_is_private_redirect_with_fallback_link_and_path_is_printed
    with_temp_home do |home|
      aws = FakeAws.new(responses: { "head-object" => ok })
      seen = nil
      poller = ProbePoller.new { seen = [ File.stat(pad(home)).mode & 0o777, File.read(pad(home)) ] }
      assert_equal 0, cli_for(aws, home: home, poller: poller).run(ARGV_INTAKE)
      mode, html = seen
      assert_equal 0o600, mode
      assert_includes html, '<meta name="referrer" content="no-referrer">'
      assert_match(%r{http-equiv="refresh" content="0; url=https://[^"]+X-Amz-Signature=}, html)
      assert_match(%r{<a href="https://[^"]+">}, html)
      assert_equal File.realpath(File.join(home, "pad")), File.realpath(File.dirname(printed_path))
      refute_includes @out.string, "https://"
    end
  end

  def test_print_url_prints_the_url_and_writes_no_file
    with_temp_home do |home|
      aws = FakeAws.new(responses: { "head-object" => ok })
      assert_equal 0, cli_for(aws, home: home).run(ARGV_INTAKE + %w[--print-url])
      assert_equal 1, @out.string.scan("https://").size
      assert_empty pad_files(home)
    end
  end

  def test_without_scratchpad_uses_a_private_tmpdir_and_removes_it
    with_temp_home do |home|
      aws = FakeAws.new(responses: { "head-object" => ok })
      assert_equal 0, cli_for(aws, home: home, env: {}).run(ARGV_INTAKE)
      path = printed_path
      refute_nil path
      refute File.exist?(path)
      refute Dir.exist?(File.dirname(path))
    end
  end

  def test_deleted_on_success
    with_temp_home do |home|
      assert_equal 0, cli_for(FakeAws.new(responses: { "head-object" => ok }), home: home).run(ARGV_INTAKE)
      assert_empty pad_files(home)
    end
  end

  def test_deleted_on_validation_failure
    with_temp_home do |home|
      aws = FakeAws.new(responses: { "head-object" => ok })
      code = cli_for(aws, home: home, validator: FakeValidator.new(ok: false)).run(ARGV_INTAKE + %w[--validate openai])
      assert_equal 3, code
      assert_empty pad_files(home)
    end
  end

  def test_deleted_on_aws_error
    with_temp_home do |home|
      aws = FakeAws.new(responses: { "head-object" => fail_with("ExpiredToken") })
      assert_equal 5, cli_for(aws, home: home).run(ARGV_INTAKE)
      assert_empty pad_files(home)
    end
  end

  def test_deleted_on_interrupt
    with_temp_home do |home|
      existed = nil
      files = -> { pad_files(home) }
      poller = Object.new
      poller.define_singleton_method(:wait) do |_deadline|
        existed = !files.call.empty?
        raise Interrupt
      end
      assert_equal 130, cli_for(FakeAws.new, home: home, poller: poller).run(ARGV_INTAKE)
      assert existed, "the file existed while waiting"
      assert_empty pad_files(home)
    end
  end

  def test_deleted_on_expiry
    with_temp_home do |home|
      ticks = [ Time.utc(2030, 1, 1, 12, 10), Time.utc(2030, 1, 1, 14) ]
      poller = SecretIntake::Poller.new(clock: -> { ticks.size > 1 ? ticks.shift : ticks.first }, sleeper: ->(_) { })
      aws = FakeAws.new(responses: { "head-object" => not_found })
      assert_equal 4, cli_for(aws, home: home, poller: poller).run(ARGV_INTAKE)
      assert_empty pad_files(home)
    end
  end

  def test_deleted_even_when_teardown_fails
    with_temp_home do |home|
      aws = FakeAws.new(responses: { "head-object" => ok, "delete-bucket" => fail_with("ExpiredToken") })
      assert_equal 5, cli_for(aws, home: home).run(ARGV_INTAKE)
      assert_empty pad_files(home)
    end
  end

  # Two live intakes with the same name and scratchpad each get their own
  # file, and one finishing removes only its own.
  def test_concurrent_instances_keep_separate_files
    with_temp_home do |home|
      dir = File.join(home, "pad").tap { |d| FileUtils.mkdir_p(d) }
      first = SecretIntake::RedirectFile.new(name: "OPENAI_API_KEY", env: { "CLAUDE_SCRATCHPAD" => dir })
      second = SecretIntake::RedirectFile.new(name: "OPENAI_API_KEY", env: { "CLAUDE_SCRATCHPAD" => dir })
      one = first.write("https://example.test/a")
      two = second.write("https://example.test/b")
      refute_equal one, two
      first.delete
      refute File.exist?(one)
      assert_includes File.read(two), "https://example.test/b"
      second.delete
      assert_empty pad_files(home)
    end
  end

  def test_delete_never_touches_a_file_it_did_not_create
    with_temp_home do |home|
      other = File.join(home, "pad", "secret-intake-OPENAI_API_KEY-other.html")
      cli = cli_for(FakeAws.new(responses: { "head-object" => ok }), home: home)
      File.write(other, "someone else")
      assert_equal 0, cli.run(ARGV_INTAKE)
      assert File.exist?(other)
    end
  end
end
