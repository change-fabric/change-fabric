# frozen_string_literal: true

require 'yaml'

# Loads and checks test/manifest.yml, the one inventory of the test suite:
# every test/*_test.rb with its system, resources, lane, weight and covered
# sources. The field meanings and lane rules live in the manifest's header.
# check(root) is the inventory gate test/test_manifest_test.rb runs, so a new
# test file without an entry, or an entry whose lane its resources forbid,
# fails the suite.
module TestManifest
  module_function

  ROOT = File.expand_path('..', __dir__)
  PATH = 'test/manifest.yml'
  GLOB = 'test/*_test.rb'
  SYSTEMS = %w[guards approval grants critic capture installer schema compute shared].freeze
  RESOURCES = %w[pure subprocess network docker browser machine_global].freeze
  LANES = %w[parallel serial container].freeze
  ENV_SKIPS = %w[node].freeze
  REQUIRED = %w[system resources lane weight_s covers].freeze
  OPTIONAL = %w[env_skip note].freeze
  # Source text that starts a container. A file matching it must declare docker.
  CONTAINER_CALL = /ChangeDocker\.(run|run_command|with_browserless)\b|\bdocker (run|create)\b/
  CONTAINER_RESOURCES = %w[docker browser].freeze
  PARALLEL_RESOURCES = %w[pure subprocess].freeze

  class Invalid < StandardError; end

  # The manifest as { 'x_test.rb' => entry }. Raises Invalid when the file is
  # missing or is not a mapping of mappings.
  def load(root = ROOT)
    path = File.join(root, PATH)
    raise Invalid, "#{PATH} is missing" unless File.file?(path)

    data = YAML.safe_load_file(path) || {}
    raise Invalid, "#{PATH} must map file names to entries" unless data.is_a?(Hash) && data.values.all?(Hash)

    data
  end

  # Test file paths (test/x_test.rb), sorted, narrowed by lane and system.
  def files(lane: nil, system: nil, root: ROOT)
    load(root).select { |_, e| (lane.nil? || e['lane'] == lane) && (system.nil? || e['system'] == system) }
              .keys.map { |name| "test/#{name}" }.sort
  end

  # Seconds a file costs, for the shard split. A file with no entry gets
  # UNMEASURED, so a new file still lands in some shard.
  UNMEASURED = 30

  def weights(root = ROOT)
    load(root).to_h { |name, e| [ "test/#{name}", e['weight_s'].to_f ] }
  end

  # Comma list of a file's declared resources, the value of CF_TEST_CAPS.
  def caps(entry) = Array(entry['resources']).join(',')

  # Every problem with the manifest against the tree; empty means it is
  # complete and consistent.
  def check(root = ROOT)
    data = load(root)
    on_disk = Dir.chdir(root) { Dir[GLOB].map { |f| File.basename(f) } }
    problems = (on_disk - data.keys).sort.map { |name| "test/#{name} has no entry in #{PATH}" }
    problems += (data.keys - on_disk).sort.map { |name| "#{PATH} entry #{name} has no test file" }
    data.sort.each { |name, entry| problems.concat(entry_problems(root, name, entry)) }
    problems
  rescue Invalid, Psych::Exception => e
    [ e.message ]
  end

  def entry_problems(root, name, entry)
    problems = []
    missing = REQUIRED - entry.keys
    problems << "#{name}: missing #{missing.join(', ')}" unless missing.empty?
    unknown = entry.keys - REQUIRED - OPTIONAL
    problems << "#{name}: unknown field #{unknown.join(', ')}" unless unknown.empty?
    problems << "#{name}: unknown system #{entry['system'].inspect}" unless SYSTEMS.include?(entry['system'])
    problems << "#{name}: unknown lane #{entry['lane'].inspect}" unless LANES.include?(entry['lane'])
    problems.concat(resource_problems(name, entry))
    problems << "#{name}: weight_s must be a positive number" unless entry['weight_s'].is_a?(Numeric) && entry['weight_s'].positive?
    problems << "#{name}: covers must be a list" unless entry['covers'].is_a?(Array)
    bad_skip = Array(entry['env_skip']) - ENV_SKIPS
    problems << "#{name}: unknown env_skip #{bad_skip.join(', ')}" unless bad_skip.empty?
    problems.concat(source_problems(root, name, entry))
  end

  def resource_problems(name, entry)
    resources = entry['resources']
    return [ "#{name}: resources must be a non-empty list" ] unless resources.is_a?(Array) && !resources.empty?

    problems = []
    unknown = resources - RESOURCES
    problems << "#{name}: unknown resource #{unknown.join(', ')}" unless unknown.empty?
    problems << "#{name}: pure cannot be listed with other resources" if resources.include?('pure') && resources.size > 1
    lane = entry['lane']
    if lane == 'parallel' && resources.include?('machine_global')
      problems << "#{name}: a parallel file cannot have the machine_global resource"
    end
    if lane == 'parallel' && !(resources - PARALLEL_RESOURCES).empty?
      problems << "#{name}: only pure or subprocess files may be parallel"
    end
    if lane != 'container' && !(resources & CONTAINER_RESOURCES).empty?
      problems << "#{name}: a docker or browser file must be in the container lane"
    end
    problems
  end

  def source_problems(root, name, entry)
    path = File.join(root, 'test', name)
    return [] unless File.file?(path)
    return [] if Array(entry['resources']).include?('docker') || !File.read(path).match?(CONTAINER_CALL)

    [ "#{name}: starts a container but does not declare docker" ]
  end
end

if $PROGRAM_NAME == __FILE__
  problems = TestManifest.check(Dir.pwd)
  problems.each { |p| warn "test manifest: #{p}" }
  puts "test manifest: #{TestManifest.load.size} files, consistent" if problems.empty?
  exit(problems.empty? ? 0 : 1)
end
