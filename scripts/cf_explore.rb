#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'open3'
require 'optparse'
require 'securerandom'
require 'socket'
require 'time'
require 'uri'
require 'rbconfig'
require_relative 'change_docker'
require_relative 'cf_explore_handoff'

# The exploratory QA engine: a charter in, a session of observe and act turns
# against one ephemeral browserless container, findings and a bundle out. This
# is the CLI a skill (or `claude -p`) drives; the browser itself is held by one
# detached daemon per session (cf_explore_cdp.js) so the page persists between
# turns. Contract: skills/qa/reference/engine-contract.md.
#
# It never runs in CI and never writes a gate record: exploratory QA is advice
# for a human, not a check (PRINCIPLES.md, "Exploratory QA never gates").
#
#   charter --text "<free text>" [--lens qa|uat]
#   start --charter <file> [--backend session|claude-p|api] [--max-usd N] [--allow-production]
#   observe <session>          act <session> --do <op> [--ref r] [--value v] [--approved]
#   finding <session> --json <file>     stub <session> --finding <id>
#   verdict <session> --json <file>   (uat lens: one verdict per acceptance criterion)
#   stop|status|kill|recover <session>
module CfExplore
  class Error < StandardError
    attr_reader :code, :extra

    def initialize(code, message, extra = {})
      super(message)
      @code = code
      @extra = extra
    end
  end

  LENSES = %w[qa uat].freeze
  ENVIRONMENTS = %w[local preview staging production].freeze
  TRIAGE = %w[bug by-design cant-reproduce needs-info].freeze
  BACKENDS = %w[session claude-p api].freeze
  ACT_OPS = %w[click fill press goto back reload throttle].freeze
  ACTIVE_STATES = %w[starting ready finalizing].freeze
  TERMINAL_STATES = %w[closed failed abandoned].freeze
  LOCAL_HOSTS = %w[localhost 127.0.0.1 [::1] host.docker.internal].freeze
  DAEMON = File.expand_path('cf_explore_cdp.js', __dir__)
  HANDOFF = File.expand_path('cf_explore_handoff.rb', __dir__)
  GRACE_MIN = 5
  # Dir.chdir with a block is process-wide; two threads talking to daemons at once must not overlap in it.
  CHDIR_LOCK = Mutex.new
  STARTING_GRACE_S = 120
  CONTAINER_PREFIX = 'cf-explore-'
  LIMITS = { timebox_min: 240, step_budget: 500 }.freeze
  RETENTION_DAYS = 30
  USAGE = <<~TEXT
    usage: cf_explore.rb <command>
      charter --text "<free text>" [--lens qa|uat]
      start --charter <file> [--backend session|claude-p|api] [--max-usd N] [--allow-production]
      observe <session>
      act <session> --do click|fill|press|goto|back|reload|throttle [--ref R] [--value V] [--approved]
      finding <session> --json <file>
      verdict <session> --json <file>
      stub <session> --finding <id>
      stop|status|kill|recover <session>
  TEXT
  URL_PATTERN = %r{https?://(?:\[[0-9A-Fa-f:.]+\])?[^\s)>\]\["']*}

  module_function

  def sessions_root
    File.expand_path(ENV['CF_QA_SESSIONS_DIR'] || File.join(Dir.home, '.claude', 'cf', 'qa-sessions'))
  end

  def in_ci?
    %w[CI GITHUB_ACTIONS].any? { |name| !ENV[name].to_s.empty? }
  end

  def slug(text) = text.to_s.gsub(/[^A-Za-z0-9_.-]/, '-')

  # <project>/<repo> for the session store: the git remote's owner and name, or
  # the checkout's parent and basename when there is no remote.
  def project_repo(cwd = Dir.pwd)
    remote, = Open3.capture2e('git', '-C', cwd, 'remote', 'get-url', 'origin')
    match = remote.strip.match(%r{[:/]([^/:]+)/([^/]+?)(?:\.git)?\z})
    return [ slug(match[1]), slug(match[2]) ] if match

    top, status = Open3.capture2e('git', '-C', cwd, 'rev-parse', '--show-toplevel')
    top = status.success? ? top.strip : cwd
    [ slug(File.basename(File.dirname(top))), slug(File.basename(top)) ]
  rescue SystemCallError
    [ slug(File.basename(File.dirname(cwd))), slug(File.basename(cwd)) ]
  end

  # ---- charter ------------------------------------------------------------

  def origin_of(url)
    uri = URI.parse(url)
    return nil unless uri.is_a?(URI::HTTP) && uri.host

    "#{uri.scheme}://#{uri.host}#{uri.port == uri.default_port ? '' : ":#{uri.port}"}"
  rescue URI::InvalidURIError
    nil
  end

  def local_origin?(origin)
    LOCAL_HOSTS.include?(URI.parse(origin).host)
  rescue URI::InvalidURIError
    false
  end

  def area_of(url)
    path = URI.parse(url).path.to_s
    path.empty? ? '/' : path
  rescue URI::InvalidURIError
    'unspecified'
  end

  def guess_environment(text, origins)
    return 'production' if text.match?(/\bprod(uction)?\b/i)

    origins.all? { |origin| local_origin?(origin) } ? 'local' : 'staging'
  end

  # A draft for the human to approve, built without a model: free text in, the
  # structured fields filled from what the text itself says, the rest defaulted
  # and listed under `notes` as the questions only the human can answer.
  def draft_charter(text, lens: 'qa')
    raise Error.new('bad_args', "lens must be one of #{LENSES.join(', ')}") unless LENSES.include?(lens)

    urls = text.scan(URL_PATTERN).map { |url| url.sub(/[.,;]+\z/, '') }
    origins = urls.filter_map { |url| origin_of(url) }.uniq
    env = guess_environment(text, origins)
    uat = lens == 'uat'
    charter = { 'lens' => lens, 'mission' => text.strip, 'persona' => uat ? 'the real user this story is for' : 'an engineer probing edge cases near the change',
                'area' => urls.first ? area_of(urls.first) : 'unspecified',
                'timebox_min' => uat ? 30 : 20, 'step_budget' => uat ? 80 : 60, 'off_limits' => [],
                'allowed_origins' => origins, 'environment' => env, 'allow_writes' => false }
    charter['start_url'] = urls.first if urls.first
    charter['criteria'] = [] if uat
    notes = []
    notes << 'List each acceptance criterion in criteria; the session records one verdict (met, not-met or unclear) for each.' if uat
    notes << 'Name the app origin(s) in allowed_origins; the draft found none.' if origins.empty?
    notes << 'Environment looks like production: it is refused unless the human confirms and start gets --allow-production.' if env == 'production'
    notes << 'Confirm the persona, the timebox, the step budget and the off_limits list.'
    charter['notes'] = notes
    charter
  end

  # Returns a list of human-readable problems; empty means the charter is valid.
  def validate_charter(charter, allow_production: false)
    return [ 'charter must be a JSON object' ] unless charter.is_a?(Hash)

    errors = []
    %w[mission persona area].each { |key| errors << "#{key} is required" if charter[key].to_s.strip.empty? }
    errors << "lens must be one of #{LENSES.join(', ')}" unless LENSES.include?(charter['lens'])
    errors << "environment must be one of #{ENVIRONMENTS.join(', ')}" unless ENVIRONMENTS.include?(charter['environment'])
    LIMITS.each do |key, max|
      value = charter[key.to_s]
      errors << "#{key} must be an integer from 1 to #{max}" unless value.is_a?(Integer) && value.between?(1, max)
    end
    errors.concat(origin_errors(charter))
    errors << 'off_limits must be an array of strings' unless charter['off_limits'].is_a?(Array) && charter['off_limits'].all?(String)
    errors << 'allow_writes must be true or false' unless [ true, false, nil ].include?(charter['allow_writes'])
    errors.concat(criteria_errors(charter))
    errors << 'redact_params must be an array of strings' if charter.key?('redact_params') && !(charter['redact_params'].is_a?(Array) && charter['redact_params'].all?(String))
    errors << 'start_url must be inside allowed_origins' if charter['start_url'] && !Array(charter['allowed_origins']).include?(origin_of(charter['start_url'].to_s))
    if charter['environment'] == 'production' && !allow_production
      errors << 'environment production is refused; the human must confirm it and start must be given --allow-production'
    end
    errors
  end

  # The uat lens walks acceptance criteria, so it needs at least one; the qa
  # lens may carry none.
  def criteria_errors(charter)
    criteria = charter['criteria']
    return charter['lens'] == 'uat' ? [ 'criteria must list at least one acceptance criterion for the uat lens' ] : [] if criteria.nil?

    ok = criteria.is_a?(Array) && criteria.all? { |item| item.is_a?(String) && !item.strip.empty? }
    return [ 'criteria must be an array of non-empty strings' ] unless ok

    charter['lens'] == 'uat' && criteria.empty? ? [ 'criteria must list at least one acceptance criterion for the uat lens' ] : []
  end

  def origin_errors(charter)
    origins = charter['allowed_origins']
    return [ 'allowed_origins must be a non-empty array of origins' ] unless origins.is_a?(Array) && !origins.empty?

    bad = origins.reject { |origin| origin.is_a?(String) && origin_of(origin) == origin }
    bad.empty? ? [] : [ "allowed_origins must be bare origins such as https://app.example.com, got #{bad.join(', ')}" ]
  end

  # ---- session store ------------------------------------------------------

  def read_json(path)
    JSON.parse(File.read(path))
  rescue Errno::ENOENT
    {}
  end

  def write_json(path, data)
    tmp = "#{path}.tmp#{Process.pid}"
    File.write(tmp, JSON.pretty_generate(data), perm: 0o600)
    File.rename(tmp, path)
  end

  def session_file(dir) = File.join(dir, 'session.json')
  def read_session(dir) = read_json(session_file(dir))

  def patch_session(dir, patch)
    write_json(session_file(dir), read_session(dir).merge(patch))
  end

  def new_session_id(now = Time.now) = "#{now.utc.strftime('%Y%m%d-%H%M%S')}-#{SecureRandom.hex(3)}"

  # A session reference is a directory holding session.json, or an id found
  # under this repo's store first, then anywhere in the store.
  def resolve_session(ref)
    raise Error.new('bad_args', 'a session id or directory is required') if ref.to_s.empty?
    return File.expand_path(ref) if File.file?(session_file(ref))

    project, repo = project_repo
    own = File.join(sessions_root, project, repo, ref)
    return own if File.file?(session_file(own))

    found = Dir.glob(File.join(sessions_root, '*', '*', ref)).find { |dir| File.file?(session_file(dir)) }
    found || raise(Error.new('no_session', "no session #{ref} under #{sessions_root}"))
  end

  def pid_alive?(pid)
    pid.to_i.positive? && ChangeDocker.pid_alive?(pid.to_i)
  end

  # ---- start --------------------------------------------------------------

  def start(charter, backend: 'session', max_usd: nil, allow_production: false, project_repo_pair: project_repo)
    errors = validate_charter(charter, allow_production: allow_production)
    raise Error.new('bad_charter', errors.join('; '), errors: errors) unless errors.empty?

    backend_settings(backend, max_usd)
    raise Error.new('no_docker', 'docker is not available') unless ChangeDocker.available?

    reap
    prune_expired
    id = new_session_id
    dir = File.join(sessions_root, *project_repo_pair, id)
    FileUtils.mkdir_p(dir, mode: 0o700)
    File.chmod(0o700, dir)
    write_json(File.join(dir, 'charter.json'), charter.reject { |key, _| key == 'notes' })
    File.write(File.join(dir, 'findings.jsonl'), '', perm: 0o600)
    now = Time.now
    deadline = now.to_i + ((charter['timebox_min'] + GRACE_MIN) * 60)
    name = "#{CONTAINER_PREFIX}#{id}"
    write_json(session_file(dir), { 'id' => id, 'state' => 'starting', 'started_at' => now.utc.iso8601, 'deadline' => deadline,
                                    'container' => name, 'backend' => backend, 'cost_ceiling_usd' => max_usd,
                                    'allow_production' => allow_production, 'dir' => dir })
    boot_daemon(dir, id, name, deadline)
    { 'session' => id, 'dir' => dir, 'state' => 'ready', 'step_budget' => charter['step_budget'], 'timebox_min' => charter['timebox_min'] }
  end

  # The api backend is the only one with a cost; it must carry a ceiling. The
  # session and claude-p backends run on the subscription and take none.
  def backend_settings(backend, max_usd)
    raise Error.new('bad_args', "backend must be one of #{BACKENDS.join(', ')}") unless BACKENDS.include?(backend)
    raise Error.new('bad_args', 'the api backend needs --max-usd greater than zero') if backend == 'api' && !(max_usd.to_f.positive?)
    raise Error.new('bad_args', '--max-usd applies only to --backend api') if backend != 'api' && max_usd
  end

  def boot_daemon(dir, id, name, deadline)
    labels = { ChangeDocker::EXPLORE_SESSION_LABEL => id, ChangeDocker::EXPLORE_DEADLINE_LABEL => deadline,
               ChangeDocker::EXPLORE_DIR_LABEL => dir }
    begin
      browser = ChangeDocker.start_persistent_browserless(name: name, labels: labels)
    rescue StandardError => e
      patch_session(dir, 'state' => 'failed', 'error' => e.message)
      raise Error.new('container_failed', e.message)
    end
    begin
      pid = spawn_daemon(dir, browser.ws_endpoint)
      patch_session(dir, 'daemon_pid' => pid)
      await_ready(dir, pid, name)
    rescue Error => e
      # Whatever failed after the container started, the container must not
      # outlive the failed start with no daemon to enforce its deadlines.
      ChangeDocker.remove(name)
      patch_session(dir, 'state' => 'failed', 'error' => e.message) unless read_session(dir)['state'] == 'failed'
      raise
    end
  end

  def spawn_daemon(dir, ws)
    log = File.join(dir, 'daemon.log')
    Process.spawn({ 'CF_EXPLORE_WS' => ws }, 'node', DAEMON, '--session-dir', dir, '--handoff', HANDOFF, '--ruby', RbConfig.ruby,
                  in: File::NULL, out: [ log, 'a', 0o600 ], err: [ log, 'a', 0o600 ], pgroup: true).tap { |pid| DAEMON_WAITERS[pid] = Process.detach(pid) }
  rescue SystemCallError => e
    raise Error.new('no_node', "cannot launch the session daemon: #{e.message}")
  end

  # Measured time to ready: about 0.5 s idle and at most 3.3 s with every core
  # saturated. The daemon's own first-page wait is 15 s (NAV_WAIT_MS), so 60 s
  # of wall clock leaves wide headroom and still fails a hung CDP handshake.
  READY_WAIT_S = 60
  LOG_TAIL_LINES = 20
  # pid to its Process.detach thread, so a daemon that dies at boot reports its exit.
  DAEMON_WAITERS = {}

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # Bounded by wall clock, not a poll count, so a slow poll never stretches
  # the wait. Any failure names what was seen, because the session dir and its
  # daemon.log may be gone by the time anyone reads the error.
  def await_ready(dir, pid, container, wait: READY_WAIT_S, pause: 0.25)
    started = monotonic
    loop do
      session = read_session(dir)
      return session.tap { DAEMON_WAITERS.delete(pid) } if session['state'] == 'ready'

      alive = pid_alive?(pid)
      elapsed = monotonic - started
      if session['state'] == 'failed' || !alive || elapsed >= wait
        ChangeDocker.remove(container)
        # The session just read decides: reading it again here cost one more
        # poll past the deadline.
        patch_session(dir, 'state' => 'failed') unless session['state'] == 'failed'
        raise Error.new('daemon_failed', ready_failure(dir, pid, session, alive, elapsed, wait), dir: dir)
      end
      sleep [ pause, wait - elapsed ].min
    end
  end

  def ready_failure(dir, pid, session, alive, elapsed, wait)
    log = File.join(dir, 'daemon.log')
    why = "the session daemon did not become ready within #{wait} s"
    why = "the session daemon (pid #{pid}) exited#{daemon_exit(pid)}" unless alive
    why = 'the session daemon failed' if session['state'] == 'failed'
    error = session['error'] ? " (#{session['error']})" : ''
    "#{why}#{error}; last state #{session['state'] || 'none'}, pid #{pid} #{alive ? 'alive' : 'dead'}, " \
      "#{format('%.1f', elapsed)} s elapsed; see #{log}\n--- daemon.log tail ---\n#{log_tail(log)}"
  end

  def daemon_exit(pid)
    status = DAEMON_WAITERS.delete(pid)&.join(1)&.value
    return '' unless status

    status.exitstatus ? " with exit #{status.exitstatus}" : " on signal #{status.termsig}"
  end

  def log_tail(path, lines = LOG_TAIL_LINES)
    File.readlines(path).last(lines).join.then { |text| text.empty? ? '(empty)' : text }
  rescue SystemCallError
    '(no daemon.log)'
  end

  # ---- daemon client ------------------------------------------------------

  # One request over the session's Unix socket. A missing socket, a dead pid or
  # a silent daemon is a named error with the session dir, never a hang.
  def request(dir, op, args = {}, generation: nil, timeout: 90)
    session = read_session(dir)
    sock = File.join(dir, 'daemon.sock')
    unless File.socket?(sock) && pid_alive?(session['pid'])
      raise Error.new('dead_session', "the session daemon is gone (state #{session['state'] || 'unknown'}); run cf_explore.rb recover #{dir}", dir: dir)
    end

    id = (Process.clock_gettime(Process::CLOCK_REALTIME, :microsecond))
    reply = exchange(sock, { 'id' => id, 'op' => op, 'args' => args, 'generation' => generation }, timeout, dir)
    return reply['result'] if reply['ok']

    err = reply['error'] || {}
    raise Error.new(err['code'] || 'daemon_error', err['message'] || 'daemon error', err.reject { |key, _| %w[code message].include?(key) })
  end

  def exchange(sock, payload, timeout, dir)
    # A socket path is capped near 100 bytes; a session dir can be deeper, so
    # connect to the relative name from inside the dir.
    conn = CHDIR_LOCK.synchronize { Dir.chdir(File.dirname(sock)) { UNIXSocket.open(File.basename(sock)) } }
    begin
      conn.write("#{JSON.generate(payload)}\n")
      raise Error.new('timeout', "no reply from the session daemon in #{timeout}s", dir: dir) unless conn.wait_readable(timeout)

      line = conn.gets
      raise Error.new('dead_session', 'the session daemon closed the connection', dir: dir) unless line

      JSON.parse(line)
    ensure
      conn.close
    end
  rescue Errno::ECONNREFUSED, Errno::ENOENT, Errno::EPIPE, Errno::ECONNRESET
    raise Error.new('dead_session', "the session daemon is not answering; run cf_explore.rb recover #{dir}", dir: dir)
  end

  # ---- observe / act / finding -------------------------------------------

  def observe(dir) = request(dir, 'observe')

  def acts_run(dir)
    steps = File.join(dir, 'steps.jsonl')
    return 0 unless File.file?(steps)

    CfExploreHandoff.read_jsonl(steps).count { |row| ACT_OPS.include?(row['op']) && !row['start'] }
  end

  # The budget check the CLI makes before any socket call; the daemon makes it
  # again, so a caller that bypasses this file is still refused.
  def budget_error(dir, now: Time.now)
    session = read_session(dir)
    charter = read_json(File.join(dir, 'charter.json'))
    if acts_run(dir) >= charter['step_budget'].to_i
      return Error.new('budget_exhausted', "step budget of #{charter['step_budget']} is spent")
    end

    started = Time.parse(session['started_at'].to_s) rescue nil
    if started && now - started >= charter['timebox_min'].to_i * 60
      return Error.new('timebox_exceeded', "timebox of #{charter['timebox_min']} minutes is spent")
    end
    nil
  end

  def act(dir, op:, ref: nil, value: nil, approved: false)
    raise Error.new('bad_args', "do must be one of #{ACT_OPS.join(', ')}") unless ACT_OPS.include?(op)
    error = budget_error(dir)
    raise error if error

    generation = ref.to_s[/\A(\d+)\./, 1]&.to_i
    args = { 'do' => op, 'ref' => ref, 'value' => value, 'approved' => (approved || nil) }.compact
    request(dir, 'act', args, generation: generation)
  end

  def validate_finding(finding)
    return [ 'finding must be a JSON object' ] unless finding.is_a?(Hash)

    errors = []
    errors << 'title is required' if finding['title'].to_s.strip.empty?
    errors << "triage must be one of #{TRIAGE.join(', ')}" unless TRIAGE.include?(finding['triage'])
    steps = finding['repro_steps']
    errors << 'repro_steps must be a non-empty array of strings' unless steps.is_a?(Array) && !steps.empty? && steps.all?(String)
    errors << 'step_numbers must be an array of integers' if finding.key?('step_numbers') && !(finding['step_numbers'].is_a?(Array) && finding['step_numbers'].all?(Integer))
    errors << 'severity must be low, medium or high' if finding['severity'] && !%w[low medium high].include?(finding['severity'])
    errors
  end

  def add_finding(dir, finding, wait: 450)
    errors = validate_finding(finding)
    raise Error.new('bad_finding', errors.join('; '), errors: errors) unless errors.empty?

    record = append_finding(File.join(dir, 'findings.jsonl'), finding)
    refresh_bundle(dir, wait)
    record
  end

  # Id allocation and the append are one step under an exclusive lock on the
  # file, so concurrent callers never share an id.
  def append_finding(file, finding)
    File.open(file, 'a+', 0o600) do |io|
      io.flock(File::LOCK_EX)
      io.rewind
      record = finding.merge('id' => format('F-%03d', io.each_line.count + 1), 'created_at' => Time.now.utc.iso8601)
      io.puts(JSON.generate(record))
      io.flush
      record
    end
  end

  # A finding accepted while a session is finalizing, or after it ended (the
  # watchdog or idle reaper can close one while the caller is still writing
  # up), must still reach the bundle the human reads: wait out finalization,
  # then rebuild from disk.
  def refresh_bundle(dir, wait)
    deadline = Time.now + wait
    sleep 0.25 while read_session(dir)['state'] == 'finalizing' && Time.now < deadline
    CfExploreHandoff.build(dir, media: CfExploreHandoff.media_enabled?) if TERMINAL_STATES.include?(read_session(dir)['state'])
  end

  # A uat verdict for one acceptance criterion, kept like a finding: appended,
  # then the bundle is rebuilt when the session already ended.
  def add_verdict(dir, verdict, wait: 450)
    result = CfExploreHandoff.add_verdict(dir, verdict)
    raise Error.new('bad_verdict', result.join('; '), errors: result) if result.is_a?(Array)

    refresh_bundle(dir, wait)
    result
  end

  # ---- stub ---------------------------------------------------------------

  # A Playwright spec proposal for a confirmed bug, written into the session
  # dir only. Replaying the finding's steps (or every recorded action) gives a
  # starting point a human edits; the engine never commits it.
  def render_stub(finding, steps)
    selected = Array(finding['step_numbers']).empty? ? steps : steps.select { |row| finding['step_numbers'].include?(row['n']) }
    lines = [ "import { test, expect } from '@playwright/test'", '',
              "// Proposal rendered by cf:explore from finding #{finding['id']}. Review before use; it is never committed for you.",
              "test(#{JSON.generate("#{finding['id']} #{finding['title']}")}, async ({ page }) => {" ]
    selected.each { |row| lines.concat(stub_lines(row)) }
    lines << "  // TODO assert: #{finding['expected'] || finding['actual'] || 'the behavior the finding describes'}"
    lines << '})'
    "#{lines.join("\n")}\n"
  end

  def stub_lines(row)
    target = row['target']
    locator = target && "page.getByRole(#{JSON.generate(target['role'])}, { name: #{JSON.generate(target['name'])} })"
    case row['op']
    when 'goto' then [ "  await page.goto(#{JSON.generate(row['value'] || row['url'])})" ]
    when 'click' then locator ? [ "  await #{locator}.click()" ] : []
    when 'fill' then locator ? [ "  await #{locator}.fill(#{JSON.generate(row['value'].to_s)})" ] : []
    when 'press'
      key = JSON.generate(row['value'].to_s)
      [ locator ? "  await #{locator}.press(#{key})" : "  await page.keyboard.press(#{key})" ]
    when 'back' then [ '  await page.goBack()' ]
    when 'reload' then [ '  await page.reload()' ]
    else []
    end
  end

  def stub(dir, finding_id)
    findings = File.file?(File.join(dir, 'findings.jsonl')) ? CfExploreHandoff.read_jsonl(File.join(dir, 'findings.jsonl')) : []
    finding = findings.find { |row| row['id'] == finding_id } || raise(Error.new('no_finding', "no finding #{finding_id} in #{dir}"))
    raise Error.new('not_a_bug', "finding #{finding_id} is triaged #{finding['triage']}; only a bug gets a spec stub") unless finding['triage'] == 'bug'

    steps = CfExploreHandoff.read_jsonl(File.join(dir, 'steps.jsonl'))
    FileUtils.mkdir_p(File.join(dir, 'stubs'), mode: 0o700)
    path = File.join(dir, 'stubs', "#{finding_id}.spec.ts")
    File.write(path, render_stub(finding, steps), perm: 0o600)
    path
  end

  # ---- stop / status / kill / recover -------------------------------------

  def status(dir)
    session = read_session(dir)
    session.merge('daemon_alive' => pid_alive?(session['pid']), 'acts' => acts_run(dir), 'dir' => dir)
  end

  def stop(dir, wait: 450)
    session = read_session(dir)
    return status(dir) if TERMINAL_STATES.include?(session['state'])

    begin
      request(dir, 'shutdown', { 'reason' => 'stop' }, timeout: 30)
    rescue Error => e
      raise unless e.code == 'dead_session'

      # The daemon is gone but its container may not be: remove it here, the
      # one place a stop request owns it. `recover` itself stays read-only.
      ChangeDocker.remove(session['container']) if session['container']
      return recover(dir)
    end
    deadline = Time.now + wait
    sleep 0.25 until TERMINAL_STATES.include?(read_session(dir)['state']) || Time.now > deadline
    status(dir)
  end

  # Terminates an abandoned session: the daemon first, then the container, then
  # the read-only recovery so a bundle exists whatever state it died in.
  def kill(dir)
    session = read_session(dir)
    pid = session['pid'] || session['daemon_pid']
    signal_daemon(pid, 'TERM')
    until_gone = Time.now + 20
    sleep 0.25 while pid_alive?(pid) && Time.now < until_gone
    signal_daemon(pid, 'KILL')
    ChangeDocker.remove(session['container']) if session['container']
    TERMINAL_STATES.include?(read_session(dir)['state']) ? status(dir) : recover(dir, reason: 'killed')
  end

  def signal_daemon(pid, name)
    Process.kill(name, pid.to_i) if pid_alive?(pid)
  rescue SystemCallError
    nil
  end

  # Read-only recovery: marks the session abandoned and writes the minimal
  # bundle from what is on disk. It never touches the browser or the container.
  def recover(dir, reason: 'recovered')
    session = read_session(dir)
    return status(dir) if session['state'] == 'closed'

    patch_session(dir, 'state' => 'abandoned', 'recovered_at' => Time.now.utc.iso8601,
                       'terminal' => { 'reason' => reason, 'state' => 'abandoned', 'finished_at' => Time.now.utc.iso8601,
                                       'acts' => acts_run(dir) })
    CfExploreHandoff.build(dir, media: CfExploreHandoff.media_enabled?)
    status(dir)
  end

  # ---- supervisor ---------------------------------------------------------

  def session_dirs(root = sessions_root) = Dir.glob(File.join(root, '*', '*', '*', 'session.json')).map { |file| File.dirname(file) }

  def stranded?(session, now)
    return false unless ACTIVE_STATES.include?(session['state'])
    return true if session['deadline'] && session['deadline'] < now.to_i
    return !pid_alive?(session['daemon_pid']) && Time.parse(session['started_at'].to_s) < now - STARTING_GRACE_S if session['state'] == 'starting'

    !pid_alive?(session['pid'])
  rescue ArgumentError
    true
  end

  # The supervisor, independent of any daemon: removes containers past their
  # deadline or whose session is gone, then recovers every stranded session.
  # `start` runs it first, and ChangeDocker.sweep does the label half.
  # Returns the session ids it recovered.
  def reap(now: Time.now)
    ChangeDocker.sweep_expired_explore(now: now)
    known = session_dirs.to_h { |dir| [ File.basename(dir), dir ] }
    ChangeDocker.explore_containers.each do |name, _id, _deadline, dir|
      ChangeDocker.remove(name) unless File.file?(session_file(dir))
    end
    recovered = []
    known.each do |id, dir|
      session = read_session(dir)
      next unless stranded?(session, now)

      signal_daemon(session['pid'], 'KILL')
      ChangeDocker.remove(session['container']) if session['container']
      recover(dir, reason: 'reaped')
      recovered << id
    end
    recovered
  rescue StandardError
    []
  end

  # ---- retention ----------------------------------------------------------

  # Days a finished session's bundle is kept: CF_QA_RETENTION_DAYS, else 30. A
  # value that is not a positive integer is ignored, so a typo never deletes
  # everything.
  def retention_days
    days = ENV['CF_QA_RETENTION_DAYS'].to_s.strip
    days.match?(/\A\d+\z/) && days.to_i.positive? ? days.to_i : RETENTION_DAYS
  end

  # Deletes the bundles of sessions that ended more than `retention_days` ago.
  # `start` runs it. A session that is still starting, ready or finalizing is
  # never touched, and neither is anything that is not a session directory two
  # levels under the store root. Returns the ids it removed.
  def prune_expired(now: Time.now, root: sessions_root, days: retention_days)
    cutoff = now - (days * 86_400)
    session_dirs(root).filter_map do |dir|
      next if File.symlink?(dir)

      session = read_session(dir)
      next if ACTIVE_STATES.include?(session['state'])

      FileUtils.rm_rf(dir) if ended_at(session, dir) < cutoff
      File.basename(dir) unless File.exist?(dir)
    end
  rescue StandardError
    []
  end

  def ended_at(session, dir)
    stamp = session.dig('terminal', 'finished_at') || session['closed_at'] || session['recovered_at'] || session['started_at']
    Time.parse(stamp.to_s)
  rescue ArgumentError
    File.mtime(dir)
  end

  # ---- CLI ----------------------------------------------------------------

  def parse(argv, valued:, switches: [])
    opts = {}
    rest = []
    iter = argv.each
    loop do
      arg = iter.next
      if valued.include?(arg) then opts[arg.delete_prefix('--').tr('-', '_').to_sym] = iter.next
      elsif switches.include?(arg) then opts[arg.delete_prefix('--').tr('-', '_').to_sym] = true
      elsif arg.start_with?('--') then raise Error.new('bad_args', "unknown flag #{arg}")
      else rest << arg
      end
    end
    [ opts, rest ]
  rescue StopIteration
    raise Error.new('bad_args', "#{argv.last} needs a value") if valued.include?(argv.last)

    [ opts, rest ]
  end

  def say(data) = puts(JSON.generate(data))

  def dispatch(command, argv)
    case command
    when 'charter' then cmd_charter(argv)
    when 'start' then cmd_start(argv)
    when 'observe' then say(observe(resolve_session(argv.first)))
    when 'act' then cmd_act(argv)
    when 'finding' then cmd_finding(argv)
    when 'verdict' then cmd_verdict(argv)
    when 'stub' then cmd_stub(argv)
    when 'stop' then say(stop(resolve_session(argv.first)))
    when 'status' then say(status(resolve_session(argv.first)))
    when 'kill' then say(kill(resolve_session(argv.first)))
    when 'recover' then say(recover(resolve_session(argv.first)))
    else raise Error.new('bad_args', "unknown command #{command.inspect}")
    end
  end

  def cmd_charter(argv)
    opts, = parse(argv, valued: %w[--text --lens])
    raise Error.new('bad_args', '--text is required') if opts[:text].to_s.strip.empty?

    say(draft_charter(opts[:text], lens: opts[:lens] || 'qa'))
  end

  def cmd_start(argv)
    opts, = parse(argv, valued: %w[--charter --backend --max-usd], switches: %w[--allow-production])
    raise Error.new('bad_args', '--charter <file> is required') unless opts[:charter]

    charter = begin
      JSON.parse(File.read(opts[:charter]))
    rescue Errno::ENOENT, JSON::ParserError => e
      raise Error.new('bad_charter', "cannot read charter: #{e.message}")
    end
    say(start(charter, backend: opts[:backend] || 'session', max_usd: opts[:max_usd]&.to_f, allow_production: opts[:allow_production] || false))
  end

  def cmd_act(argv)
    opts, rest = parse(argv, valued: %w[--do --ref --value], switches: %w[--approved])
    say(act(resolve_session(rest.first), op: opts[:do].to_s, ref: opts[:ref], value: opts[:value], approved: opts[:approved] || false))
  end

  def cmd_finding(argv)
    opts, rest = parse(argv, valued: %w[--json])
    raise Error.new('bad_args', '--json <file> is required') unless opts[:json]

    finding = begin
      JSON.parse(File.read(opts[:json]))
    rescue Errno::ENOENT, JSON::ParserError => e
      raise Error.new('bad_finding', "cannot read finding: #{e.message}")
    end
    say(add_finding(resolve_session(rest.first), finding))
  end

  def cmd_verdict(argv)
    opts, rest = parse(argv, valued: %w[--json])
    raise Error.new('bad_args', '--json <file> is required') unless opts[:json]

    verdict = begin
      JSON.parse(File.read(opts[:json]))
    rescue Errno::ENOENT, JSON::ParserError => e
      raise Error.new('bad_verdict', "cannot read verdict: #{e.message}")
    end
    say(add_verdict(resolve_session(rest.first), verdict))
  end

  def cmd_stub(argv)
    opts, rest = parse(argv, valued: %w[--finding])
    raise Error.new('bad_args', '--finding <id> is required') unless opts[:finding]

    say('stub' => stub(resolve_session(rest.first), opts[:finding]))
  end

  def main(argv)
    if in_ci?
      warn 'cf_explore: exploratory QA never runs in CI (CI or GITHUB_ACTIONS is set)'
      return 2
    end
    command, *rest = argv
    if command.nil? || %w[-h --help help].include?(command)
      puts USAGE
      return command.nil? ? 2 : 0
    end
    dispatch(command, rest)
    0
  rescue Error => e
    puts JSON.generate({ 'ok' => false, 'error' => { 'code' => e.code, 'message' => e.message }.merge(e.extra) })
    1
  end
end

exit CfExplore.main(ARGV) if $PROGRAM_NAME == __FILE__
