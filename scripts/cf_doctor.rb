# frozen_string_literal: true

require 'json'
require 'yaml'
require 'open3'
require 'timeout'
require 'shellwords'
require_relative 'host_capabilities'
require_relative 'cf_state'
require_relative 'skill_compiler'
require_relative 'change_apps'
require_relative 'model_roles'
require_relative 'cf_version_check'
require_relative 'cf_project_identity'

# Read-only installation diagnostics. File presence is never called discovery,
# and configured hooks are never called trusted or active without host evidence.
class CfDoctor
  # `ls_remote` returns the toolkit's tag list for the version line; nil is
  # offline.
  def initialize(home: Dir.home, registry: HostCapabilities.new, xdg_config: ENV.fetch('XDG_CONFIG_HOME', nil), env: ENV,
                 ls_remote: CfVersionCheck.method(:ls_remote))
    @home, @registry, @env, @ls_remote = home, registry, env, ls_remote
    # Same fallback as Install::Paths, so doctor looks where install wrote.
    @opencode_root = File.join(xdg_config.to_s.empty? ? File.join(home, '.config') : xdg_config, 'opencode')
  end

  def report(host:, surface: 'cli', version: nil, probe: true, project: nil)
    raise ArgumentError, 'unknown host' unless SkillCompiler::HOSTS.include?(host)

    binary_version = version || (probe ? probe_version(host) : nil)
    profile = @registry.resolve(host: host, surface: surface, version: binary_version)
    root = skill_root(host)
    files = Dir.glob(File.join(root, 'cf*', 'SKILL.md'))
    issues = []
    files.each do |file|
      meta = YAML.safe_load(File.read(file).split(/^---\s*$\n?/)[1].to_s)
      issues << "invalid skill metadata: #{file}" unless meta.is_a?(Hash) && meta['name'] && meta['description']
    rescue Psych::Exception
      issues << "invalid skill YAML: #{file}"
    end
    runtime = File.join(@home, '.local/share/change-fabric/bin/cf_host_hook.rb')
    configured = adapter_configured?(host, runtime)
    advice = []
    advice << 'Host binary was not detected; installed files do not prove it is available.' unless binary_version
    advice << 'Run ruby install.rb from the toolkit checkout.' if files.empty? || !File.file?(runtime) || !configured
    drift = model_role_drift(host)
    advice << ModelRoles.drift_message(drift) unless drift.empty?
    advice << 'Use $cf-roast or /skills; /cf:roast is not a registered Codex command.' if host == 'codex'
    advice << 'Review /hooks and host feature settings. Configured does not mean trusted or active.' if host == 'codex' && configured
    advice << 'This version/surface has no verified adapter claim; run its contract and live smoke checks.' unless profile['version_status'] == 'tested'
    { 'schema_version' => 1, 'host' => host, 'surface' => surface, 'binary_version' => binary_version,
      'skills' => { 'root' => root, 'files_present' => files.length, 'host_discovery' => 'not-probed', 'issues' => issues },
      'invocation' => SkillCompiler.new(host: host).invocation('roast'),
      'adapter' => { 'configured' => configured, 'active' => 'not-probed', 'runtime_present' => File.file?(runtime) },
      'state_root' => CfState.root(home: @home), 'ruby' => RUBY_VERSION,
      'dependencies' => { 'ruby_supported' => Gem::Version.new(RUBY_VERSION) >= Gem::Version.new('3.2'),
                          'git_present' => executable?('git'), 'node_present' => executable?('node') },
      'model_roles' => { 'drift' => drift }, 'capabilities' => profile, 'install' => install_line(probe), 'change_md' => change_md(project), 'hooks_path' => (hooks_path(project) if project), 'playwright' => playwright(project), 'next_steps' => advice }
  end

  # The hooks_path check, for a checkout that tracks .githooks/pre-commit:
  # core.hooksPath must be exactly the relative `.githooks`, which git
  # resolves per worktree, so every worktree runs its own checkout's hook.
  # Unset or any other value fails. nil (nothing printed) for any project that
  # is not the change-fabric repo.
  def hooks_path(project)
    return unless File.file?(File.join(project.to_s, '.githooks', 'pre-commit'))
    return unless CfProjectIdentity.for(project).id == CfProjectIdentity::CHANGE_FABRIC_ID

    value, = Open3.capture2('git', '-C', project.to_s, 'config', '--get', 'core.hooksPath')
    value = value.strip
    problem = if value.empty? then 'core.hooksPath is unset'
    elsif value != '.githooks' then "core.hooksPath is #{value}, not .githooks"
    end
    { 'ok' => problem.nil?, 'value' => value, 'problem' => problem,
      'fix' => problem && "git -C #{project.to_s.shellescape} config core.hooksPath .githooks" }
  end

  private

  # Warn-only. Without `probe` no lookup runs: only a cached latest is shown.
  def install_line(probe)
    CfVersionCheck.line(home: @home, ls_remote: probe ? @ls_remote : -> { })
  end

  # The project's own Playwright (E8): cf pins only the browser, so the runner
  # version is whatever the repo installed. nil when there is no project or no
  # install; the lane itself fails loudly in `mode: playwright` without one.
  def playwright(project)
    return unless project

    require_relative 'change_lane_testcases_playwright'
    { 'installed_version' => ChangeLaneTestcasesPlaywright.installed_version(project) }
  end

  # Roles whose live resolution (env, user file, repo map) no longer matches the
  # installed snapshot; the fix is always to re-run install.rb.
  def model_role_drift(host)
    root = CfState.root(home: @home)
    ModelRoles.drift(host: host, env: @env, user_file: ModelRoles.default_user_file(root),
                     path: ModelRoles.default_snapshot_path(root))
  end

  # The project CHANGE.md, validated by the same check as `change_config.rb
  # doctor` (config, policy, and testcase suites). nil when there is none.
  def change_md(project)
    path = File.join(project.to_s, 'CHANGE.md')
    return unless project && File.file?(path)

    { 'path' => path, 'ok' => true, 'lines' => ChangeAppRegistry.doctor(path).lines.map(&:chomp) }
  rescue StandardError => e
    { 'path' => path, 'ok' => false, 'lines' => [ "error: #{e.message}" ] }
  end

  def executable?(name)
    ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, name)) }
  end

  def skill_root(host)
    return File.join(@opencode_root, 'skills') if host == 'opencode'

    relative = { 'claude' => '.claude/skills', 'codex' => '.agents/skills',
                 'copilot' => '.copilot/skills', 'pi' => '.pi/agent/skills' }
    File.join(@home, relative.fetch(host))
  end

  def adapter_configured?(host, runtime)
    if host == 'pi'
      return File.exist?(File.join(@home, '.pi/agent/extensions/cf-hooks'))
    elsif host == 'opencode'
      return File.file?(File.join(@opencode_root, 'plugins/cf-hooks.ts'))
    end
    relative = { 'claude' => '.claude/settings.json', 'codex' => '.codex/hooks.json', 'copilot' => '.copilot/hooks/change-fabric.json' }
    path = File.join(@home, relative.fetch(host))
    return false unless File.file?(path)

    data = JSON.parse(File.read(path))
    commands = if host == 'copilot'
      data.fetch('hooks', {}).values.flatten.filter_map { |entry| entry['bash'] if entry.is_a?(Hash) }
    else
      data.fetch('hooks', {}).values.flatten.flat_map do |group|
        group.is_a?(Hash) ? Array(group['hooks']).filter_map { |hook| hook['command'] if hook.is_a?(Hash) } : []
      end
    end
    commands.any? { |command| Shellwords.split(command)[1..2] == [ runtime, host ] }
  rescue JSON::ParserError, ArgumentError
    false
  end

  def probe_version(host)
    executable = ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).find { |dir| File.executable?(File.join(dir, host)) }
    return unless executable

    Open3.popen2e(File.join(executable, host), '--version', pgroup: true) do |input, out, wait|
      input.close
      begin
        Timeout.timeout(3) do
          text = out.read(4096).to_s
          wait.value
          text.lines.first&.strip
        end
      rescue Timeout::Error
        Process.kill('KILL', -wait.pid)
        nil
      end
    end
  end
end

# `ruby scripts/cf_doctor.rb [PROJECT]`: the hooks_path check alone, for the
# project (default: the current directory). Exit 1 on a failure; silent
# outside the change-fabric repo.
if $PROGRAM_NAME == __FILE__
  project = File.expand_path(ARGV.first || Dir.pwd)
  check = CfDoctor.new.hooks_path(project)
  # nil outside the change-fabric repo: nothing printed.
  if check && !check['ok']
    puts "hooks_path: FAIL: #{check['problem']}. Fix: #{check['fix']}"
    exit 1
  end
  puts "hooks_path: ok (#{check['value']})" if check
end
