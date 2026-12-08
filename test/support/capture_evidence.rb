# frozen_string_literal: true

require "digest"
require "fileutils"
require "tmpdir"

# The frame-determinism tests compare two captures that live in a temp dir the
# test deletes, so a rare mismatch left nothing to study. On a mismatch this
# copies each differing frame pair somewhere that survives and names the place
# in the failure message.
module CaptureEvidence
  # A lazy assertion message: nothing is hashed or copied unless the test fails.
  def frames_evidence(root, label)
    lambda do
      pairs = %w[run-0 run-1].map { |run| Dir[File.join(root, run, "*.png")].sort }
      differing = pairs[0].zip(pairs[1]).reject { |a, b| b && Digest::SHA256.file(a) == Digest::SHA256.file(b) }
      next label if differing.empty?

      keep = File.join(Dir.tmpdir, "cf-capture-flake-#{Time.now.strftime('%Y%m%dT%H%M%S')}-#{Process.pid}")
      differing.flatten.compact.each do |frame|
        dest = File.join(keep, File.basename(File.dirname(frame)))
        FileUtils.mkdir_p(dest)
        FileUtils.cp(frame, dest)
      end
      "#{label}; #{differing.size} differing frame pair(s) kept in #{keep}"
    end
  end
end
