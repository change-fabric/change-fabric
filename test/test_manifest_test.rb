# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../scripts/test_manifest"

# The inventory gate: every test file is classified, and every entry is
# consistent with its file and the lane rules.
class TestManifestTest < Minitest::Test
  REPO = File.expand_path("..", __dir__)

  def test_the_manifest_is_complete_and_consistent
    assert_equal [], TestManifest.check(REPO)
  end

  def test_files_narrow_by_lane_and_system
    container = TestManifest.files(lane: "container")
    refute_empty container
    assert(container.all? { |f| TestManifest.load.dig(File.basename(f), "lane") == "container" })
    assert_equal TestManifest.files.size, TestManifest.load.size
    both = TestManifest.files(lane: "parallel", system: "shared")
    assert_includes both, "test/test_manifest_test.rb"
  end

  def entry(**over)
    { "system" => "shared", "resources" => [ "pure" ], "lane" => "parallel", "weight_s" => 1, "covers" => [] }
      .merge(over.transform_keys(&:to_s))
  end

  def with_repo(entries, sources = {})
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "test"))
      sources.each { |name, body| File.write(File.join(root, "test", name), body) }
      File.write(File.join(root, TestManifest::PATH), entries.to_yaml)
      yield root
    end
  end

  def test_an_unlisted_test_file_fails
    with_repo({ "a_test.rb" => entry }, "a_test.rb" => "", "new_thing_test.rb" => "") do |root|
      assert_equal [ "test/new_thing_test.rb has no entry in test/manifest.yml" ], TestManifest.check(root)
    end
  end

  def test_an_entry_without_a_file_fails
    with_repo({ "gone_test.rb" => entry }) do |root|
      assert_equal [ "test/manifest.yml entry gone_test.rb has no test file" ], TestManifest.check(root)
    end
  end

  def test_unknown_system_and_resource_fail
    with_repo({ "a_test.rb" => entry(system: "misc", resources: [ "gpu" ], lane: "serial") }, "a_test.rb" => "") do |root|
      problems = TestManifest.check(root)
      assert_includes problems, 'a_test.rb: unknown system "misc"'
      assert_includes problems, "a_test.rb: unknown resource gpu"
    end
  end

  def test_a_container_call_without_docker_fails
    # Split so this file's own source does not match the container pattern.
    body = "ChangeDocker" + ".run(network: nil, image: 'x', args: [])\n"
    with_repo({ "a_test.rb" => entry(resources: [ "subprocess" ]) }, "a_test.rb" => body) do |root|
      assert_equal [ "a_test.rb: starts a container but does not declare docker" ], TestManifest.check(root)
    end
  end

  def test_a_parallel_machine_global_file_fails
    with_repo({ "a_test.rb" => entry(resources: [ "machine_global" ]) }, "a_test.rb" => "") do |root|
      assert_includes TestManifest.check(root), "a_test.rb: a parallel file cannot have the machine_global resource"
    end
  end

  def test_a_docker_file_outside_the_container_lane_fails
    with_repo({ "a_test.rb" => entry(resources: [ "docker" ], lane: "serial") }, "a_test.rb" => "") do |root|
      assert_equal [ "a_test.rb: a docker or browser file must be in the container lane" ], TestManifest.check(root)
    end
  end

  def test_a_missing_manifest_is_a_problem
    Dir.mktmpdir { |root| assert_equal [ "test/manifest.yml is missing" ], TestManifest.check(root) }
  end
end
