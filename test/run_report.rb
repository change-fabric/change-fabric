# frozen_string_literal: true

require "json"
require "minitest"

# A per-file run report. With CF_RUN_REPORT=<path> set, every test run appends
# one JSON line per test file to that path: the runs, assertions, skips by name,
# failures, errors and wall time of that file's tests, and the process id. Off
# when the variable is unset. The Rakefile loads it before any test file
# (`-rrun_report`), so a full `rake test` reports every file it loaded.
module RunReport
  ENV_VAR = "CF_RUN_REPORT"

  # Collects results by the file that defines each test method.
  class Reporter < Minitest::AbstractReporter
    def initialize(path, root: Dir.pwd)
      super()
      @path, @root, @files = path, root, {}
    end

    def record(result)
      row = (@files[file_of(result)] ||= { "runs" => 0, "assertions" => 0, "skips" => [], "failures" => 0, "errors" => 0, "wall_s" => 0.0 })
      row["runs"] += 1
      row["assertions"] += result.assertions
      row["wall_s"] += result.time
      if result.skipped?
        row["skips"] << { "name" => "#{result.klass}##{result.name}", "message" => result.failure.message }
      elsif result.error?
        row["errors"] += 1
      elsif !result.passed?
        row["failures"] += 1
      end
    end

    def report
      lines = @files.sort.map do |file, row|
        JSON.generate({ "file" => file, **row, "wall_s" => row["wall_s"].round(3), "pid" => Process.pid }) << "\n"
      end
      File.open(@path, "a") { |io| io.write(lines.join) } unless lines.empty?
    end

    private

    def file_of(result)
      file = result.source_location&.first.to_s
      file.start_with?("#{@root}/") ? file.delete_prefix("#{@root}/") : file
    end
  end

  def self.minitest_plugin_init(_options)
    path = ENV.fetch(ENV_VAR, "")
    Minitest.reporter << Reporter.new(path) unless path.empty?
  end
end

Minitest.register_plugin(RunReport)
