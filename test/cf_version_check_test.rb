# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require_relative "../scripts/cf_version_check"

# The warn-only version check: one lookup a day, cached; a failed lookup is
# never cached; the SessionStart notice reads files only.
class CfVersionCheckTest < Minitest::Test
  T0 = Time.utc(2026, 12, 9, 12)
  TAGS = "#{'1' * 40}\trefs/tags/skills/v0.9.0\n#{'2' * 40}\trefs/tags/skills/v0.10.0\n#{'3' * 40}\trefs/tags/skills/v0.10.0^{}\n"

  def setup
    @home = Dir.mktmpdir
  end

  def teardown = FileUtils.remove_entry(@home)

  def stamp(data)
    path = CfVersionCheck.manifest_path(@home)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate(data))
  end

  def counting(text, calls)
    lambda do
      calls << 1
      text
    end
  end

  def test_the_newest_tag_is_compared_by_version_not_by_text
    assert_equal "skills/v0.10.0", CfVersionCheck.newest(TAGS)
  end

  def test_a_lookup_inside_a_day_reads_the_cache
    calls = []
    CfVersionCheck.line(home: @home, now: T0, ls_remote: counting(TAGS, calls))
    line = CfVersionCheck.line(home: @home, now: T0 + 23 * 3600, ls_remote: counting("", calls))
    assert_equal [ 1 ], calls
    assert_equal "install: unknown (latest skills/v0.10.0)", line
    assert_equal({ "latest" => "skills/v0.10.0", "checked_at" => "2026-12-09T12:00:00Z" }, JSON.parse(File.read(CfVersionCheck.cache_path(@home))))
  end

  def test_a_lookup_after_a_day_refreshes_the_cache
    CfVersionCheck.line(home: @home, now: T0, ls_remote: -> { TAGS })
    newer = "#{TAGS}#{'4' * 40}\trefs/tags/skills/v0.11.0\n"
    assert_equal "install: unknown (latest skills/v0.11.0)", CfVersionCheck.line(home: @home, now: T0 + 25 * 3600, ls_remote: -> { newer })
  end

  def test_a_failed_lookup_is_offline_and_never_cached
    assert_equal "install: unknown (latest unknown, offline)", CfVersionCheck.line(home: @home, now: T0, ls_remote: -> { })
    refute File.exist?(CfVersionCheck.cache_path(@home))
  end

  def test_a_corrupt_cache_is_looked_up_again
    FileUtils.mkdir_p(File.dirname(CfVersionCheck.cache_path(@home)))
    File.write(CfVersionCheck.cache_path(@home), "{not json")
    assert_equal "install: unknown (latest skills/v0.10.0)", CfVersionCheck.line(home: @home, now: T0, ls_remote: -> { TAGS })
  end

  def test_an_install_without_a_tag_shows_its_short_sha
    stamp("source_version" => nil, "source_sha" => "abcdef0123456789" * 2 + "abcdef01")
    assert_equal "abcdef012345", CfVersionCheck.installed(@home)
  end

  def test_a_brew_formula_version_behind_the_latest_tag_is_behind
    assert CfVersionCheck.behind?("0.9.0", "skills/v0.10.0")
  end

  def test_a_describe_past_the_latest_tag_is_not_behind
    refute CfVersionCheck.behind?("skills/v0.10.0-3-gabcdef0", "skills/v0.10.0")
  end

  def test_a_sha_only_install_is_never_called_behind
    refute CfVersionCheck.behind?("abcdef012345", "skills/v0.10.0")
  end

  def test_no_notice_without_a_cache
    stamp("source_version" => "skills/v0.9.0")
    assert_nil CfVersionCheck.behind_notice(@home)
  end
end
