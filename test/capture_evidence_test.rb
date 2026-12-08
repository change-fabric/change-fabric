# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/capture_evidence"

class CaptureEvidenceTest < Minitest::Test
  include CaptureEvidence

  def write(root, run, name, bytes)
    FileUtils.mkdir_p(File.join(root, run))
    File.write(File.join(root, run, name), bytes)
  end

  def test_differing_frame_pairs_are_kept_and_named_in_the_message
    Dir.mktmpdir do |root|
      write(root, "run-0", "000001.png", "a")
      write(root, "run-1", "000001.png", "b")
      write(root, "run-0", "000002.png", "same")
      write(root, "run-1", "000002.png", "same")
      message = frames_evidence(root, "frames differ").call
      keep = message[/kept in (.+)\z/, 1]
      assert_match(/\Aframes differ; 1 differing frame pair/, message)
      assert_equal %w[run-0/000001.png run-1/000001.png], Dir.glob("*/*.png", base: keep).sort
    ensure
      FileUtils.rm_rf(keep) if keep
    end
  end

  def test_identical_captures_keep_nothing
    Dir.mktmpdir do |root|
      %w[run-0 run-1].each { |run| write(root, run, "000001.png", "same") }
      assert_equal "frames differ", frames_evidence(root, "frames differ").call
    end
  end
end
