# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "socket"
require "open3"
require "fileutils"
require_relative "../scripts/cf_explore"

# The exploratory engine against a real pinned browserless container: one
# session per test, a static fixture page served from the host (reached by the
# container as host.docker.internal), driven through the same CfExplore calls
# the CLI makes. Covers observe, act, back, reload, throttle, stale refs, the
# origin and write guards, finalization into the minimal bundle, and the
# supervisor's recovery of a session whose daemon died. Skips without Docker
# or Node.
class CfExploreDockerTest < Minitest::Test
  PAGE = <<~HTML
    <!doctype html><title>Fixture</title><h1>Fixture app</h1>
    <a href="/two">Go to two</a>
    <button id="toggle" onclick="this.textContent = 'Toggled'">Toggle</button>
    <button id="save" onclick="fetch('/api/save', { method: 'POST', body: 'x' }).then(() => { this.textContent = 'Saved' }).catch(() => { this.textContent = 'Save failed' })">Save</button>
    <label>Name <input id="name"></label>
    <div contenteditable="true" role="textbox" aria-label="Notes" oninput="document.getElementById('echo').textContent = 'len:' + this.textContent.length"></div>
    <button id="echo">len:0</button>
    <input id="ctl" aria-label="Controlled">
    <button id="ctlecho">ctl:</button>
    <script>
      // A framework-style controlled input: a programmatic value assignment
      // updates its tracker, so the input event that follows looks like no change.
      const ctl = document.getElementById('ctl'); let tracked = ''
      const desc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')
      Object.defineProperty(ctl, 'value', { configurable: true, get() { return desc.get.call(this) }, set(v) { tracked = String(v); desc.set.call(this, v) } })
      ctl.addEventListener('input', () => {
        const cur = desc.get.call(ctl)
        if (cur !== tracked) { tracked = cur; document.getElementById('ctlecho').textContent = 'ctl:' + cur }
      })
    </script>
    <a href="/popup" target="_blank">Open in new tab</a>
    <button onclick="window.open('/popup')">Pop out</button>
    <button onclick="try { new WebSocket('ws://evil.example.com/x'); this.textContent = 'Socket opened' } catch (e) { this.textContent = 'Socket blocked' }">Open socket</button>
  HTML
  TWO = "<!doctype html><title>Two</title><h1>Page two</h1><button>Delete account</button>"

  def setup
    skip "docker not available" unless ChangeDocker.available?
    skip "node not available" unless system("node", "--version", out: File::NULL, err: File::NULL)
    # The engine refuses under CI; these tests stand in for a local session, so
    # the daemon and the bundle writer it spawns must not see the CI variables.
    @ci_env = ENV.to_h.slice("CI", "GITHUB_ACTIONS")
    @ci_env.each_key { |name| ENV.delete(name) }
    @root = Dir.mktmpdir("cf-explore-docker")
    @old_root = ENV["CF_QA_SESSIONS_DIR"]
    ENV["CF_QA_SESSIONS_DIR"] = @root
    @old_media = ENV["CF_EXPLORE_MEDIA"]
    ENV["CF_EXPLORE_MEDIA"] = "0"
    @posts = []
    @server = TCPServer.new("0.0.0.0", 0)
    @port = @server.addr[1]
    @thread = Thread.new { serve }
    @sessions = []
  end

  def teardown
    (@sessions || []).each do |dir|
      CfExplore.kill(dir) if CfExplore::ACTIVE_STATES.include?(CfExplore.read_session(dir)["state"])
    rescue StandardError
      nil
    end
    @thread&.kill
    @server&.close
    ENV["CF_QA_SESSIONS_DIR"] = @old_root
    ENV.delete("CF_EXPLORE_IDLE_MS")
    ENV["CF_EXPLORE_MEDIA"] = @old_media
    (@ci_env || {}).each { |name, value| ENV[name] = value }
    FileUtils.rm_rf(@root) if @root
  end

  def serve
    loop do
      client = @server.accept
      Thread.new(client) { |socket| respond(socket) }
    end
  rescue IOError, Errno::EBADF
    nil
  end

  def respond(socket)
    request = socket.gets.to_s
    method, path = request.split
    while (line = socket.gets) && line != "\r\n"; end
    @posts << path if method == "POST"
    body = case path
    when "/two" then TWO
    when "/popup" then "<!doctype html><title>Popup</title><h1>Popup page</h1>"
    when "/api/save" then "ok"
    else PAGE
    end
    socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
    socket.close
  end

  def charter(overrides = {})
    { "lens" => "qa", "mission" => "Probe the fixture page", "persona" => "an engineer", "area" => "/",
      "timebox_min" => 10, "step_budget" => 30, "off_limits" => [], "environment" => "local", "allow_writes" => false,
      "allowed_origins" => [ "http://localhost:#{@port}" ], "start_url" => "http://localhost:#{@port}/" }.merge(overrides)
  end

  def begin_session(overrides = {})
    result = CfExplore.start(charter(overrides), project_repo_pair: [ "proj", "repo" ])
    @sessions << result["dir"]
    result["dir"]
  end

  def ref_for(snapshot, role, name)
    node = snapshot["nodes"].find { |n| n["role"] == role && n["name"] == name }
    refute_nil node, "no #{role} #{name.inspect} in #{snapshot["nodes"].inspect}"
    node["ref"]
  end

  def steps(dir) = CfExploreHandoff.read_jsonl(File.join(dir, "steps.jsonl"))

  def container_names = `docker ps -a --filter name=cf-explore- --format '{{.Names}}'`.split

  def test_observe_act_back_reload_and_finalize_into_the_minimal_bundle
    dir = begin_session
    session = CfExplore.read_session(dir)
    assert_equal "ready", session["state"]
    assert_equal 0o700, File.stat(dir).mode & 0o777
    assert_includes container_names, session["container"]

    snap = CfExplore.observe(dir)
    assert_equal "Fixture", snap["title"]
    assert_match(/host\.docker\.internal/, snap["url"])
    assert File.file?(File.join(dir, snap["screenshot"]))
    toggle = ref_for(snap, "button", "Toggle")

    CfExplore.act(dir, op: "click", ref: toggle)
    snap = CfExplore.observe(dir)
    ref_for(snap, "button", "Toggled")
    old_ref = toggle
    error = assert_raises(CfExplore::Error) { CfExplore.act(dir, op: "click", ref: old_ref) }
    assert_equal "stale_ref", error.code

    CfExplore.act(dir, op: "fill", ref: ref_for(snap, "textbox", "Name"), value: "Ada")
    snap = CfExplore.observe(dir)
    assert_equal "Ada", snap["nodes"].find { |n| n["role"] == "textbox" && n["name"] == "Name" }["value"]

    CfExplore.act(dir, op: "click", ref: ref_for(snap, "link", "Go to two"))
    assert_equal "Two", CfExplore.observe(dir)["title"]
    CfExplore.act(dir, op: "back")
    assert_equal "Fixture", CfExplore.observe(dir)["title"]
    CfExplore.act(dir, op: "reload")
    snap = CfExplore.observe(dir)
    ref_for(snap, "button", "Toggle")
    CfExplore.act(dir, op: "throttle", value: "slow3g")
    assert_equal "slow3g", CfExplore.observe(dir)["throttle"]
    CfExplore.act(dir, op: "throttle", value: "none")

    finding = CfExplore.add_finding(dir, { "title" => "Toggle sticks", "triage" => "bug", "repro_steps" => [ "Click Toggle" ] })
    assert_equal "F-001", finding["id"]
    assert File.file?(CfExplore.stub(dir, "F-001"))

    result = CfExplore.stop(dir)
    assert_equal "closed", result["state"]
    assert_equal "stop", result.dig("terminal", "reason")
    assert_equal %w[stop_accepting drain flush terminal_status bundle teardown], result.dig("finalize", "stages")
    handoff = File.read(File.join(dir, "handoff.md"))
    assert_includes handoff, "## Gaps and risks for the human"
    assert_includes handoff, "F-001"
    refute_includes container_names, session["container"]
    assert_equal "closed", CfExplore.stop(dir)["state"], "stop is idempotent"
    error = assert_raises(CfExplore::Error) { CfExplore.observe(dir) }
    assert_equal "dead_session", error.code
  end

  def test_navigation_outside_allowed_origins_is_blocked_and_reported
    dir = begin_session
    error = assert_raises(CfExplore::Error) { CfExplore.act(dir, op: "goto", value: "https://example.com/") }
    assert_equal "origin_not_allowed", error.code
    blocked = steps(dir).select { |row| row["op"] == "blocked" }
    assert_equal [ "origin_not_allowed" ], blocked.map { |row| row["reason"] }
    assert_match(/Fixture/, CfExplore.observe(dir)["title"])
  end

  def test_popups_open_in_place_so_the_guard_still_covers_them
    dir = begin_session
    CfExplore.act(dir, op: "click", ref: ref_for(CfExplore.observe(dir), "link", "Open in new tab"))
    assert_equal "Popup", CfExplore.observe(dir)["title"]
    CfExplore.act(dir, op: "back")
    CfExplore.act(dir, op: "click", ref: ref_for(CfExplore.observe(dir), "button", "Pop out"))
    sleep 0.5
    assert_equal "Popup", CfExplore.observe(dir)["title"]
    assert_empty steps(dir).select { |row| row["op"] == "popup_blocked" }
  end

  def test_stop_waits_for_an_action_already_running_before_building_the_bundle
    dir = begin_session
    CfExplore.observe(dir)
    worker = Thread.new { CfExplore.act(dir, op: "reload") }
    sleep 0.15
    result = CfExplore.stop(dir)
    assert_equal "closed", result["state"]
    assert_equal "reload", worker.value.then { steps(dir).find { |row| row["op"] == "reload" }&.fetch("op") }
    assert_includes File.read(File.join(dir, "handoff.md")), "| reload |"
  end

  def test_a_websocket_to_an_origin_outside_the_charter_is_refused_in_the_page
    dir = begin_session
    CfExplore.act(dir, op: "click", ref: ref_for(CfExplore.observe(dir), "button", "Open socket"))
    ref_for(CfExplore.observe(dir), "button", "Socket blocked")
  end

  def test_enter_on_the_focused_element_passes_the_same_guards_as_a_click
    dir = begin_session("start_url" => "http://localhost:#{@port}/two")
    CfExplore.act(dir, op: "press", value: "Tab")
    error = assert_raises(CfExplore::Error) { CfExplore.act(dir, op: "press", value: "Enter") }
    assert_equal "needs_approval", error.code
    CfExplore.act(dir, op: "press", value: "Enter", approved: true)

    guarded = begin_session("start_url" => "http://localhost:#{@port}/two", "off_limits" => [ "selector:button" ])
    CfExplore.act(guarded, op: "press", value: "Tab")
    error = assert_raises(CfExplore::Error) { CfExplore.act(guarded, op: "press", value: "Enter") }
    assert_equal "off_limits", error.code
    error = assert_raises(CfExplore::Error) { CfExplore.act(guarded, op: "press", value: "x") }
    assert_equal "off_limits", error.code
    CfExplore.act(guarded, op: "press", value: "Tab")
  end

  def test_clearing_a_contenteditable_field_emits_an_input_event
    dir = begin_session
    notes = ref_for(CfExplore.observe(dir), "textbox", "Notes")
    CfExplore.act(dir, op: "fill", ref: notes, value: "abc")
    snap = CfExplore.observe(dir)
    ref_for(snap, "button", "len:3")
    CfExplore.act(dir, op: "fill", ref: ref_for(snap, "textbox", "Notes"), value: "")
    ref_for(CfExplore.observe(dir), "button", "len:0")
  end

  def test_clearing_a_controlled_input_goes_through_real_input
    dir = begin_session
    snap = CfExplore.observe(dir)
    CfExplore.act(dir, op: "fill", ref: ref_for(snap, "textbox", "Controlled"), value: "abc")
    snap = CfExplore.observe(dir)
    ref_for(snap, "button", "ctl:abc")
    CfExplore.act(dir, op: "fill", ref: ref_for(snap, "textbox", "Controlled"), value: "")
    ref_for(CfExplore.observe(dir), "button", "ctl:")
  end

  def test_a_relative_session_store_override_still_starts_a_session
    Dir.chdir(@root) do
      ENV["CF_QA_SESSIONS_DIR"] = "./relative-store"
      dir = begin_session
      assert dir.start_with?("/")
      assert_equal "Fixture", CfExplore.observe(dir)["title"]
    end
  end

  def test_secret_query_values_never_reach_the_step_log
    dir = begin_session("start_url" => "http://localhost:#{@port}/?token=startsecret")
    CfExplore.act(dir, op: "goto", value: "http://localhost:#{@port}/two?token=gotosecret&page=2")
    log = File.read(File.join(dir, "steps.jsonl"))
    refute_includes log, "startsecret"
    refute_includes log, "gotosecret"
    assert_includes log, "token=redacted"
    assert_includes log, "page=2"
  end

  def test_the_session_is_on_its_start_page_when_start_returns
    dir = begin_session
    assert_equal "Fixture", CfExplore.observe(dir)["title"]
    assert_equal [ true ], steps(dir).select { |row| row["op"] == "goto" }.map { |row| row["start"] }
  end

  def test_a_risky_action_needs_approval_and_the_step_budget_is_enforced
    dir = begin_session("step_budget" => 2)
    CfExplore.act(dir, op: "click", ref: ref_for(CfExplore.observe(dir), "link", "Go to two"))
    snap = CfExplore.observe(dir)
    delete = ref_for(snap, "button", "Delete account")
    error = assert_raises(CfExplore::Error) { CfExplore.act(dir, op: "click", ref: delete) }
    assert_equal "needs_approval", error.code
    CfExplore.act(dir, op: "click", ref: delete, approved: true)
    error = assert_raises(CfExplore::Error) { CfExplore.act(dir, op: "reload") }
    assert_equal "budget_exhausted", error.code
  end

  def test_writes_are_blocked_outside_local_unless_the_charter_allows_them
    staging = charter("environment" => "staging")
    dir = CfExplore.start(staging, project_repo_pair: [ "proj", "repo" ])["dir"]
    @sessions << dir
    CfExplore.act(dir, op: "click", ref: ref_for(CfExplore.observe(dir), "button", "Save"))
    sleep 0.5
    assert_empty @posts
    assert_includes steps(dir).select { |row| row["op"] == "blocked" }.map { |row| row["reason"] }, "write_blocked"
    CfExplore.stop(dir)

    open_dir = CfExplore.start(staging.merge("allow_writes" => true), project_repo_pair: [ "proj", "repo" ])["dir"]
    @sessions << open_dir
    CfExplore.act(open_dir, op: "click", ref: ref_for(CfExplore.observe(open_dir), "button", "Save"))
    sleep 0.5
    assert_equal [ "/api/save" ], @posts
  end

  def test_an_idle_session_finalizes_itself
    ENV["CF_EXPLORE_IDLE_MS"] = "1500"
    dir = begin_session
    CfExplore.observe(dir)
    deadline = Time.now + 40
    sleep 0.5 until CfExplore::TERMINAL_STATES.include?(CfExplore.read_session(dir)["state"]) || Time.now > deadline
    session = CfExplore.read_session(dir)
    assert_equal "closed", session["state"]
    assert_equal "idle", session.dig("terminal", "reason")
    assert File.file?(File.join(dir, "handoff.md"))
    refute_includes container_names, session["container"]
  end

  def test_a_dead_daemon_is_a_named_error_and_the_supervisor_recovers_the_session
    dir = begin_session
    CfExplore.observe(dir)
    session = CfExplore.read_session(dir)
    Process.kill("KILL", session["pid"])
    sleep 0.3
    error = assert_raises(CfExplore::Error) { CfExplore.observe(dir) }
    assert_equal "dead_session", error.code
    assert_includes error.message, dir
    assert_includes container_names, session["container"], "the container outlives its daemon until reaped"

    recovered = CfExplore.reap
    assert_equal [ session["id"] ], recovered
    after = CfExplore.read_session(dir)
    assert_equal "abandoned", after["state"]
    assert File.file?(File.join(dir, "handoff.md"))
    refute_includes container_names, session["container"]
  end

  def test_the_label_sweep_removes_a_container_past_its_deadline
    dir = begin_session
    session = CfExplore.read_session(dir)
    removed = ChangeDocker.sweep_expired_explore(now: Time.at(session["deadline"] + 1))
    assert_equal [ [ session["container"], session["id"] ] ], removed
    refute_includes container_names, session["container"]
  end
end
