# frozen_string_literal: true

require "minitest"
require_relative "../scripts/test_manifest"

# Preloaded by scripts/test_run.rb and the Rakefile. Before each test it sets
# CF_TEST_CAPS to the resources test/manifest.yml declares for the file the
# test class is defined in, so the test and every subprocess it starts carry
# them; ChangeDocker raises UndeclaredResource when a file without docker
# reaches a container. The manifest is the one beside the file (its
# test/manifest.yml), so a fixture repo with its own manifest is checked the
# same way. A class defined outside a test/ dir, or a file with no entry,
# keeps whatever CF_TEST_CAPS the process already had. The prior value comes
# back after the test.
module TestCaps
  @by_dir = {}

  def self.caps_in(dir)
    @by_dir[dir] ||= TestManifest.load(File.dirname(dir)).transform_values { |entry| TestManifest.caps(entry) }
  rescue TestManifest::Invalid, Psych::Exception
    @by_dir[dir] = {}
  end

  def self.source_file(test)
    location = Object.const_source_location(test.class.name.to_s) if test.class.name
    location ||= test.method(test.name).source_location if test.respond_to?(test.name)
    location&.first
  end

  def self.for(test)
    file = source_file(test)
    return unless file

    dir = File.dirname(File.expand_path(file))
    caps_in(dir)[File.basename(file)] if File.basename(dir) == "test"
  end

  # Prepended to Minitest::Test.
  module PerTest
    def before_setup
      @cf_prior_caps = ENV.fetch("CF_TEST_CAPS", nil)
      caps = TestCaps.for(self)
      ENV["CF_TEST_CAPS"] = caps if caps
      super
    end

    def after_teardown
      super
    ensure
      ENV["CF_TEST_CAPS"] = @cf_prior_caps
    end
  end
end

Minitest::Test.prepend(TestCaps::PerTest)
