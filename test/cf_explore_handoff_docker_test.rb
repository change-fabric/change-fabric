# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require "socket"
require "fileutils"
require_relative "../scripts/cf_explore"

# The full bundle from a real session: a pinned browserless container drives a
# fixture page that holds secrets (a password, a card number, an SSN-shaped
# value, a bearer token in a console error, a failing request carrying a
# header and a secret query parameter) and an off-limits panel reached without
# a request. After a stop the bundle must hold handoff.pdf (printed by a
# separate renderer container) and session.webm (encoded in the pinned ffmpeg
# container), both non-empty, and not one secret anywhere on disk. Skips
# without Docker or Node.
class CfExploreHandoffDockerTest < Minitest::Test
  SECRETS = %w[hunter2-PW 4242424242424242 123-45-6789 SECRETBEARER123456 TOKENSECRET9 SESSIONSECRET9 HEADERSECRET9999 STARTTOKEN7 Secret-admin-action ACCESSTOK9].freeze

  PAGE = <<~HTML
    <!doctype html><title>Shop</title><h1>Shop</h1>
    <label>Password <input type="password" id="pw"></label>
    <label>Card number <input id="cc" autocomplete="cc-number"></label>
    <label>Memo <input id="memo"></label>
    <label for="credential">Access token</label><input id="credential">
    <button id="probe-cc" onclick="this.textContent = 'cc-filter:' + getComputedStyle(document.getElementById('cc')).filter">Probe card</button>
    <button id="probe-memo" onclick="this.textContent = 'memo-filter:' + getComputedStyle(document.getElementById('memo')).filter">Probe memo</button>
    <button onclick="console.error('upstream rejected Authorization: Bearer SECRETBEARER123456 at ' + location.origin + '/api/pay?token=TOKENSECRET9&ok=1')">Report error</button>
    <button onclick="fetch('/api/fail?session=SESSIONSECRET9&x=1', { headers: { Authorization: 'Bearer HEADERSECRET9999' } })">Failing call</button>
    <button onclick="history.pushState({}, '', '/admin/panel'); document.title = 'Admin panel'; document.body.innerHTML = '<h1>Admin panel</h1><button>Secret-admin-action</button>'">Open admin</button>
  HTML

  def setup
    skip "docker not available" unless ChangeDocker.available?
    skip "node not available" unless system("node", "--version", out: File::NULL, err: File::NULL)
    @env = ENV.to_h.slice("CI", "GITHUB_ACTIONS", "CF_QA_SESSIONS_DIR", "CF_EXPLORE_MEDIA")
    %w[CI GITHUB_ACTIONS].each { |name| ENV.delete(name) }
    @root = Dir.mktmpdir("cf-handoff-docker")
    ENV["CF_QA_SESSIONS_DIR"] = @root
    ENV["CF_EXPLORE_MEDIA"] = "1"
    @server = TCPServer.new("0.0.0.0", 0)
    @port = @server.addr[1]
    @thread = Thread.new { serve }
    @dir = nil
  end

  def teardown
    CfExplore.kill(@dir) if @dir && CfExplore::ACTIVE_STATES.include?(CfExplore.read_session(@dir)["state"])
    @thread&.kill
    @server&.close
    %w[CI GITHUB_ACTIONS CF_QA_SESSIONS_DIR CF_EXPLORE_MEDIA].each { |name| @env.key?(name) ? ENV[name] = @env[name] : ENV.delete(name) } if @env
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
    path = socket.gets.to_s.split[1].to_s
    while (line = socket.gets) && line != "\r\n"; end
    status = path.start_with?("/api/fail") ? "500 Internal Server Error" : "200 OK"
    body = path.start_with?("/api/") ? "nope" : PAGE
    socket.write("HTTP/1.1 #{status}\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
    socket.close
  end

  def ref_for(snapshot, role, name)
    node = snapshot["nodes"].find { |n| n["role"] == role && n["name"] == name }
    refute_nil node, "no #{role} #{name.inspect} in #{snapshot["nodes"].map { |n| [ n["role"], n["name"] ] }.inspect}"
    node["ref"]
  end

  def click(name)
    CfExplore.act(@dir, op: "click", ref: ref_for(CfExplore.observe(@dir), "button", name))
  end

  def fill(name, value)
    CfExplore.act(@dir, op: "fill", ref: ref_for(CfExplore.observe(@dir), "textbox", name), value: value)
  end

  # charter.json is the approved input kept verbatim so a session can be replayed
  # (the daemon navigates its start_url); it is never part of what is posted.
  def text_files(dir)
    Dir.glob(File.join(dir, "**", "*")).select { |path| File.file?(path) && path.match?(/\.(jsonl?|md|log|ffconcat)\z/) && File.basename(path) != "charter.json" }
  end

  def test_a_real_session_ends_in_a_bundle_with_pdf_and_video_and_not_one_secret
    charter = { "lens" => "qa", "mission" => "Probe the shop", "persona" => "an engineer", "area" => "/", "timebox_min" => 10,
                "step_budget" => 30, "off_limits" => [ "url:*/admin/*" ], "environment" => "local", "allow_writes" => false,
                "allowed_origins" => [ "http://localhost:#{@port}" ], "start_url" => "http://localhost:#{@port}/?token=STARTTOKEN7" }
    result = CfExplore.start(charter, project_repo_pair: [ "proj", "repo" ])
    @dir = result["dir"]

    fill("Password", "hunter2-PW")
    fill("Card number", "4242424242424242")
    fill("Memo", "123-45-6789")
    # A secret named only by its label: typed by fill and by key presses.
    fill("Access token", "ACCESSTOK9")
    CfExplore.act(@dir, op: "press", ref: ref_for(CfExplore.observe(@dir), "textbox", "Access token"), value: "Q")
    CfExplore.act(@dir, op: "press", value: "Z")
    snap = CfExplore.observe(@dir)
    assert_equal "[redacted]", snap["nodes"].find { |n| n["name"] == "Access token" }["value"]
    assert_equal "[redacted]", snap["nodes"].find { |n| n["name"] == "Password" }["value"]
    assert_equal "[redacted]", snap["nodes"].find { |n| n["name"] == "Card number" }["value"]
    assert_equal "[redacted]", snap["nodes"].find { |n| n["name"] == "Memo" }["value"], "an SSN-shaped value is redacted wherever it sits"

    click("Probe card")
    click("Probe memo")
    probes = CfExplore.observe(@dir)["nodes"].map { |n| n["name"] }
    assert_includes probes, "cc-filter:blur(8px)", "an autocomplete cc-* field is blurred in the page"
    assert_includes probes, "memo-filter:blur(8px)", "a field holding an SSN-shaped value is marked and blurred"

    click("Report error")
    click("Failing call")
    sleep 0.5
    seen = CfExplore.observe(@dir)
    refute_empty seen["console_errors"]
    refute_includes JSON.generate(seen), "SECRETBEARER123456"
    click("Open admin")
    sleep 0.6
    admin = CfExplore.observe(@dir)
    assert admin["off_limits"], "the page matches url:*/admin/*"
    assert_nil admin["screenshot"], "no screenshot on an off-limits page"
    sleep 0.8

    stopped = CfExplore.stop(@dir)
    assert_equal "closed", stopped["state"]
    assert_equal %w[stop_accepting drain flush terminal_status bundle teardown], stopped.dig("finalize", "stages")

    pdf = File.join(@dir, "handoff.pdf")
    webm = File.join(@dir, "session.webm")
    assert_operator File.size(pdf), :>, 1000, "handoff.pdf is rendered and non-empty"
    assert_equal "%PDF", File.binread(pdf, 4)
    assert_operator File.size(webm), :>, 500, "session.webm is encoded and non-empty"
    assert_equal [ 0x1A, 0x45, 0xDF, 0xA3 ], File.binread(webm, 4).bytes, "a WebM (EBML) header"

    text = File.read(File.join(@dir, "handoff.md"))
    [ "## Tested and passed", "## Console errors and failed requests", "- session.webm", "- handoff.pdf" ].each { |part| assert_includes text, part }
    assert_match(/request 500/, text)
    assert_includes text, "Authorization: [redacted]"
    refute_match(/press\("[QZ]"\)/, text, "no keystroke of the label-named secret in the action table")
    refute_includes text, "Bundle notes", "the encode and the render both succeeded"

    SECRETS.each do |secret|
      text_files(@dir).each { |path| refute_includes File.read(path), secret, "#{secret} leaked into #{path}" }
    end
    frames = CfExploreHandoff.read_jsonl(File.join(@dir, "frames.jsonl"))
    refute_empty frames
    frames.each { |row| refute_match(%r{/admin}, row["url"], "no frame while the page was off-limits") }
    steps = CfExploreHandoff.read_jsonl(File.join(@dir, "steps.jsonl"))
    assert_equal 1, steps.count { |row| row["off_limits"] }
    assert_equal [ "[redacted]" ], steps.select { |row| row["op"] == "fill" }.map { |row| row["value"] }.uniq
    assert_equal [ "[redacted]" ], steps.select { |row| row["op"] == "press" }.map { |row| row["value"] }.uniq, "keystrokes into a label-named secret are not logged"

    assert_equal 0o700, File.stat(@dir).mode & 0o777
    %w[screenshots frames].each { |sub| assert_equal 0o700, File.stat(File.join(@dir, sub)).mode & 0o777, sub }
    Dir.glob(File.join(@dir, "**", "*")).select { |path| File.file?(path) }.each do |path|
      assert_equal 0o600, File.stat(path).mode & 0o777, "#{path} is private"
    end
  end
end
