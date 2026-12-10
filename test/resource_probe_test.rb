# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"
require_relative "../scripts/resource_probe"

class ResourceProbeTest < Minitest::Test
  RP = ResourceProbe

  # Returns scripted run results; never starts a process.
  class FakeRunner
    attr_reader :calls

    def initialize(*results)
      @results = results
      @calls = []
    end

    def run(argv, root:, cwd:, env: {}, docker: nil)
      @calls << { argv: argv, root: root, cwd: cwd, env: env, docker: docker }
      @results.length > 1 ? @results.shift : @results.first
    end
  end

  def ok(rss: 500, disk: 1.0, dmem: 0, ddisk: 0.0, samples: 3) =
    { exit: 0, signal: nil, peak_rss_mb: rss, disk_delta_gb: disk, docker_mem_peak_mb: dmem, docker_disk_delta_gb: ddisk, samples: samples }

  def setup
    @home = File.realpath(Dir.mktmpdir("probe-home"))
    @root = File.realpath(Dir.mktmpdir("probe-repo"))
    @ident = CfProjectIdentity.for(@root)
    @store = RP::Store.new(slug: @ident.slug, home: @home)
    @clock = 1_000_000
  end

  def teardown
    FileUtils.rm_rf([ @home, @root ])
  end

  def probe_with(runner) = RP::Probe.new(root: @root, store: @store, runner: runner, now: -> { @clock })

  def test_probe_writes_the_exact_profile_format_the_gate_reads
    probe_with(FakeRunner.new(ok)).probe("rake_test", %w[bundle exec rake test], cwd: @root)
    entry = ResourceGate.load_profile(@root, home: @home)["rake_test"]
    assert_equal 500, entry["peak_rss_mb"]
    assert_equal 1.0, entry["disk_delta_gb"]
    assert_equal %w[bundle exec rake test], entry["command"]
    assert_equal ".", entry["cwd"]
    assert entry["lower_bound"]
    assert_equal 1_000_000, entry["updated_at_epoch"]
    assert_equal "ops", JSON.parse(File.read(@store.path)).keys.last
  end

  def test_gate_treats_fresh_profile_op_as_non_provisional_and_changed_fingerprint_as_stale
    probe_with(FakeRunner.new(ok)).probe("build", %w[make], cwd: @root)
    assert_nil ResourceGate.load_profile(@root, home: @home)["build"]["stale"]
    File.write(File.join(@root, "Gemfile.lock"), "changed")
    assert_equal true, ResourceGate.load_profile(@root, home: @home)["build"]["stale"]
  end

  def test_fingerprint_tracks_lockfiles_dockerfiles_and_change_block_only
    base = ResourceFingerprint.compute(@root)
    File.write(File.join(@root, "README.md"), "x")
    assert_equal base, ResourceFingerprint.compute(@root)
    File.write(File.join(@root, "Dockerfile"), "FROM x")
    refute_equal base, ResourceFingerprint.compute(@root)
    one = ResourceFingerprint.compute(@root)
    File.write(File.join(@root, "CHANGE.md"), "title\nboot:\n  up: a\nlanes:\n  k6: {}\nother: 1\n")
    two = ResourceFingerprint.compute(@root)
    refute_equal one, two
    File.write(File.join(@root, "CHANGE.md"), "title changed\nboot:\n  up: a\nlanes:\n  k6: {}\nother: 2\n")
    assert_equal two, ResourceFingerprint.compute(@root)
    File.write(File.join(@root, "CHANGE.md"), "boot:\n  up: b\nlanes:\n  k6: {}\n")
    refute_equal two, ResourceFingerprint.compute(@root)
  end

  def test_ops_keep_independent_fingerprint_and_timestamp
    probe_with(FakeRunner.new(ok)).probe("a", %w[true], cwd: @root)
    File.write(File.join(@root, "package-lock.json"), "{}")
    @clock += 100
    probe_with(FakeRunner.new(ok)).probe("b", %w[true], cwd: @root)
    ops = @store.ops
    refute_equal ops["a"]["fingerprint"], ops["b"]["fingerprint"]
    assert_equal 1_000_000, ops["a"]["updated_at_epoch"]
    assert_equal 1_000_100, ops["b"]["updated_at_epoch"]
  end

  def test_peak_more_than_25_percent_over_raises_immediately
    probe_with(FakeRunner.new(ok(rss: 1000))).probe("t", %w[true], cwd: @root)
    probe_with(FakeRunner.new(ok(rss: 1300))).probe("t", %w[true], cwd: @root)
    assert_equal 1300, @store.ops["t"]["peak_rss_mb"]
  end

  def test_lower_or_slightly_higher_peaks_decay_slowly
    probe_with(FakeRunner.new(ok(rss: 1000))).probe("t", %w[true], cwd: @root)
    probe_with(FakeRunner.new(ok(rss: 100))).probe("t", %w[true], cwd: @root)
    assert_equal 900, @store.ops["t"]["peak_rss_mb"]
    probe_with(FakeRunner.new(ok(rss: 1100))).probe("t", %w[true], cwd: @root)
    assert_equal 1100, @store.ops["t"]["peak_rss_mb"], "within 25% takes the larger of new and decayed"
    assert_equal 1250.0, RP::Drift.blend(1000.0, 1250.0)
    assert_equal 1251.0, RP::Drift.blend(1000.0, 1251.0)
  end

  def test_drift_applies_to_docker_and_disk_fields
    probe_with(FakeRunner.new(ok(dmem: 1000, ddisk: 2.0, disk: 4.0))).probe("d", %w[docker build .], cwd: @root)
    probe_with(FakeRunner.new(ok(dmem: 2000, ddisk: 0.0, disk: 0.0))).probe("d", %w[docker build .], cwd: @root)
    e = @store.ops["d"]
    assert_equal 2000, e["docker_mem_peak_mb"]
    assert_equal 1.8, e["docker_disk_delta_gb"]
    assert_equal 3.6, e["disk_delta_gb"]
  end

  def test_failed_and_signaled_runs_record_nothing_and_pass_status_through
    failed = probe_with(FakeRunner.new(ok.merge(exit: 3))).probe("t", %w[false], cwd: @root)
    assert_equal 3, failed.exit_code
    killed = probe_with(FakeRunner.new(ok.merge(exit: nil, signal: "TERM"))).probe("t", %w[x], cwd: @root)
    assert_equal "TERM", killed.signal
    assert_empty @store.ops
  end

  def test_staleness_by_ttl_and_fingerprint
    entry = { "fingerprint" => "abc", "updated_at_epoch" => 1000 }
    ttl = 30 * 86_400
    assert_nil RP.staleness(entry, "abc", now: 1000 + ttl, ttl_seconds: ttl)
    assert_equal "older than TTL", RP.staleness(entry, "abc", now: 1001 + ttl, ttl_seconds: ttl)
    assert_equal "fingerprint changed", RP.staleness(entry, "zzz", now: 1000, ttl_seconds: ttl)
  end

  def test_stale_op_gets_the_stale_headroom_in_the_gate
    probe_with(FakeRunner.new(ok(rss: 4000))).probe("t", %w[true], cwd: @root)
    File.write(File.join(@root, "Gemfile.lock"), "new")
    entry = ResourceGate.load_profile(@root, home: @home)["t"]
    floors = ResourceGate::Floors.new(platform: "linux", repo_file: ResourceGate.defaults_file, user_file: nil, env: {})
    mem = Struct.new(:read).new({ available_mb: 20_000, total_mb: 16_000, pressure_normal: nil })
    disk = Struct.new(:free_gb_value) { def free_gb(_) = free_gb_value }.new(100.0)
    gate = ResourceGate::Gate.new(project: @root, floors: floors, mem: mem, disk: disk, profile: { "t" => entry }, now: Time.at(1_000_100), platform: "linux")
    result = gate.check(batches: [ [ { op: "t", count: 1 } ] ])
    assert_equal 6000, result.json[:need][:ram_mb], "stale headroom 1.5"
    refute result.json[:provisional]
    mixed = gate.check(batches: [ [ { op: "t", count: 1 }, { op: "unmeasured", count: 1 } ] ])
    assert mixed.json[:provisional]
  end

  def test_fresh_op_gets_fresh_headroom_and_ttl_expiry_makes_it_stale
    probe_with(FakeRunner.new(ok(rss: 4000))).probe("t", %w[true], cwd: @root)
    entry = ResourceGate.load_profile(@root, home: @home)["t"]
    floors = ResourceGate::Floors.new(platform: "linux", repo_file: ResourceGate.defaults_file, user_file: nil, env: {})
    mem = Struct.new(:read).new({ available_mb: 20_000, total_mb: 16_000, pressure_normal: nil })
    disk = Struct.new(:v) { def free_gb(_) = v }.new(100.0)
    at = ->(t) { ResourceGate::Gate.new(project: @root, floors: floors, mem: mem, disk: disk, profile: { "t" => entry }, now: Time.at(t), platform: "linux") }
    batch = [ [ { op: "t", count: 1 } ] ]
    assert_equal 5000, at.call(1_000_100).check(batches: batch).json[:need][:ram_mb]
    assert_equal 6000, at.call(1_000_000 + (31 * 86_400)).check(batches: batch).json[:need][:ram_mb]
  end

  def test_storage_rule_strips_absolute_paths_env_values_and_secrets
    secret = "sk-abcdefghijklmnopqrstuvwxyz0123456789"
    argv = [ "#{@root}/bin/run", "--config=#{@root}/conf/a.yml", "/etc/passwd", "~/private/file", "API_KEY=hunter2hunter2",
             "--token", "tok-value-plain", "--password=abc", secret, "--ok=1", "plain" ]
    sub = File.join(@root, "sub")
    FileUtils.mkdir_p(sub)
    probe_with(FakeRunner.new(ok)).probe("leaky", argv, cwd: sub)
    raw = File.read(@store.path)
    [ @root, @home, "/etc/passwd", "private/file", "hunter2", "tok-value-plain", "abc\"", secret, Dir.home ].each do |bad|
      refute_includes raw, bad, "stored profile leaked #{bad}"
    end
    entry = JSON.parse(raw)["ops"]["leaky"]
    assert_equal "../bin/run", entry["command"][0], "relative to the recorded cwd, so replay resolves it"
    assert_equal "--config=../conf/a.yml", entry["command"][1]
    assert_equal "sub", entry["cwd"]
    assert entry["command_redacted"]
    assert_equal "plain", entry["command"].last
    assert_equal "--ok=1", entry["command"][-2]
  end

  def test_env_values_of_the_probe_itself_are_never_stored
    probe_with(FakeRunner.new(ok)).probe("t", %w[true], cwd: @root)
    assert_equal %w[version ops], JSON.parse(File.read(@store.path)).keys
    refute_includes File.read(@store.path), "CF_PROBE_ACTIVE"
  end

  def test_inline_scripts_are_never_stored_verbatim
    probe_with(FakeRunner.new(ok)).probe("shell", [ "sh", "-c", "curl --token secret-example-value https://example.invalid" ], cwd: @root)
    probe_with(FakeRunner.new(ok)).probe("rb", [ "ruby", "-e", "puts ENV['X']" ], cwd: @root)
    raw = File.read(@store.path)
    refute_includes raw, "secret-example-value"
    refute_includes raw, "puts ENV"
    assert_equal [ "sh", "-c", "<script>" ], @store.ops["shell"]["command"]
    assert @store.ops["shell"]["command_redacted"]
    assert @store.ops["rb"]["command_redacted"]
  end

  def test_url_credentials_are_redacted_and_the_command_is_not_replayable
    argv = [ "git", "clone", "https://alice:secret-example-value@example.invalid/repo.git", "--origin-url=ssh://bob:pw123@host/x", "https://example.invalid/ok" ]
    probe_with(FakeRunner.new(ok)).probe("clone", argv, cwd: @root)
    raw = File.read(@store.path)
    %w[secret-example-value alice pw123 bob].each { |bad| refute_includes raw, bad }
    entry = @store.ops["clone"]
    assert_equal "https://<redacted>@example.invalid/repo.git", entry["command"][2]
    assert_equal "--origin-url=ssh://<redacted>@host/x", entry["command"][3]
    assert_equal "https://example.invalid/ok", entry["command"][4]
    assert entry["command_redacted"]
  end

  def test_header_and_free_text_arguments_are_redacted
    argv = [ "curl", "-H", "Authorization: Bearer secret-example-value", "--header=X-Api-Key: abc123", "--data", "token=hunter2", "-fsS", "--label=ok-value" ]
    probe_with(FakeRunner.new(ok)).probe("fetch", argv, cwd: @root)
    raw = File.read(@store.path)
    %w[secret-example-value abc123 hunter2 Bearer].each { |bad| refute_includes raw, bad }
    entry = @store.ops["fetch"]
    assert_equal [ "curl", "-H", "<redacted>", "--header=<redacted>", "--data", "token=<redacted>", "-fsS", "--label=ok-value" ], entry["command"]
    assert entry["command_redacted"]
  end

  def test_basic_auth_flags_are_redacted
    argv = [ "curl", "-u", "alice:hunter2", "--proxy-user=bob:pw456", "-ucarol:pw789", "--user", "dave:pw000", "https://example.invalid" ]
    probe_with(FakeRunner.new(ok)).probe("auth", argv, cwd: @root)
    raw = File.read(@store.path)
    %w[hunter2 pw456 pw789 pw000 alice carol dave].each { |bad| refute_includes raw, bad }
    assert_equal [ "curl", "-u", "<redacted>", "--proxy-user=<redacted>", "<redacted>", "--user", "<redacted>", "https://example.invalid" ],
                 @store.ops["auth"]["command"]
    assert @store.ops["auth"]["command_redacted"]
  end

  def test_nested_probe_runs_the_command_in_the_requested_project_dir
    sub = File.join(@root, "sub")
    FileUtils.mkdir_p(sub)
    out = File.join(@root, "cwd.txt")
    out_s = StringIO.new
    code = RP.run([ "--project", sub, "probe", "t", "--", RbConfig.ruby, "-e", "File.write(ARGV[0], Dir.pwd)", out ],
                  env: { "CF_PROBE_ACTIVE" => "1" }, out: out_s, err: StringIO.new, home: @home)
    assert_equal 0, code
    assert_equal File.realpath(sub), File.realpath(File.read(out))
  end

  def test_repo_executable_is_recorded_so_replay_resolves_it
    tool = File.join(@root, "my-probe-tool")
    File.write(tool, "#!/bin/sh\nexit 0\n")
    File.chmod(0o755, tool)
    sub = File.join(@root, "pkg")
    FileUtils.mkdir_p(sub)
    File.write(File.join(sub, "data.txt"), "x")
    probe_with(FakeRunner.new(ok)).probe("tool", [ tool, File.join(sub, "data.txt") ], cwd: sub)
    entry = @store.ops["tool"]
    assert_equal [ "../my-probe-tool", "./data.txt" ], entry["command"]
    refute entry["command_redacted"]
    res = RP::Runner.new(tree: Struct.new(:x) { def rss_mb(_) = 1.0 }.new, disk: Struct.new(:x) { def read(_) = { free_gb: 1.0, used_gb: 1.0 } }.new,
                         interval: 0.05).run(entry["command"], root: @root, cwd: File.join(@root, entry["cwd"]))
    assert_equal 0, res[:exit], "replayed from the recorded cwd the executable resolves"
    top = probe_with(FakeRunner.new(ok))
    top.probe("top", [ tool ], cwd: @root)
    assert_equal [ "./my-probe-tool" ], @store.ops["top"]["command"]
  end

  def test_worktree_probe_uses_the_checkout_root_not_the_main_checkout
    main = File.realpath(Dir.mktmpdir("probe-main"))
    wt = File.join(File.realpath(Dir.mktmpdir("probe-wt-parent")), "wt")
    git = ->(*a) { system("git", "-C", main, *a, out: File::NULL, err: File::NULL) || flunk("git #{a.join(' ')} failed") }
    git.call("init", "-q")
    git.call("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty", "-m", "x")
    git.call("worktree", "add", "-q", wt)
    File.write(File.join(wt, "Gemfile.lock"), "worktree only")
    ident = RP.identity(wt)
    assert_equal File.realpath(wt), ident.root
    assert_equal CfProjectIdentity.for(main).slug, ident.slug, "the store key stays shared"
    refute_equal ResourceFingerprint.compute(main), ResourceFingerprint.compute(ident.root)
    sub = File.join(wt, "app")
    FileUtils.mkdir_p(sub)
    RP::Probe.new(root: ident.root, store: RP::Store.new(slug: ident.slug, home: @home), runner: FakeRunner.new(ok)).probe("w", %w[true], cwd: sub)
    assert_equal "app", RP::Store.new(slug: ident.slug, home: @home).ops["w"]["cwd"]
  ensure
    FileUtils.rm_rf([ main, File.dirname(wt.to_s) ])
  end

  def test_gate_staleness_follows_the_worktree_checkout
    main = File.realpath(Dir.mktmpdir("probe-main"))
    wt = File.join(File.realpath(Dir.mktmpdir("probe-wt-parent")), "wt")
    git = ->(*a) { system("git", "-C", main, *a, out: File::NULL, err: File::NULL) || flunk("git failed") }
    git.call("init", "-q")
    git.call("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty", "-m", "x")
    git.call("worktree", "add", "-q", wt)
    ident = RP.identity(wt)
    RP::Probe.new(root: ident.root, store: RP::Store.new(slug: ident.slug, home: @home), runner: FakeRunner.new(ok)).probe("w", %w[true], cwd: wt)
    assert_nil ResourceGate.load_profile(wt, home: @home)["w"]["stale"]
    File.write(File.join(wt, "Gemfile.lock"), "changed in the worktree")
    assert_equal true, ResourceGate.load_profile(wt, home: @home)["w"]["stale"]
  ensure
    FileUtils.rm_rf([ main, File.dirname(wt.to_s) ])
  end

  def test_benchmark_keeps_sampling_docker_for_ops_that_measured_it
    probe_with(FakeRunner.new(ok(dmem: 500))).probe("compose_up", %w[sh run.sh], cwd: @root)
    probe_with(FakeRunner.new(ok)).probe("plain", %w[true], cwd: @root)
    runner = FakeRunner.new(ok(dmem: 500))
    cli(%w[benchmark compose_up plain], runner: runner)
    assert_kind_of RP::DockerSampler, runner.calls[0][:docker]
    assert_nil runner.calls[1][:docker]
  end

  def test_probe_chooses_docker_sampler_from_the_command
    runner = FakeRunner.new(ok)
    probe_with(runner).probe("build", %w[docker build .], cwd: @root)
    probe_with(runner).probe("rake_test", %w[rake test], cwd: @root)
    assert_kind_of RP::DockerSampler, runner.calls[0][:docker]
    assert_nil runner.calls[1][:docker]
  end

  def test_fingerprint_covers_nested_dependency_files_but_not_vendored_trees
    base = ResourceFingerprint.compute(@root)
    FileUtils.mkdir_p(File.join(@root, "site"))
    File.write(File.join(@root, "site", "package-lock.json"), "{}")
    nested = ResourceFingerprint.compute(@root)
    refute_equal base, nested
    File.write(File.join(@root, "site", "package-lock.json"), "{\"v\":2}")
    refute_equal nested, ResourceFingerprint.compute(@root)
    FileUtils.mkdir_p(File.join(@root, "site", "node_modules", "dep"))
    File.write(File.join(@root, "site", "node_modules", "dep", "package-lock.json"), "x")
    FileUtils.mkdir_p(File.join(@root, "other", ".git"))
    File.write(File.join(@root, "other", "Gemfile.lock"), "another checkout")
    assert_equal ResourceFingerprint.compute(@root), ResourceFingerprint.compute(@root)
    File.write(File.join(@root, "site", "node_modules", "dep", "package-lock.json"), "y")
    File.write(File.join(@root, "other", "Gemfile.lock"), "changed")
    File.write(File.join(@root, "site", "Dockerfile.dev"), "FROM x")
    with_docker = ResourceFingerprint.compute(@root)
    refute_equal nested, with_docker
    File.write(File.join(@root, "site", "node_modules", "dep", "package-lock.json"), "z")
    assert_equal with_docker, ResourceFingerprint.compute(@root)
  end

  def test_cwd_outside_the_repo_is_stored_as_dot
    outside = File.realpath(Dir.mktmpdir("probe-out"))
    probe_with(FakeRunner.new(ok)).probe("t", %w[true], cwd: outside)
    assert_equal ".", @store.ops["t"]["cwd"]
  ensure
    FileUtils.rm_rf(outside)
  end

  def test_concurrent_writers_never_lose_an_op
    threads = 8.times.map do |i|
      Thread.new { probe_with(FakeRunner.new(ok(rss: 100 + i))).probe("op#{i}", %w[true], cwd: @root) }
    end
    threads.each(&:join)
    assert_equal 8, @store.ops.length
    assert_equal [], Dir.glob("#{@store.path}.*.tmp")
  end

  def test_corrupt_profile_reads_as_empty_and_is_replaced
    FileUtils.mkdir_p(File.dirname(@store.path))
    File.write(@store.path, "{not json")
    probe_with(FakeRunner.new(ok)).probe("t", %w[true], cwd: @root)
    assert_equal [ "t" ], @store.ops.keys
  end

  def test_tree_sampler_sums_descendants_only
    ps = "  10 1 1024\n  11 10 2048\n  12 11 1024\n  20 1 99999\n"
    sampler = RP::TreeSampler.new(runner: ->(*) { ps })
    assert_in_delta 4.0, sampler.rss_mb(10), 0.001
    assert_in_delta 1.0, sampler.rss_mb(12), 0.001
  end

  def test_tree_sampler_lists_descendants_without_the_root
    ps = "  10 1 1\n  11 10 1\n  12 11 1\n  20 1 1\n"
    assert_equal [ 11, 12 ], RP::TreeSampler.new(runner: ->(*) { ps }).descendants(10).sort
  end

  def test_child_stays_in_the_callers_process_group_so_terminal_input_works
    out = File.join(@root, "pgrp.txt")
    tree = Struct.new(:x) { def rss_mb(_) = 1.0 }.new
    disk = Struct.new(:x) { def read(_) = { free_gb: 1.0, used_gb: 1.0 } }.new
    RP::Runner.new(tree: tree, disk: disk, interval: 0.05)
              .run([ RbConfig.ruby, "-e", "File.write(ARGV[0], Process.getpgrp)", out ], root: @root, cwd: @root)
    assert_equal Process.getpgrp, File.read(out).to_i
  end

  def test_disk_sampler_reads_df_and_du
    out = { "df" => "Filesystem 1024-blocks Used Available Capacity\n/dev/x 100 1 1048576 1%\n", "du" => "2097152\t/repo\n" }
    r = RP::DiskSampler.new(runner: ->(cmd, *) { out.fetch(cmd) }).read("/repo")
    assert_in_delta 1.0, r[:free_gb], 0.001
    assert_in_delta 2.0, r[:used_gb], 0.001
  end

  def test_docker_sampler_sums_stats_and_system_df
    rows = {
      "stats" => %({"MemUsage":"512MiB / 8GiB"}\n{"MemUsage":"1GiB / 8GiB"}\n),
      "system" => %({"Type":"Images","Size":"2GB"}\n{"Type":"Containers","Size":"9GB"}\n{"Type":"Build Cache","Size":"1GB"}\n)
    }
    d = RP::DockerSampler.new(runner: ->(_docker, sub, *) { rows.fetch(sub) })
    assert_in_delta 1536.0, d.mem_mb, 0.01
    assert_in_delta 3.0, d.disk_gb, 0.01
    broken = RP::DockerSampler.new(runner: ->(*) { raise Errno::ENOENT })
    assert_equal 0.0, broken.mem_mb
    assert_equal 0.0, broken.disk_gb
  end

  def test_docker_sampler_used_only_for_docker_ops
    assert_nil RP.docker_sampler("rake_test", %w[bundle exec rake test])
    assert_kind_of RP::DockerSampler, RP.docker_sampler("compose_up", %w[sh -c x])
    assert_kind_of RP::DockerSampler, RP.docker_sampler("build", %w[docker build .])
  end

  def test_runner_measures_with_injected_samplers_and_passes_exit_status
    tree = Struct.new(:peak) { def rss_mb(_) = peak }.new(321.4)
    disk = Class.new do
      def initialize = @n = 0

      def read(_)
        @n += 1
        @n == 1 ? { free_gb: 50.0, used_gb: 1.0 } : { free_gb: 48.5, used_gb: 1.2 }
      end
    end.new
    docker = Class.new do
      def initialize = @m = [ 100.0, 100.0, 700.0 ]
      def mem_mb = @m.length > 1 ? @m.shift : @m.first
      def disk_gb = 2.0
    end.new
    runner = RP::Runner.new(tree: tree, disk: disk, interval: 0.05)
    res = runner.run([ RbConfig.ruby, "-e", "sleep 0.2; exit 3" ], root: @root, cwd: @root, docker: docker)
    assert_equal 3, res[:exit]
    assert_nil res[:signal]
    assert_equal 321, res[:peak_rss_mb]
    assert_equal 1.5, res[:disk_delta_gb]
    assert_operator res[:samples], :>=, 2
    assert_equal 600, res[:docker_mem_peak_mb]
  end

  def test_runner_sets_probe_active_in_the_child
    out = File.join(@root, "env.txt")
    tree = Struct.new(:x) { def rss_mb(_) = 1.0 }.new
    disk = Struct.new(:x) { def read(_) = { free_gb: 1.0, used_gb: 1.0 } }.new
    RP::Runner.new(tree: tree, disk: disk, interval: 0.05)
              .run([ RbConfig.ruby, "-e", "File.write(ARGV[0], ENV['CF_PROBE_ACTIVE'])", out ], root: @root, cwd: @root)
    assert_equal "1", File.read(out)
  end

  def test_runner_reports_a_child_signal_without_signaling_anything_real
    tree = Struct.new(:x) { def rss_mb(_) = 1.0 }.new
    disk = Struct.new(:x) { def read(_) = { free_gb: 1.0, used_gb: 1.0 } }.new
    res = RP::Runner.new(tree: tree, disk: disk, interval: 0.05)
                    .run([ RbConfig.ruby, "-e", "Process.kill('TERM', Process.pid); sleep 5" ], root: @root, cwd: @root)
    assert_equal "TERM", res[:signal]
    assert_nil res[:exit]
  end

  def test_cancel_signal_reaches_the_whole_command_tree
    pidfile = File.join(@root, "worker.pid")
    disk = Struct.new(:x) { def read(_) = { free_gb: 1.0, used_gb: 1.0 } }.new
    sender = Thread.new do
      sleep 0.05 until File.exist?(pidfile) && !File.read(pidfile).strip.empty?
      Process.kill("TERM", Process.pid) # handled by the runner's trap, which relays it to the child's group
    end
    res = RP::Runner.new(disk: disk, interval: 0.05)
                    .run([ "sh", "-c", "sleep 30 & echo $! > #{pidfile}; wait" ], root: @root, cwd: @root)
    sender.join
    worker = File.read(pidfile).to_i
    sleep 0.2
    assert_equal "TERM", res[:signal]
    assert_raises(Errno::ESRCH, "worker must not outlive the cancelled command") { Process.kill(0, worker) }
  ensure
    begin
      Process.kill("KILL", worker) if worker&.positive?
    rescue SystemCallError
      nil
    end
  end

  def test_relay_sends_no_signal_once_the_child_is_reaped
    sent = []
    runner = RP::Runner.new(killer: ->(sig, pid) { sent << [ sig, pid ] })
    dead = Thread.new { nil }.tap(&:join)
    queue = Queue.new
    queue << :TERM << :stop
    runner.send(:relay, queue, dead, 999_999)
    assert_empty sent, "a reaped child's pid may be reused, so nothing is sent"
  end

  # A sample blocked on ps or Docker must not hold the cancel back from the child.
  def test_cancel_is_forwarded_while_a_sample_is_blocked
    forwarded = Queue.new
    entered = Queue.new
    first = true
    got = nil
    tree = Object.new
    tree.define_singleton_method(:rss_mb) do |_|
      if first
        first = false
        entered << true # the trap is installed before the first sample
        got = forwarded.pop(timeout: 3) # blocked here until a cancel is forwarded
      end
      1.0
    end
    disk = Struct.new(:x) { def read(_) = { free_gb: 1.0, used_gb: 1.0 } }.new
    Thread.new { Process.kill("TERM", Process.pid) if entered.pop(timeout: 3) }
    RP::Runner.new(tree: tree, disk: disk, interval: 0.05, killer: ->(sig, _pid) { forwarded << sig })
              .run([ RbConfig.ruby, "-e", "sleep 1.5" ], root: @root, cwd: @root)
    assert_equal "TERM", got, "the cancel must reach the child while sampling is blocked"
  end

  # Every signal queued before :stop is forwarded while the child lives.
  def test_relay_drains_queued_signals_to_a_live_child
    sent = []
    runner = RP::Runner.new(killer: ->(sig, pid) { sent << [ sig, pid ] })
    live = Thread.new { sleep }
    queue = Queue.new
    queue << "TERM" << :stop
    runner.send(:relay, queue, live, 4242)
    assert_equal [ [ "TERM", 4242 ] ], sent
  ensure
    live&.kill
  end

  # A Thread#join in trap context can lose its wakeup (the CI hang), so the
  # descendant lookup must not run inside the trap. Mutex#lock raises there.
  def test_cancel_lookup_does_not_run_inside_the_trap
    disk = Struct.new(:x) { def read(_) = { free_gb: 1.0, used_gb: 1.0 } }.new
    sampled = Queue.new
    tree = Struct.new(:sampled) do
      def rss_mb(_) = sampled.push(true) && 1.0 # the first sample follows the trap
      def descendants(_) = Mutex.new.synchronize { [] }
    end.new(sampled)
    ready = File.join(@root, "child.ready")
    # A TERM that lands while the child Ruby still boots exits it 1, not by signal,
    # so the cancel waits until the child runs its script and the runner samples.
    Thread.new do
      deadline = Time.now + 10
      sleep 0.01 until File.exist?(ready) || Time.now > deadline
      Process.kill("TERM", Process.pid) if sampled.pop(timeout: 10)
    end
    res = RP::Runner.new(tree: tree, disk: disk, interval: 0.05)
                    .run([ RbConfig.ruby, "-e", "File.write(#{ready.inspect}, ''); sleep 5" ], root: @root, cwd: @root)
    assert_equal "TERM", res[:signal]
  end

  # A descendant lookup that never returns must not stop the cancel reaching the child.
  def test_cancel_with_a_stuck_descendant_lookup_still_ends_the_child
    script = <<~RUBY
      require #{File.expand_path('../scripts/resource_probe', __dir__).inspect}
      rp = ResourceProbe
      disk = Struct.new(:x) { def read(_) = { free_gb: 1.0, used_gb: 1.0 } }.new
      sampled = Queue.new
      tree = Struct.new(:sampled) { def rss_mb(_) = sampled.push(true) && 1.0; def descendants(_) = sleep }.new(sampled)
      Thread.new do # cancel only once the child runs its script and the runner samples
        deadline = Time.now + 4
        sleep 0.01 until File.exist?("child.ready") || Time.now > deadline
        Process.kill("TERM", Process.pid) if sampled.pop(timeout: 4)
      end
      res = rp::Runner.new(tree: tree, disk: disk, interval: 0.05)
                      .run([ RbConfig.ruby, "-e", "File.write('child.ready', ''); sleep 30" ], root: Dir.pwd, cwd: Dir.pwd)
      print res[:signal]
    RUBY
    out, = Open3.capture2(RbConfig.ruby, "-e", "pid = spawn(RbConfig.ruby, '-e', ARGV[0], out: $stdout, pgroup: true)
      deadline = Time.now + 12
      sleep 0.05 until Process.wait(pid, Process::WNOHANG) || Time.now > deadline
      Process.kill('KILL', -pid) && print('HUNG') if Time.now > deadline", script, chdir: @root)
    assert_equal "TERM", out, "runner must finish within the cancel lookup bound"
  end

  def test_runner_missing_command_is_127
    res = RP::Runner.new.run([ "/nonexistent/cf-probe-cmd" ], root: @root, cwd: @root)
    assert_equal 127, res[:exit]
  end

  def cli(argv, env: {}, runner: nil, killer: ->(sig) { "killed:#{sig}" })
    out = StringIO.new
    err = StringIO.new
    code = RP.run([ "--project", @root ] + argv, env: env, out: out, err: err, home: @home, runner: runner, killer: killer)
    [ code, out.string, err.string ]
  end

  def test_cli_probe_passes_child_exit_code_through
    code, = cli([ "probe", "t" ] + [ "--", RbConfig.ruby, "-e", "exit 7" ], runner: FakeRunner.new(ok.merge(exit: 7)))
    assert_equal 7, code
  end

  def test_cli_probe_relays_the_signal_through_the_killer
    code, = cli([ "probe", "t", "--", "x" ], runner: FakeRunner.new(ok.merge(exit: nil, signal: "INT")))
    assert_equal "killed:INT", code
  end

  def test_cli_nested_probe_never_wraps_or_records_again
    runner = FakeRunner.new(ok)
    code, = cli([ "probe", "t", "--", RbConfig.ruby, "-e", "exit 4" ], env: { "CF_PROBE_ACTIVE" => "1" }, runner: runner)
    assert_equal 4, code
    assert_empty runner.calls
    assert_empty @store.ops
  end

  def test_cli_nested_probe_relays_child_signal
    # DEFAULT first: the child dies by the kernel's own HUP action, whatever
    # disposition it inherited (an ignored HUP from a detached suite runner
    # would leave it sleeping out the 5s and exiting 0) and without depending on
    # Ruby's deferred SignalException delivery.
    child = "Signal.trap('HUP', 'DEFAULT'); Process.kill('HUP', Process.pid); sleep 5"
    code, = cli([ "probe", "t", "--", RbConfig.ruby, "-e", child ],
                env: { "CF_PROBE_ACTIVE" => "1" })
    assert_equal "killed:HUP", code
  end

  def test_cli_probe_requires_op_and_command
    code, _, err = cli([ "probe", "t" ])
    assert_equal 2, code
    assert_match(/usage/, err)
    code, = cli([ "bogus" ])
    assert_equal 2, code
  end

  def test_cli_probe_passes_prereqs_into_the_profile
    cli([ "probe", "change_lanes", "--prereq", "change_boot", "--", "x" ], runner: FakeRunner.new(ok))
    assert_equal [ "change_boot" ], @store.ops["change_lanes"]["prereqs"]
  end

  def test_benchmark_unknown_op_exits_2_and_runs_nothing
    runner = FakeRunner.new(ok)
    code, _, err = cli(%w[benchmark nope], runner: runner)
    assert_equal 2, code
    assert_match(/unknown op nope/, err)
    assert_empty runner.calls
  end

  def test_benchmark_runs_registered_op_with_recorded_command_and_cwd
    sub = File.join(@root, "web")
    FileUtils.mkdir_p(sub)
    probe_with(FakeRunner.new(ok)).probe("web_build", %w[npm run build], cwd: sub)
    runner = FakeRunner.new(ok(rss: 800))
    code, out, = cli(%w[benchmark web_build], runner: runner)
    assert_equal 0, code
    assert_match(/ran: web_build/, out)
    assert_equal %w[npm run build], runner.calls.first[:argv]
    assert_equal sub, runner.calls.first[:cwd]
  end

  def test_benchmark_skips_op_with_missing_prereq_and_reports_it
    probe_with(FakeRunner.new(ok)).probe("change_lanes", %w[lanes], cwd: @root, prereqs: [ "change_boot" ])
    runner = FakeRunner.new(ok)
    code, out, = cli(%w[benchmark change_lanes], runner: runner)
    assert_equal 1, code
    assert_match(/skipped change_lanes: prereq change_boot is not registered/, out)
    assert_empty runner.calls
  end

  def test_benchmark_runs_prereqs_first_and_skips_redacted_commands
    probe_with(FakeRunner.new(ok)).probe("change_boot", %w[boot], cwd: @root)
    probe_with(FakeRunner.new(ok)).probe("change_lanes", %w[lanes], cwd: @root, prereqs: [ "change_boot" ])
    probe_with(FakeRunner.new(ok)).probe("secret_op", %w[run --token abc], cwd: @root)
    runner = FakeRunner.new(ok)
    code, out, = cli(%w[benchmark change_lanes secret_op], runner: runner)
    assert_equal 1, code
    assert_equal [ %w[boot], %w[lanes] ], runner.calls.map { |c| c[:argv] }
    assert_match(/skipped secret_op: command had redacted values/, out)
  end

  def test_benchmark_stops_and_relays_a_cancel_signal
    probe_with(FakeRunner.new(ok)).probe("a", %w[true], cwd: @root)
    probe_with(FakeRunner.new(ok)).probe("b", %w[true], cwd: @root)
    runner = FakeRunner.new(ok.merge(exit: nil, signal: "TERM"))
    code, out, = cli(%w[benchmark a b], runner: runner)
    assert_equal "killed:TERM", code
    assert_equal 1, runner.calls.length, "the second op must not start"
    assert_match(/skipped a: cancelled by TERM/, out)
  end

  def test_benchmark_reports_a_failing_run_as_skipped
    probe_with(FakeRunner.new(ok)).probe("t", %w[true], cwd: @root)
    code, out, = cli(%w[benchmark t], runner: FakeRunner.new(ok.merge(exit: 9)))
    assert_equal 1, code
    assert_match(/skipped t: exited 9/, out)
  end

  def test_benchmark_without_ops_is_usage_error
    code, = cli(%w[benchmark])
    assert_equal 2, code
  end

  def test_show_lists_ops_with_staleness_and_lower_bound_note
    probe_with(FakeRunner.new(ok(rss: 700))).probe("rake_test", %w[rake], cwd: @root)
    code, out, = cli(%w[show])
    assert_equal 0, code
    assert_match(/rake_test: peak_rss_mb=700/, out)
    assert_match(/STALE \(older than TTL\)/, out, "a 1970 timestamp is far past the TTL")
    assert_match(/lower bounds/, out)
  end

  def test_show_reports_fresh_and_empty
    code, out, = cli(%w[show])
    assert_equal 0, code
    assert_match(/no profile recorded yet/, out)
    RP::Probe.new(root: @root, store: @store, runner: FakeRunner.new(ok)).probe("t", %w[true], cwd: @root)
    _, out, = cli(%w[show])
    assert_match(/ fresh$/, out)
    _, json, = cli(%w[show --json])
    assert_equal 500, JSON.parse(json)["t"]["peak_rss_mb"]
  end
end
