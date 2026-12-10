# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "socket"
require "open3"
require "fileutils"
require_relative "../scripts/cf_explore"

# The exploratory engine without a browser: charter drafting and validation,
# the session layout, the findings schema, budget refusal, the daemon client
# against a fake daemon (so the wire protocol and its error paths are held
# without Docker), recovery from disk, the supervisor's stranded-session rule,
# and the bundle writer. The real browser runs in cf_explore_docker_test.rb.
class CfExploreTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir("cf-explore")
    @old_root = ENV["CF_QA_SESSIONS_DIR"]
    ENV["CF_QA_SESSIONS_DIR"] = @root
    @old_media = ENV["CF_EXPLORE_MEDIA"]
    ENV["CF_EXPLORE_MEDIA"] = "0"
  end

  def teardown
    @server&.close
    @thread&.kill
    ENV["CF_QA_SESSIONS_DIR"] = @old_root
    ENV["CF_EXPLORE_MEDIA"] = @old_media
    FileUtils.rm_rf(@root)
  end

  # minitest/mock is not bundled; swap a singleton method for one block.
  def with_singleton(object, name, impl)
    original = object.method(name)
    object.singleton_class.send(:define_method, name, &impl)
    yield
  ensure
    object.singleton_class.send(:define_method, name, &original)
  end

  # Container removal goes through ChangeDocker.remove (bounded); other
  # commands still go through Open3. Both reach the scripted runner.
  def with_docker_runner(runner, &block)
    remove = ->(name) { runner.call("docker", "rm", "-f", name).last.success? }
    with_singleton(ChangeDocker, :remove, remove) { with_singleton(Open3, :capture2e, runner, &block) }
  end

  def charter(overrides = {})
    { "lens" => "qa", "mission" => "Probe checkout", "persona" => "an engineer", "area" => "/checkout",
      "timebox_min" => 20, "step_budget" => 5, "off_limits" => [], "environment" => "local", "allow_writes" => false,
      "allowed_origins" => [ "http://localhost:3000" ] }.merge(overrides)
  end

  # A session dir as `start` leaves it, without a browser.
  def make_session(state: "ready", pid: nil, charter: self.charter, steps: [], started_at: Time.now.utc.iso8601)
    dir = File.join(@root, "proj", "repo", "20260101-000000-abc123")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "charter.json"), JSON.generate(charter))
    File.write(File.join(dir, "findings.jsonl"), "")
    File.write(File.join(dir, "steps.jsonl"), steps.map { |row| "#{JSON.generate(row)}\n" }.join)
    File.write(File.join(dir, "session.json"), JSON.generate({ "id" => "20260101-000000-abc123", "state" => state, "pid" => pid,
                                                               "started_at" => started_at, "deadline" => Time.now.to_i + 3600,
                                                               "container" => "cf-explore-x" }))
    dir
  end

  # ---- charter ----

  def test_a_draft_charter_reads_urls_and_defaults_the_rest
    draft = CfExplore.draft_charter("Try http://localhost:3000/cart with a bad coupon", lens: "qa")
    assert_equal [ "http://localhost:3000" ], draft["allowed_origins"]
    assert_equal "local", draft["environment"]
    assert_equal "/cart", draft["area"]
    assert_equal false, draft["allow_writes"]
    assert_equal [], CfExplore.validate_charter(draft.reject { |key, _| key == "notes" })

    staging = CfExplore.draft_charter("Walk https://staging.example.com/signup as a new user", lens: "uat")
    assert_equal "staging", staging["environment"]
    assert_equal "uat", staging["lens"]
    assert_operator staging["step_budget"], :>, draft["step_budget"]
  end

  def test_a_draft_flags_production_and_missing_origins
    draft = CfExplore.draft_charter("Look at production for the broken banner")
    assert_equal "production", draft["environment"]
    assert_equal [], draft["allowed_origins"]
    assert(draft["notes"].any? { |note| note.include?("allowed_origins") })
    assert_raises(CfExplore::Error) { CfExplore.draft_charter("x", lens: "ops") }
  end

  def test_charter_validation_names_every_problem
    errors = CfExplore.validate_charter(charter("mission" => "", "lens" => "ops", "timebox_min" => 0, "step_budget" => 9999,
                                                "allowed_origins" => [ "http://localhost:3000/path" ], "off_limits" => [ 1 ],
                                                "allow_writes" => "yes", "environment" => "moon"))
    %w[mission lens timebox_min step_budget allowed_origins off_limits allow_writes environment].each do |key|
      assert(errors.any? { |error| error.include?(key) }, "no error for #{key}: #{errors.inspect}")
    end
    assert_equal [ "charter must be a JSON object" ], CfExplore.validate_charter([])
  end

  def test_production_is_refused_unless_allowed_and_start_url_must_be_in_scope
    prod = charter("environment" => "production", "allowed_origins" => [ "https://app.example.com" ])
    refused = CfExplore.validate_charter(prod)
    assert(refused.any? { |error| error.include?("production") })
    assert_empty CfExplore.validate_charter(prod, allow_production: true)
    outside = CfExplore.validate_charter(charter("start_url" => "https://elsewhere.example.com/"))
    assert(outside.any? { |error| error.include?("start_url") })
  end

  def test_origins_keep_their_brackets_for_ipv6_hosts
    assert_equal "http://[::1]:3000", CfExplore.origin_of("http://[::1]:3000/path")
    assert_equal "https://app.example.com", CfExplore.origin_of("https://app.example.com/x")
    assert_empty CfExplore.validate_charter(charter("allowed_origins" => [ "http://[::1]:3000" ]))
    draft = CfExplore.draft_charter("Try http://[::1]:3000/home")
    assert_equal [ "http://[::1]:3000" ], draft["allowed_origins"]
    assert_equal "local", draft["environment"]
  end

  def test_the_api_backend_needs_a_ceiling_and_the_others_take_none
    assert_raises(CfExplore::Error) { CfExplore.backend_settings("api", nil) }
    assert_raises(CfExplore::Error) { CfExplore.backend_settings("api", 0) }
    assert_raises(CfExplore::Error) { CfExplore.backend_settings("session", 2.0) }
    assert_raises(CfExplore::Error) { CfExplore.backend_settings("cloud", nil) }
    CfExplore.backend_settings("api", 1.5)
    CfExplore.backend_settings("claude-p", nil)
  end

  # ---- session layout ----

  def test_start_lays_out_a_private_session_dir_and_labels_the_container
    seen = {}
    boot = lambda do |dir, id, name, deadline|
      seen.merge!(dir: dir, id: id, name: name, deadline: deadline)
    end
    with_singleton(ChangeDocker, :available?, -> { true }) do
      with_singleton(CfExplore, :reap, -> { [] }) do
        with_singleton(CfExplore, :boot_daemon, boot) do
          result = CfExplore.start(charter("notes" => [ "x" ]), backend: "api", max_usd: 2.5, project_repo_pair: [ "proj", "repo" ])
          dir = result["dir"]
          assert_equal File.join(@root, "proj", "repo", result["session"]), dir
          assert_equal 0o700, File.stat(dir).mode & 0o777
          assert_equal 0o600, File.stat(File.join(dir, "charter.json")).mode & 0o777
          assert File.file?(File.join(dir, "findings.jsonl"))
          refute JSON.parse(File.read(File.join(dir, "charter.json"))).key?("notes")
          session = CfExplore.read_session(dir)
          assert_equal "starting", session["state"]
          assert_equal "api", session["backend"]
          assert_equal 2.5, session["cost_ceiling_usd"]
          assert_equal "cf-explore-#{result["session"]}", seen[:name]
          assert_in_delta Time.now.to_i + (25 * 60), seen[:deadline], 5
        end
      end
    end
  end

  def test_a_failed_daemon_spawn_removes_the_container_and_marks_the_session_failed
    dir = make_session(state: "starting")
    removed = []
    runner = lambda do |*argv|
      removed << argv.last if argv[0, 3] == %w[docker rm -f]
      [ "", Struct.new(:success?).new(true) ]
    end
    browser = Struct.new(:ws_endpoint).new("ws://127.0.0.1:1")
    boot = lambda do
      CfExplore.boot_daemon(dir, "20260101-000000-abc123", "cf-explore-x", Time.now.to_i + 60)
    end
    spawn = ->(*) { raise CfExplore::Error.new("no_node", "cannot launch the session daemon") }
    error = with_singleton(ChangeDocker, :start_persistent_browserless, ->(**) { browser }) do
      with_singleton(CfExplore, :spawn_daemon, spawn) do
        with_docker_runner(runner) { assert_raises(CfExplore::Error, &boot) }
      end
    end
    assert_equal "no_node", error.code
    assert_equal [ "cf-explore-x" ], removed
    assert_equal "failed", CfExplore.read_session(dir)["state"]
  end

  def await_with(dir, states:, alive:, wait: 1, pause: 0.01, poll_s: 0)
    removed = []
    reads = states.each
    last = nil
    polls = @polls = []
    read = lambda do |_dir|
      poll_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      sleep poll_s
      polls << Process.clock_gettime(Process::CLOCK_MONOTONIC) - poll_started
      last = begin
        reads.next
      rescue StopIteration
        last
      end
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = with_singleton(CfExplore, :read_session, read) do
      with_singleton(CfExplore, :patch_session, ->(*) { }) do
        with_singleton(CfExplore, :pid_alive?, ->(_pid) { alive }) do
          with_singleton(ChangeDocker, :remove, ->(name) { removed << name }) do
            assert_raises(CfExplore::Error) { CfExplore.await_ready(dir, 4242, "cf-explore-x", wait: wait, pause: pause) }
          end
        end
      end
    end
    [ error, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, removed ]
  end

  def test_a_ready_timeout_names_the_state_the_pid_the_elapsed_time_and_the_log_tail
    dir = make_session(state: "starting")
    File.write(File.join(dir, "daemon.log"), (1..30).map { |n| "log line #{n}\n" }.join)
    error, = await_with(dir, states: [ { "state" => "starting" } ], alive: true, wait: 0.3)
    assert_equal "daemon_failed", error.code
    assert_match(/did not become ready within 0.3 s/, error.message)
    assert_match(/last state starting/, error.message)
    assert_match(/pid 4242 alive/, error.message)
    assert_match(/0\.[3-9] s elapsed/, error.message)
    assert_includes error.message, "log line 30"
    assert_includes error.message, "log line 11"
    refute_includes error.message, "log line 10\n", "only the last 20 lines are inlined"
  end

  def test_the_ready_wait_is_a_wall_clock_deadline_that_a_slow_poll_cannot_stretch
    dir = make_session(state: "starting")
    _, elapsed, removed = await_with(dir, states: [ { "state" => "starting" } ], alive: true, wait: 0.5, pause: 0.01, poll_s: 0.2)
    # The wait may overrun its deadline by the one poll already in flight when
    # the deadline passes, never more. The poll is timed as it ran, not as
    # asked: a loaded host oversleeps 0.2 s by half again. 120 tries of a 0.2 s
    # poll would run for 24 s.
    assert_operator elapsed, :<, 0.5 + @polls.max + 0.05, "past the deadline by more than one poll (polls #{@polls.map { |p| p.round(3) }})"
    assert_operator @polls.size, :<=, 3, "a poll ran after the deadline had passed"
    assert_equal [ "cf-explore-x" ], removed
  end

  def test_a_dead_daemon_fails_at_once_with_its_log_tail
    dir = make_session(state: "starting")
    File.write(File.join(dir, "daemon.log"), "boot failed Error: cdp connect failed\n")
    error, elapsed, = await_with(dir, states: [ { "state" => "starting" } ], alive: false, wait: 30)
    assert_operator elapsed, :<, 5
    assert_match(/session daemon \(pid 4242\) exited/, error.message)
    assert_match(/pid 4242 dead/, error.message)
    assert_includes error.message, "boot failed Error: cdp connect failed"
  end

  def test_a_failed_daemon_reports_its_error_and_a_missing_log
    dir = make_session(state: "starting")
    error, = await_with(dir, states: [ { "state" => "failed", "error" => "cdp closed" } ], alive: true)
    assert_match(/session daemon failed \(cdp closed\); last state failed/, error.message)
    assert_includes error.message, "(no daemon.log)"
  end

  def test_a_dead_daemon_reports_its_exit_status
    pid = Process.spawn("ruby", "-e", "exit 3")
    CfExplore::DAEMON_WAITERS[pid] = Process.detach(pid)
    CfExplore::DAEMON_WAITERS[pid].join
    assert_equal " with exit 3", CfExplore.daemon_exit(pid)
    refute CfExplore::DAEMON_WAITERS.key?(pid)
  end

  # A CDP endpoint that completes the websocket handshake and then never
  # answers, the shape of a browser stalled under load.
  def silent_cdp_endpoint
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new do
      conn = @server.accept
      key = conn.gets("\r\n\r\n")[/Sec-WebSocket-Key: (\S+)/i, 1]
      accept = [ Digest::SHA1.digest("#{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11") ].pack("m0")
      conn.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n")
      loop { conn.readpartial(4096) }
    rescue IOError, SystemCallError
      nil
    end
    "ws://127.0.0.1:#{@server.addr[1]}/"
  end

  def test_a_cdp_call_that_never_answers_fails_the_boot_naming_the_method
    skip "node not available" unless system("node", "--version", out: File::NULL, err: File::NULL)
    require "digest"
    dir = make_session(state: "starting")
    env = { "CF_EXPLORE_WS" => silent_cdp_endpoint, "CF_EXPLORE_CDP_CALL_MS" => "500" }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    log = File.join(dir, "daemon.log")
    pid = Process.spawn(env, "node", CfExplore::DAEMON, "--session-dir", dir, "--ruby", RbConfig.ruby,
                        in: File::NULL, out: log, err: log)
    waiter = Process.detach(pid)
    unless waiter.join(10)
      Process.kill("KILL", pid)
      flunk "a silent browser hung the daemon boot past 10 s"
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    out = File.read(log)
    refute waiter.value.success?
    assert_operator elapsed, :<, 10
    assert_match(/cdp Target\.createTarget timed out after \d+ ms/, out, "the timeout reaches daemon.log")
    session = CfExplore.read_session(dir)
    assert_equal "failed", session["state"]
    assert_match(/Target\.createTarget timed out/, session["error"])
  end

  # A scripted CDP endpoint: one page with one button, normal answers, and a
  # mousePressed that is acknowledged only after `press_delay` seconds. It
  # records every method it receives.
  class FakeCdp
    ANSWERS = {
      "Target.createTarget" => { "targetId" => "T1" },
      "Target.attachToTarget" => { "sessionId" => "S1" },
      "Runtime.evaluate" => { "result" => { "type" => "string", "value" => "http://localhost:3000/" } },
      "Accessibility.getFullAXTree" => { "nodes" => [ { "nodeId" => "1", "ignored" => false, "backendDOMNodeId" => 7,
                                                        "role" => { "value" => "button" }, "name" => { "value" => "Save" } } ] },
      "Page.captureScreenshot" => { "data" => "" },
      "DOM.resolveNode" => { "object" => { "objectId" => "O7" } },
      "DOM.getBoxModel" => { "model" => { "content" => [ 0, 0, 10, 0, 10, 10, 0, 10 ] } },
      "Runtime.callFunctionOn" => { "result" => { "type" => "boolean", "value" => false } }
    }.freeze

    attr_reader :seen, :url

    def initialize(press_delay:)
      @press_delay = press_delay
      @seen = Queue.new
      @server = TCPServer.new("127.0.0.1", 0)
      @url = "ws://127.0.0.1:#{@server.addr[1]}/"
      @thread = Thread.new { serve(@server.accept) }
    end

    def close
      @server.close
      @thread.kill
    end

    def methods_seen = Array.new(@seen.size) { @seen.pop }

    private

    def serve(conn)
      key = conn.gets("\r\n\r\n")[/Sec-WebSocket-Key: (\S+)/i, 1]
      accept = [ Digest::SHA1.digest("#{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11") ].pack("m0")
      conn.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n")
      lock = Mutex.new
      loop do
        msg = JSON.parse(read_frame(conn))
        @seen << [ msg["method"], msg.dig("params", "type"), msg.dig("params", "functionDeclaration") ]
        reply = JSON.generate("id" => msg["id"], "result" => ANSWERS.fetch(msg["method"], {}), "sessionId" => msg["sessionId"])
        delay = msg.dig("params", "type") == "mousePressed" ? @press_delay : 0
        Thread.new do
          sleep delay
          lock.synchronize { write_frame(conn, reply) }
        rescue IOError, SystemCallError
          nil
        end
      end
    rescue IOError, SystemCallError, NoMethodError
      nil
    end

    def read_frame(conn)
      _, len = conn.read(2).bytes
      len &= 0x7f
      len = conn.read(2).unpack1("n") if len == 126
      len = conn.read(8).unpack1("Q>") if len == 127
      mask = conn.read(4).bytes
      conn.read(len).bytes.each_with_index.map { |byte, i| byte ^ mask[i % 4] }.pack("C*")
    end

    def write_frame(conn, text)
      len = text.bytesize
      head = if len < 126 then [ 0x81, len ].pack("CC")
      elsif len < 65_536 then [ 0x81, 126, len ].pack("CCn")
      else [ 0x81, 127, len ].pack("CCQ>")
      end
      conn.write(head + text)
    end
  end

  def test_a_timed_out_click_fails_loudly_and_is_never_clicked_again
    skip "node not available" unless system("node", "--version", out: File::NULL, err: File::NULL)
    require "digest"
    cdp = FakeCdp.new(press_delay: 1.5)
    dir = make_session(state: "starting")
    log = File.join(dir, "daemon.log")
    env = { "CF_EXPLORE_WS" => cdp.url, "CF_EXPLORE_CDP_CALL_MS" => "500" }
    pid = Process.spawn(env, "node", CfExplore::DAEMON, "--session-dir", dir, "--ruby", RbConfig.ruby,
                        in: File::NULL, out: log, err: log, pgroup: true)
    waiter = Process.detach(pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    sleep 0.05 until CfExplore.read_session(dir)["state"] == "ready" || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_equal "ready", CfExplore.read_session(dir)["state"], File.read(log)
    ref = CfExplore.request(dir, "observe", timeout: 10)["nodes"].first["ref"]
    error = assert_raises(CfExplore::Error) { CfExplore.request(dir, "act", { "do" => "click", "ref" => ref }, timeout: 10) }
    sleep 1.5 # let the slow press land, and any replay after it
    assert_equal "cdp_timeout", error.code
    assert_match(/Input\.dispatchMouseEvent timed out/, error.message)
    seen = cdp.methods_seen
    presses = seen.count { |method, type, _| method == "Input.dispatchMouseEvent" && type == "mousePressed" }
    js_clicks = seen.count { |method, _, fn| method == "Runtime.callFunctionOn" && fn.to_s.include?("this.click()") }
    assert_equal 1, presses + js_clicks, "a timed-out click must not be replayed"
  ensure
    Process.kill("-KILL", pid) if pid && waiter&.alive?
    cdp&.close
  end

  def test_start_refuses_a_bad_charter_before_touching_docker
    error = assert_raises(CfExplore::Error) { CfExplore.start(charter("mission" => "")) }
    assert_equal "bad_charter", error.code
    assert_empty Dir.glob(File.join(@root, "*"))
  end

  def test_a_session_resolves_by_id_or_directory
    dir = make_session
    assert_equal dir, CfExplore.resolve_session(dir)
    assert_equal dir, CfExplore.resolve_session("20260101-000000-abc123")
    assert_equal "no_session", assert_raises(CfExplore::Error) { CfExplore.resolve_session("nope") }.code
  end

  # ---- findings ----

  def test_findings_get_sequential_ids_and_are_validated
    dir = make_session
    first = CfExplore.add_finding(dir, { "title" => "Coupon crashes", "triage" => "bug", "repro_steps" => [ "Open cart", "Enter ZZZ" ] })
    second = CfExplore.add_finding(dir, { "title" => "Odd copy", "triage" => "by-design", "repro_steps" => [ "Open cart" ], "severity" => "low" })
    assert_equal %w[F-001 F-002], [ first["id"], second["id"] ]
    rows = CfExploreHandoff.read_jsonl(File.join(dir, "findings.jsonl"))
    assert_equal %w[bug by-design], rows.map { |row| row["triage"] }

    CfExplore::TRIAGE.each do |triage|
      assert_empty CfExplore.validate_finding({ "title" => "t", "triage" => triage, "repro_steps" => [ "s" ] })
    end
    bad = CfExplore.validate_finding({ "title" => "", "triage" => "maybe", "repro_steps" => [], "severity" => "huge", "step_numbers" => [ "a" ] })
    assert_equal 5, bad.size
    assert_equal "bad_finding", assert_raises(CfExplore::Error) { CfExplore.add_finding(dir, {}) }.code
  end

  def test_a_finding_added_after_the_session_ended_is_rebuilt_into_the_handoff
    dir = make_session(state: "closed")
    File.write(File.join(dir, "session.json"), JSON.generate(CfExplore.read_session(dir).merge("terminal" => { "reason" => "idle" })))
    CfExploreHandoff.build(dir)
    assert_includes File.read(File.join(dir, "handoff.md")), "No findings were recorded."
    CfExplore.add_finding(dir, { "title" => "Late catch", "triage" => "bug", "repro_steps" => [ "x" ] })
    assert_includes File.read(File.join(dir, "handoff.md")), "Late catch"
  end

  def test_a_finding_added_mid_finalization_waits_for_the_bundle_then_rebuilds
    dir = make_session(state: "finalizing")
    closer = Thread.new do
      sleep 0.4
      File.write(File.join(dir, "session.json"), JSON.generate(CfExplore.read_session(dir).merge("state" => "closed")))
      CfExploreHandoff.build(dir)
    end
    CfExplore.add_finding(dir, { "title" => "Mid flight", "triage" => "bug", "repro_steps" => [ "x" ] })
    closer.join
    assert_includes File.read(File.join(dir, "handoff.md")), "Mid flight"
  end

  def test_concurrent_findings_never_share_an_id
    dir = make_session
    threads = Array.new(8) do |t|
      Thread.new { 5.times { |i| CfExplore.add_finding(dir, { "title" => "t#{t}-#{i}", "triage" => "bug", "repro_steps" => [ "x" ] }) } }
    end
    threads.each(&:join)
    ids = CfExploreHandoff.read_jsonl(File.join(dir, "findings.jsonl")).map { |row| row["id"] }
    assert_equal 40, ids.size
    assert_equal ids.size, ids.uniq.size
    assert_equal (1..40).map { |n| format("F-%03d", n) }, ids.sort
  end

  def test_a_relative_session_store_override_is_made_absolute
    ENV["CF_QA_SESSIONS_DIR"] = "./qa-sessions"
    assert_equal File.expand_path("./qa-sessions"), CfExplore.sessions_root
    assert CfExplore.sessions_root.start_with?("/")
  end

  def test_only_a_bug_gets_a_spec_stub_and_it_lands_in_the_session_dir
    steps = [ { "n" => 1, "op" => "goto", "value" => "http://localhost:3000/cart", "url" => "x" },
              { "n" => 2, "op" => "fill", "target" => { "role" => "textbox", "name" => "Coupon" }, "value" => "ZZZ" },
              { "n" => 3, "op" => "click", "target" => { "role" => "button", "name" => "Apply" } },
              { "n" => 4, "op" => "press", "target" => { "role" => "textbox", "name" => "Coupon" }, "value" => "Enter" },
              { "n" => 5, "op" => "press", "value" => "Tab" } ]
    dir = make_session(steps: steps)
    CfExplore.add_finding(dir, { "title" => "Coupon crashes", "triage" => "bug", "repro_steps" => [ "x" ], "expected" => "an error message" })
    CfExplore.add_finding(dir, { "title" => "Copy", "triage" => "needs-info", "repro_steps" => [ "x" ] })
    path = CfExplore.stub(dir, "F-001")
    assert path.start_with?(dir), "the stub never lands in the repo"
    text = File.read(path)
    assert_includes text, "page.goto(\"http://localhost:3000/cart\")"
    assert_includes text, "getByRole(\"textbox\", { name: \"Coupon\" }).fill(\"ZZZ\")"
    assert_includes text, "getByRole(\"button\", { name: \"Apply\" }).click()"
    assert_includes text, "getByRole(\"textbox\", { name: \"Coupon\" }).press(\"Enter\")"
    assert_includes text, "page.keyboard.press(\"Tab\")"
    assert_includes text, "TODO assert: an error message"
    assert_equal "not_a_bug", assert_raises(CfExplore::Error) { CfExplore.stub(dir, "F-002") }.code
    assert_equal "no_finding", assert_raises(CfExplore::Error) { CfExplore.stub(dir, "F-009") }.code
  end

  # ---- budget ----

  def test_act_is_refused_past_the_step_budget_without_calling_the_daemon
    acts = Array.new(5) { |i| { "n" => i + 1, "op" => "click" } }
    dir = make_session(steps: acts + [ { "n" => 6, "op" => "observe" } ])
    error = assert_raises(CfExplore::Error) { CfExplore.act(dir, op: "reload") }
    assert_equal "budget_exhausted", error.code
  end

  def test_the_start_navigation_and_observes_do_not_spend_the_budget
    steps = [ { "n" => 1, "op" => "goto", "start" => true }, { "n" => 2, "op" => "observe" }, { "n" => 3, "op" => "blocked" } ]
    dir = make_session(steps: steps)
    assert_equal 0, CfExplore.acts_run(dir)
    assert_nil CfExplore.budget_error(dir)
  end

  def test_act_is_refused_past_the_timebox
    dir = make_session(started_at: (Time.now - (21 * 60)).utc.iso8601)
    assert_equal "timebox_exceeded", assert_raises(CfExplore::Error) { CfExplore.act(dir, op: "reload") }.code
  end

  def test_act_rejects_an_unknown_verb
    assert_equal "bad_args", assert_raises(CfExplore::Error) { CfExplore.act(make_session, op: "drag") }.code
  end

  # ---- the daemon client, against a fake daemon ----

  def fake_daemon(dir, &responder)
    @server = UNIXServer.new(File.join(dir, "daemon.sock")) if File.join(dir, "daemon.sock").bytesize < 100
    @server ||= Dir.chdir(dir) { UNIXServer.new("daemon.sock") }
    @thread = Thread.new do
      loop do
        conn = @server.accept
        line = conn.gets
        reply = responder.call(JSON.parse(line))
        conn.write("#{JSON.generate(reply)}\n") if reply
        conn.close unless reply.nil?
      end
    rescue IOError, Errno::EBADF
      nil
    end
  end

  def test_the_client_speaks_the_wire_protocol_and_derives_the_generation_from_the_ref
    dir = make_session(pid: Process.pid)
    seen = []
    fake_daemon(dir) do |req|
      seen << req
      { "id" => req["id"], "ok" => true, "result" => { "echo" => req["op"] } }
    end
    result = CfExplore.act(dir, op: "click", ref: "7.3")
    assert_equal({ "echo" => "act" }, result)
    request = seen.last
    assert_equal 7, request["generation"]
    assert_equal({ "do" => "click", "ref" => "7.3" }, request["args"])
    assert_kind_of Integer, request["id"]
    CfExplore.observe(dir)
    assert_operator seen.last["id"], :>, request["id"], "ids are monotonic per client"
  end

  def test_a_daemon_error_reaches_the_caller_with_its_code_and_extras
    dir = make_session(pid: Process.pid)
    fake_daemon(dir) do |req|
      { "id" => req["id"], "ok" => false, "error" => { "code" => "stale_ref", "message" => "observe again", "current_generation" => 9 } }
    end
    error = assert_raises(CfExplore::Error) { CfExplore.act(dir, op: "click", ref: "1.1") }
    assert_equal "stale_ref", error.code
    assert_equal 9, error.extra["current_generation"]
  end

  def test_a_missing_socket_or_dead_pid_is_dead_session_never_a_hang
    dir = make_session(pid: Process.pid)
    error = assert_raises(CfExplore::Error) { CfExplore.observe(dir) }
    assert_equal "dead_session", error.code
    assert_includes error.message, dir
    assert_equal dir, error.extra[:dir]

    fake_daemon(dir) { |req| { "id" => req["id"], "ok" => true, "result" => {} } }
    File.write(File.join(dir, "session.json"), JSON.generate(CfExplore.read_session(dir).merge("pid" => 2_147_483_000)))
    assert_equal "dead_session", assert_raises(CfExplore::Error) { CfExplore.observe(dir) }.code
  end

  def test_a_silent_daemon_times_out_with_a_named_error
    dir = make_session(pid: Process.pid)
    fake_daemon(dir) { |_req| :silent && nil }
    error = assert_raises(CfExplore::Error) { CfExplore.request(dir, "observe", {}, timeout: 0.3) }
    assert_equal "timeout", error.code
  end

  # ---- recovery and the supervisor ----

  def test_recover_marks_the_session_abandoned_and_writes_the_minimal_bundle
    steps = [ { "n" => 1, "op" => "click", "target" => { "role" => "button", "name" => "Pay" }, "url" => "http://x/" } ]
    dir = make_session(state: "ready", pid: 2_147_483_000, steps: steps)
    FileUtils.mkdir_p(File.join(dir, "screenshots"))
    File.write(File.join(dir, "screenshots", "001-observe.png"), "png")
    result = CfExplore.recover(dir)
    assert_equal "abandoned", result["state"]
    handoff = File.read(File.join(dir, "handoff.md"))
    assert_includes handoff, "ended early"
    assert_includes handoff, "screenshots/001-observe.png"
    assert_equal "abandoned", CfExplore.read_session(dir)["state"]
    assert_equal "closed", CfExplore.recover(make_closed)["state"], "a closed session is left alone"
  end

  def test_stop_on_a_dead_daemon_removes_the_container_then_recovers
    dir = make_session(state: "ready", pid: 2_147_483_000)
    removed = []
    runner = lambda do |*argv|
      removed << argv.last if argv[0, 3] == %w[docker rm -f]
      [ "", Struct.new(:success?).new(true) ]
    end
    result = with_docker_runner(runner) { CfExplore.stop(dir) }
    assert_equal [ "cf-explore-x" ], removed
    assert_equal "abandoned", result["state"]
    assert File.file?(File.join(dir, "handoff.md"))
  end

  def make_closed
    dir = make_session(state: "closed")
    dir
  end

  def test_stranded_sessions_are_those_with_a_dead_daemon_or_a_passed_deadline
    now = Time.now
    live = { "state" => "ready", "pid" => Process.pid, "deadline" => now.to_i + 600 }
    assert_equal false, CfExplore.stranded?(live, now)
    assert_equal true, CfExplore.stranded?(live.merge("pid" => 2_147_483_000), now)
    assert_equal true, CfExplore.stranded?(live.merge("deadline" => now.to_i - 1), now)
    assert_equal false, CfExplore.stranded?({ "state" => "closed", "pid" => nil }, now)
    young = { "state" => "starting", "daemon_pid" => 2_147_483_000, "started_at" => now.utc.iso8601, "deadline" => now.to_i + 600 }
    assert_equal false, CfExplore.stranded?(young, now), "a session still starting has a grace period"
    assert_equal true, CfExplore.stranded?(young.merge("started_at" => (now - 600).utc.iso8601), now)
  end

  def test_reap_recovers_stranded_sessions_and_removes_containers_whose_dir_is_gone
    dir = make_session(state: "ready", pid: 2_147_483_000)
    removed = []
    runner = lambda do |*argv|
      removed << argv.last if argv[0, 3] == %w[docker rm -f]
      [ "", Struct.new(:success?).new(true) ]
    end
    gone = [ "cf-explore-gone", "gone-id", Time.now.to_i + 600, File.join(@root, "nowhere", "session") ]
    kept = [ "cf-explore-kept", "kept-id", Time.now.to_i + 600, File.join(dir) ]
    with_singleton(ChangeDocker, :sweep_expired_explore, ->(**) { [] }) do
      with_singleton(ChangeDocker, :explore_containers, -> { [ gone, kept ] }) do
        with_docker_runner(runner) do
          assert_equal [ "20260101-000000-abc123" ], CfExplore.reap
        end
      end
    end
    assert_includes removed, "cf-explore-gone"
    refute_includes removed, "cf-explore-kept"
    assert_equal "abandoned", CfExplore.read_session(dir)["state"]
  end

  # ---- the bundle ----

  def test_the_handoff_always_has_every_section_and_a_nonempty_gaps_list
    dir = make_session(state: "closed")
    patch = CfExplore.read_session(dir).merge("terminal" => { "reason" => "stop" })
    File.write(File.join(dir, "session.json"), JSON.generate(patch))
    text = File.read(CfExploreHandoff.build(dir))
    [ "## Charter", "## What was tested", "## Findings", "## Gaps and risks for the human", "## Evidence",
     "No findings were recorded.", "No actions were taken." ].each { |part| assert_includes text, part }
    gaps = text[/## Gaps and risks for the human\n\n(.*?)\n\n/m, 1]
    refute_empty gaps.to_s.strip
    assert_equal 0o600, File.stat(File.join(dir, "handoff.md")).mode & 0o777
    slop = [ 0x2014, 0x2022, 0x2026 ].pack("U*")
    refute_match(/[#{slop}]/, text)
  end

  def test_the_handoff_reports_blocked_requests_and_unconfirmed_findings_as_gaps
    steps = [ { "n" => 1, "op" => "blocked", "reason" => "write_blocked", "method" => "POST", "url" => "http://x/api" },
              { "n" => 2, "op" => "observe", "console_errors" => 3 } ]
    dir = make_session(state: "closed", steps: steps, charter: charter("off_limits" => [ "do not touch billing" ]))
    CfExplore.add_finding(dir, { "title" => "Maybe", "triage" => "cant-reproduce", "repro_steps" => [ "x" ] })
    text = File.read(CfExploreHandoff.build(dir))
    assert_includes text, "write_blocked x1"
    assert_includes text, "F-001"
    assert_includes text, "3 console errors"
    assert_includes text, "guidance only"
    assert_includes text, "unconfirmed"
  end

  # ---- CLI ----

  def test_the_cli_refuses_in_ci_with_exit_2
    script = File.expand_path("../scripts/cf_explore.rb", __dir__)
    %w[CI GITHUB_ACTIONS].each do |name|
      _out, err, status = Open3.capture3({ name => "true" }, RbConfig.ruby, script, "charter", "--text", "x")
      assert_equal 2, status.exitstatus, name
      assert_includes err, "never runs in CI"
    end
  end

  def test_the_cli_drafts_a_charter_and_reports_errors_as_json
    script = File.expand_path("../scripts/cf_explore.rb", __dir__)
    env = { "CI" => nil, "GITHUB_ACTIONS" => nil }
    out, status = Open3.capture2(env, RbConfig.ruby, script, "charter", "--text", "Try http://localhost:3000/x")
    assert status.success?
    assert_equal [ "http://localhost:3000" ], JSON.parse(out)["allowed_origins"]

    out, status = Open3.capture2(env, RbConfig.ruby, script, "start", "--charter", "/nonexistent.json")
    assert_equal 1, status.exitstatus
    assert_equal "bad_charter", JSON.parse(out).dig("error", "code")
    out, status = Open3.capture2(env, RbConfig.ruby, script, "bogus")
    assert_equal 1, status.exitstatus
    assert_equal "bad_args", JSON.parse(out).dig("error", "code")
  end

  def test_the_handoff_writer_also_refuses_in_ci
    script = File.expand_path("../scripts/cf_explore_handoff.rb", __dir__)
    _out, _err, status = Open3.capture3({ "CI" => "1" }, RbConfig.ruby, script, "build", @root)
    assert_equal 2, status.exitstatus
  end
end
