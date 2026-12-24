# frozen_string_literal: true

require_relative "test_helpers"
require "json"
require_relative "../scripts/test_baseline"

# A baseline record keeps the resource gate wait and the suite lock wait as
# two fields, carries the per-file report, and never overwrites a run.
class TestBaselineTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def setup
    @dir = Dir.mktmpdir
    @prev = ENV.fetch("CF_BASELINE_DIR", nil)
    ENV["CF_BASELINE_DIR"] = @dir
  end

  def teardown
    ENV["CF_BASELINE_DIR"] = @prev
    FileUtils.remove_entry(@dir)
  end

  def baseline
    lock = lambda do |root:, &block|
      assert_equal ROOT, root
      sleep 0.05
      block.call
    end
    suite = lambda do |env|
      File.write(env.fetch("CF_RUN_REPORT"), JSON.generate({ "file" => "test/a_test.rb", "runs" => 2 }) + "\n")
      true
    end
    path = nil
    capture_io { path = TestBaseline.run(ROOT, gate: ->(_root) { [ 1.5, 0 ] }, lock: lock, suite: suite) }
    JSON.parse(File.read(path)).merge("path" => path)
  end

  def test_gate_wait_and_lock_wait_are_separate_fields
    record = baseline
    assert_equal 1.5, record["gate_wait_s"]
    assert_equal 0, record["gate_exit"]
    assert_operator record["lock_wait_s"], :<, 1.5
    assert record["passed"]
    assert_equal [ { "file" => "test/a_test.rb", "runs" => 2 } ], record["files"]
    %w[head tree ruby minitest os arch cpus wall_s].each { |key| assert record.key?(key), key }
  end

  def test_a_second_run_at_the_same_head_gets_the_next_number
    first, second = baseline["path"], baseline["path"]
    assert_match(/-1\.json\z/, first)
    assert_match(/-2\.json\z/, second)
  end

  # A hung provenance command (a stalled Docker daemon) must not stall the run.
  def test_a_provenance_read_that_hangs_is_killed_and_recorded_as_nil
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_nil TestBaseline.capture("sleep", "30", chdir: ROOT, timeout: 0.5)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
    assert_equal "ok", TestBaseline.capture("echo", "ok", chdir: ROOT)
  end
end
