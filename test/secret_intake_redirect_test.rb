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

  def pad(home) = File.join(home, "pad", "secret-intake-OPENAI_API_KEY.html")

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
      assert_equal File.realpath(File.dirname(pad(home))), File.realpath(File.dirname(printed_path))
      refute_includes @out.string, "https://"
    end
  end

  def test_print_url_prints_the_url_and_writes_no_file
    with_temp_home do |home|
      aws = FakeAws.new(responses: { "head-object" => ok })
      assert_equal 0, cli_for(aws, home: home).run(ARGV_INTAKE + %w[--print-url])
      assert_equal 1, @out.string.scan("https://").size
      assert_empty Dir.children(File.join(home, "pad"))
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
      refute File.exist?(pad(home))
    end
  end

  def test_deleted_on_validation_failure
    with_temp_home do |home|
      aws = FakeAws.new(responses: { "head-object" => ok })
      code = cli_for(aws, home: home, validator: FakeValidator.new(ok: false)).run(ARGV_INTAKE + %w[--validate openai])
      assert_equal 3, code
      refute File.exist?(pad(home))
    end
  end

  def test_deleted_on_aws_error
    with_temp_home do |home|
      aws = FakeAws.new(responses: { "head-object" => fail_with("ExpiredToken") })
      assert_equal 5, cli_for(aws, home: home).run(ARGV_INTAKE)
      refute File.exist?(pad(home))
    end
  end

  def test_deleted_on_interrupt
    with_temp_home do |home|
      path = pad(home)
      existed = nil
      poller = Object.new
      poller.define_singleton_method(:wait) do |_deadline|
        existed = File.exist?(path)
        raise Interrupt
      end
      assert_equal 130, cli_for(FakeAws.new, home: home, poller: poller).run(ARGV_INTAKE)
      assert existed, "the file existed while waiting"
      refute File.exist?(path)
    end
  end

  def test_deleted_on_expiry
    with_temp_home do |home|
      ticks = [ Time.utc(2030, 1, 1, 12, 10), Time.utc(2030, 1, 1, 14) ]
      poller = SecretIntake::Poller.new(clock: -> { ticks.size > 1 ? ticks.shift : ticks.first }, sleeper: ->(_) { })
      aws = FakeAws.new(responses: { "head-object" => not_found })
      assert_equal 4, cli_for(aws, home: home, poller: poller).run(ARGV_INTAKE)
      refute File.exist?(pad(home))
    end
  end

  def test_deleted_even_when_teardown_fails
    with_temp_home do |home|
      aws = FakeAws.new(responses: { "head-object" => ok, "delete-bucket" => fail_with("ExpiredToken") })
      assert_equal 5, cli_for(aws, home: home).run(ARGV_INTAKE)
      refute File.exist?(pad(home))
    end
  end

  def test_stale_file_is_replaced
    with_temp_home do |home|
      cli = cli_for(FakeAws.new(responses: { "head-object" => ok }), home: home)
      File.write(pad(home), "stale")
      assert_equal 0, cli.run(ARGV_INTAKE)
      refute File.exist?(pad(home))
    end
  end
end
