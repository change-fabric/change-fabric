# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require_relative "../scripts/change_docker"
require_relative "../scripts/explainer_render"

# The fixture deck in the real browserless container: a 16:9 PDF with one page
# per slide and no slide overflowing its box.
class ExplainerRenderDockerTest < Minitest::Test
  FIXTURES = File.expand_path("fixtures/explainer", __dir__)

  def setup
    skip "docker not available" unless ChangeDocker.available?
  end

  def test_the_fixture_deck_prints_one_16_by_9_page_per_slide
    Dir.mktmpdir do |dir|
      ExplainerSources.write(ExplainerSources.for_plan(File.join(FIXTURES, "plan")), dir)
      file = File.join(dir, "explainer.json")
      File.write(file, File.read(File.join(FIXTURES, "explainer.json")))
      out = StringIO.new
      assert_equal 0, ExplainerRender.run(file, out: dir, io: out), out.string
      pdf = File.binread(File.join(dir, "explainer.pdf"))
      assert_equal 6, pdf.scan(%r{/Type\s*/Page[^s]}).size
      assert_match(%r{/MediaBox\s*\[\s*0 0 96\d(?:\.\d+)? 540\s*\]}, pdf)
    end
  end
end
