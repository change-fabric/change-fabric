# frozen_string_literal: true

require "minitest/autorun"
require "yaml"
require_relative "../scripts/test_shards"

# Every allowlisted skip names a test that exists and says why, and none of
# them excuses a missing Docker daemon.
class SkipAllowlistTest < Minitest::Test
  REPO = File.expand_path("..", __dir__)

  def entries = YAML.safe_load_file(TestShards::ALLOWLIST)

  def test_every_entry_names_an_existing_test_and_a_reason
    refute_empty entries
    entries.each do |e|
      path = File.join(REPO, e.fetch("file"))
      assert_path_exists path
      assert_match(/def #{Regexp.escape(e.fetch('test'))}\b/, File.read(path), "#{e['file']} #{e['test']}")
      refute_empty e.fetch("reason").to_s.strip
    end
  end

  def test_no_entry_excuses_docker_being_unavailable
    entries.each { |e| refute_match(/docker (not|un)available/i, e["reason"].to_s) }
  end

  def test_allowlist_reads_file_and_test_pairs
    assert_includes TestShards.allowlist,
                    [ "test/walkthrough_pass2_docker_test.rb", "test_soak_long_mp3_timeline_stays_bounded" ]
  end
end
