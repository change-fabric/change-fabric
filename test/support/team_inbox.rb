# frozen_string_literal: true

require "base64"
require "fileutils"
require "json"
require "securerandom"
require "stringio"
require "time"
require "tmpdir"
require_relative "../../scripts/inbox_remote"
require_relative "../../scripts/inbox_remote/memory_files"
require_relative "../../scripts/inbox_remote/team"
require_relative "../../scripts/inbox_roster"
require_relative "../../scripts/inbox_store"
require_relative "../../scripts/inbox_remote_sync"

# The team routes of test/fixtures/inbox_remote/team_contract.json, in memory,
# behind the client's transport. It checks signatures and roles the way the
# contract says, so the client tests need no server code. `part_bytes` is
# small on purpose: the client must take the layout from the server.
class TeamStandIn
  URL = "https://inbox.example.test"
  Fault = Struct.new(:method, :path, :answer, :after, :times)

  attr_reader :s3, :secrets, :keys, :messages, :files, :grants, :transfers, :requests
  attr_accessor :team_overrides, :part_bytes, :alert, :hold

  def initialize(parties:, clock:, project: "demo", owner: "alice", part_bytes: 1024, alert: 50_000, hold: 100_000)
    @project, @owner, @clock, @part_bytes, @alert, @hold = project, owner, clock, part_bytes, alert, hold
    @secrets = parties.to_h { |party| [ party, SecureRandom.hex(32) ] }
    @keys, @docs, @files, @grants, @transfers = {}, {}, {}, {}, {}
    @messages = Hash.new { |hash, role| hash[role] = [] }
    @s3 = InboxRemote::MemoryFiles.new(clock: clock)
    @team_overrides = {}
    @faults = []
    @requests = []
    @seq = 0
    @lock = Mutex.new
  end

  # The next matching request answers with `answer` ([status, hash], or
  # :lost for no answer). With after: true the request takes effect first.
  def fault(method, path, answer, after: false, times: 1) = @faults << Fault.new(method, path, answer, after, times)

  def call(method, uri, headers, body)
    @lock.synchronize do
      @requests << [ method, uri.path ]
      hit = @faults.find { |f| f.times.positive? && f.method == method && f.path.match?(uri.path) }
      hit.times -= 1 if hit
      return answer(hit.answer) if hit && !hit.after

      result = serve(method, uri, headers, body)
      hit ? answer(hit.answer) : answer(result)
    end
  end

  def deliver(role, from:, subject:, body: "")
    @seq += 1
    cursor = format("%020d#%08x", (@clock.call.to_i * 1_000_000_000) + @seq, @seq)
    @messages[role] << { "role" => role, "cursor" => cursor, "from" => from, "subject" => subject, "body" => body, "created" => @clock.call.iso8601 }
    cursor
  end

  def approve(id) = @transfers.fetch(id)["state"] = "approved"

  private

  def answer(value)
    raise InboxRemote::ConnectionFailed, "no answer" if value == :lost
    raise Interrupt if value == :killed

    status, data, headers = value
    [ status, headers || {}, data.is_a?(String) ? data : JSON.generate(data) ]
  end

  def serve(method, uri, headers, body)
    party = headers["X-Inbox-Party"]
    query = URI.decode_www_form(uri.query.to_s)
    secret = @secrets[party]
    want = secret && InboxRemote::Signer.sign(secret, method, uri.path, query.to_h, headers["X-Inbox-Timestamp"], body)
    return [ 401, { error: "unauthorized" } ] unless want && want == headers["X-Inbox-Signature"]

    input = JSON.parse(body) if method == "POST" && !body.empty?
    route(method, uri.path.split("/").drop(1), party, input || {}, query.to_h, body)
  end

  def route(method, path, party, input, query, body)
    case [ method, *path ]
    in [ "GET", "whoami" ] then [ 200, { party: party } ]
    in [ "GET", "team" ] then [ 200, team ]
    in [ "PUT", "keys" ]
      @keys[party] = JSON.parse(body).fetch("public_key")
      [ 200, { party: party, key_created: @clock.call.iso8601 } ]
    in [ "POST", "messages", role ] then [ 201, { cursor: deliver(role, from: party, subject: input["subject"], body: input["body"]) } ]
    in [ "GET", "messages", role ] then poll(role, party, query)
    in [ "PUT", "docs", name ]
      @docs[name] = [ body, party, (@docs.dig(name, 2) || 0) + 1 ]
      [ 200, { name: name, version: "v#{@docs[name][2]}" } ]
    in [ "GET", "docs", name ]
      doc = @docs[name] or return [ 404, { error: "not_found" } ]
      [ 200, doc[0], { "x-doc-version" => "v#{doc[2]}", "x-doc-updated-by" => doc[1] } ]
    in [ "GET", "transfers" ] then [ 200, { transfers: visible(party) } ]
    in [ "POST", "transfers", id, "ack" ]
      return [ 403, { error: "forbidden" } ] unless owner?(party)

      @transfers.fetch(id)["acknowledged"] = true
      [ 200, { id: id, acknowledged: true } ]
    in [ "POST", "files" ] then create(party, input)
    in [ "GET", "files", id ] then with_file(id, party) { |file| [ 200, view(file).merge(size: file[:size], wrap: file[:wraps][party], manifest: file[:manifest]) ] }
    in [ "POST", "files", id, "parts" ] then with_file(id, party) { |file| sign(file, input["parts"]) }
    in [ "GET", "files", id, "parts" ]
      with_file(id, party) { |file| [ 200, { parts: @s3.parts(key: id, upload_id: file[:upload], after: query["after"].to_i, max: 3) } ] }
    in [ "POST", "files", id, "complete" ] then with_file(id, party) { |file| complete(file, input["manifest"]) }
    in [ "POST", "files", id, "wraps" ]
      with_file(id, party) do |file|
        input["recipients"].each { |wrap| file[:wraps][wrap["party"]] = wrap }
        [ 200, { added: input["recipients"].map { |wrap| wrap["party"] } } ]
      end
    in [ "POST", "files", id, "cancel" ]
      file = @files[id] or return [ 404, { error: "not_found" } ]
      return [ 403, { error: "not_recipient" } ] unless file[:party] == party || owner?(party)

      file[:state] = "cancelled"
      [ 200, { id: id, state: "cancelled" } ]
    in [ "POST", "files", id, "downloads" ] then with_file(id, party) { |file| download(file, party, input["parts"], input["id"]) }
    in [ "POST", "downloads", id, "parts" ] then ranges(@grants[id], input["parts"])
    in [ "POST", "downloads", id, "cancel" ]
      @grants.fetch(id)[:state] = "cancelled"
      [ 200, { id: id, state: "cancelled" } ]
    else [ 404, { error: "not_found" } ]
    end
  end

  def owner?(party) = InboxRemote::Team.person(party) == @owner

  def team
    parties = @secrets.keys.sort.map { |party| { party: party, person: InboxRemote::Team.person(party), public_key: @keys[party] } }
    { project: @project, owner: @owner, scoped: true, files: true, parties: parties }.merge(@team_overrides)
  end

  def poll(role, party, query)
    allowed = [ "ALL", InboxRemote::Team.person(party), party ].map { |name| "#{@project}.#{name}" }
    return [ 403, { error: "forbidden" } ] unless allowed.include?(role)

    since = query["since"].to_s
    found = @messages[role].select { |m| m["cursor"] > since }.first((query["limit"] || 50).to_i)
    [ 200, { messages: found, cursor: found.empty? ? since : found.last["cursor"] } ]
  end

  def visible(party) = @transfers.values.select { |row| (owner?(party) || row["party"] == party) && !(row["kind"] == "alert" && row["acknowledged"]) }

  def with_file(id, party)
    file = @files[id] or return [ 404, { error: "not_found" } ]
    return [ 403, { error: "not_recipient" } ] unless file[:party] == party || file[:wraps].key?(party)

    yield file
  end

  def transfer(kind, direction, party, bytes, **ids)
    id = SecureRandom.hex(8)
    @transfers[id] = { "id" => id, "kind" => kind, "state" => kind == "hold" ? "held" : "open", "direction" => direction, "party" => party, "bytes" => bytes,
                       "total" => bytes, "created" => @clock.call.iso8601, "acknowledged" => false }.merge(ids.transform_keys(&:to_s))
    deliver("#{@project}.#{@owner}", from: "inbox-system", subject: "transfer #{id}", body: JSON.generate(transfer: id, kind: kind, bytes: bytes))
    id
  end

  def threshold(bytes, direction, party, **ids)
    return transfer("hold", direction, party, bytes, **ids) if bytes >= @hold

    transfer("alert", direction, party, bytes, **ids) if bytes >= @alert
    nil
  end

  def create(party, input)
    file = @files[input["id"]]
    if file
      return [ 403, { error: "not_recipient" } ] unless file[:party] == party
      return [ 409, { error: "size_mismatch" } ] unless file[:size] == input["size"]
    else
      size = input["size"]
      parts = [ (size + @part_bytes - 1) / @part_bytes, 1 ].max
      file = @files[input["id"]] = { id: input["id"], party: party, size: size, state: "open", wraps: input["recipients"].to_h { |wrap| [ wrap["party"], wrap ] },
                                     layout: { size: size, part_bytes: @part_bytes, parts: parts, object_bytes: size + (28 * parts) } }
      file[:hold] = threshold(size, "up", party, file: input["id"])
      file[:state] = "held" if file[:hold]
    end
    file[:state] = "open" if file[:state] == "held" && @transfers[file[:hold]]["state"] == "approved"
    return [ 410, { error: "upload_closed" } ] if file[:state] == "cancelled"

    file[:upload] ||= @s3.create_multipart(key: file[:id]) if file[:state] == "open"
    [ 201, view(file) ]
  end

  def view(file)
    base = { id: file[:id], state: file[:state], part_bytes: file[:layout][:part_bytes], parts: file[:layout][:parts], object_bytes: file[:layout][:object_bytes] }
    file[:state] == "held" ? base.merge(hold: file[:hold]) : base
  end

  def sign(file, parts)
    return [ 423, { error: "held", hold: file[:hold] } ] if file[:state] == "held"

    [ 200, { parts: parts.map do |part|
      signed = @s3.presign_part(key: file[:id], upload_id: file[:upload], number: part["n"], sha256: part["sha256"],
                                length: InboxRemote::Team.part_length(file[:layout], part["n"]))
      { n: part["n"] }.merge(signed)
    end } ]
  end

  def complete(file, manifest)
    unless file[:state] == "complete"
      @s3.complete(key: file[:id], upload_id: file[:upload], object_size: file[:layout][:object_bytes])
      file.merge!(state: "complete", manifest: manifest)
    end
    [ 200, { id: file[:id], state: "complete" } ]
  end

  def download(file, party, parts, id)
    same = @grants[id]
    return [ 201, { id: id, state: same[:state], hold: same[:hold] }.compact ] if same

    waiting = @grants.values.find { |grant| grant[:party] == party && grant[:file] == file && grant[:left] == parts && grant[:state] == "held" }
    return [ 201, { id: waiting[:id], state: "held", hold: waiting[:hold] } ] if waiting

    id ||= SecureRandom.hex(16)
    hold = threshold([ parts * file[:layout][:part_bytes], file[:size] ].min, "down", party, file: file[:id], download: id)
    @grants[id] = { id: id, party: party, file: file, left: parts, state: hold ? "held" : "open", hold: hold }
    [ 201, { id: id, state: hold ? "held" : "open", hold: hold }.compact ]
  end

  def ranges(grant, numbers)
    return [ 404, { error: "not_found" } ] unless grant
    return [ 410, { error: "expired" } ] if grant[:state] == "cancelled"
    return [ 423, { error: "held", hold: grant[:hold] } ] if grant[:hold] && @transfers[grant[:hold]]["state"] != "approved"
    return [ 409, { error: "grant_used" } ] if grant[:left] < numbers.size

    grant[:state] = "open"
    grant[:left] -= numbers.size
    [ 200, { parts: numbers.map do |n|
      range = InboxRemote::Team.part_range(grant[:file][:layout], n)
      { n: n }.merge(@s3.presign_range(key: grant[:file][:id], range: range))
    end } ]
  end
end

# Temp homes for several agents, each joined to one stand-in inbox.
module TeamHomes
  AGENTS = %w[alice.mbp alice.desk bob.desk carol.mbp].freeze

  def setup
    @prev = %w[HOME INBOX_ROOT].to_h { |name| [ name, ENV.fetch(name, nil) ] }
    @base = File.realpath(Dir.mktmpdir("cf-team"))
    @now = Time.utc(2026, 12, 22, 12)
    @server = build_server
  end

  def teardown
    @prev.each { |name, value| ENV[name] = value }
    %i[client_factory= watch_seams= transfer_seams= hold_seams=].each { |name| RemoteInbox::CLI.public_send(name, nil) }
    FileUtils.remove_entry(@base)
  end

  def build_server(**options) = TeamStandIn.new(parties: AGENTS, clock: -> { @now }, **options)

  def home(agent) = File.join(@base, agent)

  def root(agent) = File.join(home(agent), "inbox")

  def as(agent)
    before = %w[HOME INBOX_ROOT].to_h { |name| [ name, ENV.fetch(name, nil) ] }
    FileUtils.mkdir_p(home(agent))
    ENV["HOME"] = home(agent)
    ENV["INBOX_ROOT"] = root(agent)
    yield
  ensure
    before.each { |name, value| ENV[name] = value }
  end

  def client(agent, secret: @server.secrets[agent])
    settings = InboxRemote::Config::Settings.new(endpoint: TeamStandIn::URL, party: agent, secret: secret, profile: "demo")
    InboxRemote::Client.new(settings, transport: @server, clock: -> { @now.to_i }, sleeper: ->(_) { })
  end

  # What inbox_team_join.rb leaves behind. key: false stops before publishing.
  def join(agent, key: true, trusted: %w[alice bob carol])
    as(agent) do
      InboxRemote::Config.write(endpoint: TeamStandIn::URL, party: agent, profile: "demo")
      InboxRemote::Config.write_secret(agent, @server.secrets[agent], profile: "demo")
      InboxRemote::Config.write_team("demo", project: "demo")
      person, machine = agent.split(".")
      FileUtils.mkdir_p(root(agent))
      InboxRoster.set_team(root(agent), project: "demo", person: person, agent: machine)
      InboxRoster.set_trusted_parties(root(agent), trusted)
      %w[PERSON AGENT EVERYONE].each { |role| FileUtils.mkdir_p(File.join(root(agent), "inbox", role)) }
      FileUtils.mkdir_p(File.join(root(agent), "done"))
      FileUtils.touch(File.join(root(agent), "LEDGER.md"))
      box(agent).keys.then { |keys| keys.ensure_published(keys.directory) } if key
    end
  end

  def box(agent) = RemoteInbox.new(root: root(agent), client: client(agent), cwd: Dir.pwd, home: home(agent), machine: "#{agent.tr('.', '-')}-1", now: -> { @now }, profile: "demo")

  def cli(agent, *argv, profile: "demo")
    as(agent) do
      RemoteInbox::CLI.client_factory = ->(_name) { client(agent) }
      out = StringIO.new
      InboxStore::CLI.run([ "remote", *argv, "--profile", profile ], out: out)
      JSON.parse(out.string.lines.last)
    end
  end

  def items(agent, role) = Dir.glob(File.join(root(agent), "inbox", role, "*.md")).sort.map { |path| File.read(path) }

  def front(text) = InboxStore.frontmatter(text)
end
