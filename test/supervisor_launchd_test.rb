# frozen_string_literal: true

require_relative "pulse_helper"
require "open3"
require "rexml/document"
require_relative "../scripts/supervisor_launchd"
require_relative "../scripts/docker_doctrine_guard"

class SupervisorLaunchdTest < Minitest::Test
  include PulseHome

  FakePublisher = Struct.new(:config_problem, :credentials, :cli, :subscription) do
    def credentials? = credentials
    def cli? = cli
    def subscription_state(profile:) = profile == "admin" ? "confirmed" : subscription
  end

  def setup
    super
    @loaded = false
    @bootstrap = true
    @commands = []
    FileUtils.mkdir_p(File.dirname(job.script))
    FileUtils.touch(job.script)
  end

  # A stand-in for launchctl that keeps the loaded flag.
  def launchctl(*argv)
    @commands << argv
    case argv[1]
    when "print" then @loaded
    when "bootout" then @loaded.tap { @loaded = false }
    when "bootstrap" then @loaded = @bootstrap
    end
  end

  def job(publisher = nil)
    SupervisorLaunchd.new(home: @home, ruby: "/usr/bin/ruby", uid: 501, runner: method(:launchctl), publisher: publisher,
                          platform: @platform || "darwin25", clock: -> { t(60) })
  end

  def run_job(*argv, publisher: nil)
    out = StringIO.new
    [ job(publisher).run(argv, out: out), out.string ]
  end

  def assert_job(code, state)
    got, text = run_job("status")
    assert_equal [ code, "job: #{state}\n" ], [ got, text.lines.first ]
  end

  def scan_log(*rows, rotated: false)
    path = SupervisorAlerts.scan_log
    FileUtils.mkdir_p(File.dirname(path))
    File.write(rotated ? "#{path}.1" : path, rows.map { |row| "#{row.is_a?(String) ? row : JSON.generate(row)}\n" }.join)
  end

  def alerts(**mails)
    entries = mails.to_h { |id, mail| [ id, { session: id, kind: "stall", resolved_at: mail.delete(:resolved_at), mail: mail } ] }
    File.write(File.join(SupervisorAlerts.root, "alerts.json"), JSON.generate(entries))
  end

  def test_the_plist_is_an_interval_job_the_guard_allows
    text = job.plist
    keys = REXML::Document.new(text).root.elements["dict"].elements.to_a("key").map(&:text)
    assert_equal %w[Label ProgramArguments StartInterval EnvironmentVariables StandardErrorPath], keys
    assert_includes text, "<integer>300</integer>"
    assert DockerDoctrineGuard.scheduled_job?(text)
  end

  def test_the_plist_passes_plutil
    skip "plutil is macOS only" unless File.executable?("/usr/bin/plutil")
    path = File.join(@home, "a&b.plist")
    File.write(path, SupervisorLaunchd.new(home: "/home/a&b", ruby: "/usr/bin/ruby").plist)
    out, status = Open3.capture2e("/usr/bin/plutil", "-lint", path)
    assert_predicate status, :success?, out
  end

  def test_install_status_and_uninstall
    assert_job 1, "not installed"
    assert_equal 0, run_job("install").first
    assert_equal job.plist, File.read(job.plist_path)
    assert_includes @commands, [ "launchctl", "bootstrap", "gui/501", job.plist_path ]
    scan_log({ at: t(59).iso8601, ok: true })
    assert_job 0, "installed"
    assert_equal 0, run_job("install").first
    assert_equal 0, run_job("uninstall").first
    refute File.exist?(job.plist_path)
    assert_job 1, "not installed"
  end

  def test_a_failed_install_leaves_nothing_behind
    @bootstrap = false
    assert_equal 1, run_job("install").first
    refute File.exist?(job.plist_path)
    FileUtils.rm(job.script)
    assert_equal 1, run_job("install").first
    refute File.exist?(job.plist_path)
  end

  def test_status_reports_orphans
    run_job("install")
    FileUtils.rm(job.script)
    assert_includes run_job("status").last, "orphaned (scan script missing)"
    FileUtils.rm(job.plist_path)
    assert_includes run_job("status").last, "orphaned (loaded, plist missing)"
    File.write(job.plist_path, "")
    FileUtils.touch(job.script)
    @loaded = false
    assert_job 1, "orphaned (plist present, not loaded)"
  end

  def test_setup_names_every_missing_piece
    code, text = run_job("status", "--setup", publisher: FakePublisher.new("missing_topic_arn", false, false, "pending"))
    assert_equal 1, code
    assert_includes text, "setup incomplete: launchd job, SNS config, Keychain key, aws CLI, SNS subscription"
    assert_includes text, "MISSING SNS subscription: pending"
  end

  def test_setup_is_complete_only_when_every_check_passes
    run_job("install")
    good = [ nil, true, true, "confirmed" ]
    assert_equal 0, run_job("status", "--setup", publisher: FakePublisher.new(*good)).first
    [ "missing_region", false, false, "unknown (AuthorizationError)" ].each_with_index do |bad, index|
      parts = good.dup.tap { |list| list[index] = bad }
      assert_equal 1, run_job("status", "--setup", publisher: FakePublisher.new(*parts)).first, bad.inspect
    end
    publisher = FakePublisher.new(nil, true, true, "unknown (AuthorizationError)")
    assert_equal 0, run_job("status", "--setup", "--profile", "admin", publisher: publisher).first
  end

  def test_bad_arguments_print_usage
    [ [], %w[start], %w[status --setup --profile] ].each { |argv| assert_equal 2, run_job(*argv).first }
  end

  # --- health ---

  def healthy
    run_job("install")
    scan_log({ at: t(59).iso8601, ok: true })
    File.write(SupervisorNotify.config_path, "sns:\n  topic_arn: arn:x\n  region: us-east-1\n")
  end

  def test_status_names_the_last_scans_from_both_log_files
    healthy
    scan_log({ at: t(1).iso8601, ok: true }, { at: t(50).iso8601, ok: false, error: "timeout" }, rotated: true)
    scan_log("{torn", "[]", { at: t(50.5).iso8601, ok: true })
    code, text = run_job("status")
    assert_equal 0, code, text
    assert_includes text, "last successful scan: #{t(50.5).iso8601} (9 minutes ago)"
    assert_includes text, "last failed scan: #{t(50).iso8601} (timeout)"
    FileUtils.rm(SupervisorAlerts.scan_log)
    code, text = run_job("status")
    assert_equal 1, code
    assert_includes text, "last successful scan: #{t(1).iso8601} (59 minutes ago)"
  end

  def test_status_shows_the_goals_and_stays_healthy
    healthy
    on = [ { session: "ab12cd34", project: "app", why: "same repo as the goal" } ]
    shown = lambda do |goals|
      scan_log({ at: t(57).iso8601, ok: true, sessions: 8, goals: goals }.compact, { at: t(58).iso8601, ok: false, error: "timeout" })
      code, text = run_job("status")
      assert_equal 0, code, text
      text[/^goals.*?(?=^last failed)/m]
    end
    assert_equal <<~TEXT, shown.call({ ranked: [ { name: "caf\u00E9", on: on }, { name: "later", on: [] } ], unread: [ "some goals", "the corrections" ], no_repo: 2 })
      goals, 3 minutes ago, with 8 sessions live:
        1. caf\u00E9: 1 on it
             app ab12cd34: same repo as the goal
        2. later: nobody works on it
        in no git repo, or git did not answer: 2
        not readable: some goals and the corrections
    TEXT
    assert_equal "goals: none pinned\n", shown.call(nil), "as in a row of an older toolkit"
    assert_equal "goals: not known (took too long)\n", shown.call({ error: "took too long" })
    [ 7, "text", [], {}, { ranked: 7 } ].each { |odd| assert_match(/goals: not known \(the log row/, shown.call(odd), odd.inspect) }
  end

  def test_status_needs_a_success_in_the_last_15_minutes
    healthy
    { 45 => 0, 44 => 1, 76 => 1 }.each do |minute, want|
      scan_log({ at: t(minute).iso8601, ok: true })
      assert_equal want, run_job("status").first, "at #{minute}, a time in the future included"
    end
    scan_log
    code, text = run_job("status")
    assert_equal 1, code
    assert_includes text, "last successful scan: never"
    assert_includes text, "last failed scan: none"
    assert_includes text, "unhealthy: no successful scan in the last 15 minutes"
  end

  def test_status_fails_while_a_failed_email_is_pending
    healthy
    alerts(a: { wanted_at: t(20).iso8601, failed_at: t(30).iso8601, result: "failed (Throttling)" }, b: { wanted_at: t(40).iso8601 },
           c: { wanted_at: t(1).iso8601, sent_at: t(1).iso8601 }, d: { wanted_at: t(2).iso8601, failed_at: t(2).iso8601, resolved_at: t(3).iso8601 })
    code, text = run_job("status")
    assert_equal 1, code
    assert_includes text, "email: 2 alerts wait for their email since #{t(20).iso8601}; 1 failed, last failed (Throttling)"
    alerts(b: { wanted_at: t(40).iso8601 })
    code, text = run_job("status")
    assert_equal 0, code, "waiting is not failing"
    assert_includes text, "email: 1 alert waits for its email since #{t(40).iso8601}"
    File.write(File.join(SupervisorAlerts.root, "alerts.json"), "{bad")
    code, text = run_job("status")
    assert_equal 1, code
    assert_includes text, "email: state unreadable"
    assert File.file?(File.join(SupervisorAlerts.root, "alerts.json")), "status changes nothing"
  end

  def test_an_unconfigured_email_is_reported_and_is_no_failure
    healthy
    assert_includes run_job("status").last, "email: none waiting"
    FileUtils.rm(SupervisorNotify.config_path)
    alerts(a: { wanted_at: t(20).iso8601, result: "unconfigured (missing_topic_arn)" })
    code, text = run_job("status")
    assert_equal 0, code
    assert_includes text, "email: not configured (missing_topic_arn); 1 alert waits"
  end

  # --- other hosts ---

  def test_other_hosts_get_one_line_a_distinct_code_and_no_change
    @platform = "linux-gnu"
    before = Dir.glob(File.join(@home, "**", "*"), File::FNM_DOTMATCH)
    [ %w[install], %w[uninstall], %w[status], %w[status --setup], %w[status --setup --profile admin] ].each do |argv|
      code, text = run_job(*argv)
      assert_equal [ 3, 1 ], [ code, text.lines.size ], argv.inspect
      assert_includes text, "macOS only for now"
      assert_includes text, "session waiter still works"
    end
    assert_equal 2, run_job("start").first
    assert_empty @commands
    assert_equal before, Dir.glob(File.join(@home, "**", "*"), File::FNM_DOTMATCH)
  end
end
