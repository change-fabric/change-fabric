# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "base64"
require_relative "../scripts/browserless_pdf"

# The report PDF: opened from the mounted run dir, printed only once the page
# says it is ready and its images loaded, refused when one did not.
class BrowserlessPdfTest < Minitest::Test
  FakeSession = Struct.new(:result, :code) do
    def run_function(source)
      self.code = source
      result
    end
  end

  def test_writes_the_pdf_beside_the_page
    Dir.mktmpdir do |dir|
      session = FakeSession.new({ "pdf" => Base64.strict_encode64("%PDF-1.7"), "images" => { "total" => 2, "broken" => 0 } })
      path = BrowserlessPdf.render(dir, session: session)
      assert_equal File.join(dir, "report.pdf"), path
      assert_equal "%PDF-1.7", File.binread(path)
      assert_includes session.code, '"file:///cf-run/report.html"'
      assert_includes session.code, 'hasAttribute("data-cf-ready")'
      assert_includes session.code, "img.complete"
    end
  end

  def test_a_broken_image_is_an_error_not_a_quiet_pdf
    Dir.mktmpdir do |dir|
      session = FakeSession.new({ "pdf" => Base64.strict_encode64("%PDF"), "images" => { "total" => 1, "broken" => 1 } })
      error = assert_raises(BrowserlessPdf::Error) { BrowserlessPdf.render(dir, session: session) }
      assert_includes error.message, "1 image(s)"
      refute File.exist?(File.join(dir, "report.pdf"))
    end
  end

  def test_the_pdf_container_alone_opens_file_urls
    argv = ChangeDocker.browserless_command("cf-change-bl-x", nil, 1, "t", [], { "/run" => "/cf-run" }, allow_file_protocol: true)
    assert_includes argv, "ALLOW_FILE_PROTOCOL=true"
    refute_includes ChangeDocker.browserless_command("cf-change-bl-x", nil, 1, "t"), "ALLOW_FILE_PROTOCOL=true"
  end

  def test_a_page_reporting_overflow_is_an_error
    Dir.mktmpdir do |dir|
      session = FakeSession.new({ "pdf" => Base64.strict_encode64("%PDF"), "images" => { "total" => 0, "broken" => 0 }, "overflow" => "s3" })
      error = assert_raises(BrowserlessPdf::Error) { BrowserlessPdf.render(dir, session: session) }
      assert_includes error.message, "s3"
      refute File.exist?(File.join(dir, "report.pdf"))
    end
  end

  # The testcases report prints exactly as before: the defaults are today's page.
  def test_default_page_options_are_unchanged
    code = BrowserlessPdf.module_js("file:///cf-run/report.html")
    assert_includes code, 'format: "A4", landscape: true, printBackground: true,'
    assert_includes code, 'margin: { top: "12mm", right: "10mm", bottom: "12mm", left: "10mm" },'
  end

  def test_a_slide_page_prints_16_by_9_with_no_margin
    Dir.mktmpdir do |dir|
      session = FakeSession.new({ "pdf" => Base64.strict_encode64("%PDF"), "images" => { "total" => 0, "broken" => 0 } })
      BrowserlessPdf.render(dir, html_name: "deck.html", out_name: "deck.pdf", session: session,
                                 format: BrowserlessPdf::SLIDE_16_9, margin: BrowserlessPdf::ZERO_MARGIN)
      assert_includes session.code, 'width: "13.333in", height: "7.5in", printBackground: true,'
      assert_includes session.code, 'margin: { top: "0", right: "0", bottom: "0", left: "0" },'
      refute_includes session.code, "landscape"
      assert File.exist?(File.join(dir, "deck.pdf"))
    end
  end
end
