# frozen_string_literal: true

require "fileutils"
require "stringio"
require_relative "phone_console"
require_relative "../../scripts/approval_console"
require_relative "../../scripts/pulse_grants"

# The owner's phone and this machine's console store, kept apart from the
# inbox helpers, whose names it shares.
class TeamPhone
  include PhoneConsole

  attr_accessor :now
  attr_reader :store, :project, :db

  def initialize(project, now)
    @project = project
    FileUtils.mkdir_p(project)
    start_phone_console(now: now)
  end

  def repo = CfProjectIdentity.for(project).id

  def tap(scope, summary, expires: now + 7200, type: "grant")
    expiry = type == "grant" ? "grant_expires_at" : "autopilot_expires_at"
    record({ "type" => type, "repo" => repo, "sha" => "b" * 40, "profile" => nil, "summary" => summary, "scope_list" => [ scope ], expiry => expires.utc.iso8601 })
  end

  def record(attrs)
    proof = phone_proof(attrs)
    result = ApprovalConsole::Recorder.new(authority: authority, store: store, clock: -> { @now }, recorded_by: "t")
                                      .record(proof, expected: ApprovalConsole::Remote.expected(attrs, mid))
    raise result.error unless result.ok?
  end

  # What the phone would show for the waiting request, taken off the queue so
  # the next tap is not spent on it.
  def take_pending
    body = JSON.parse(pending_request_body)
    db.items.delete_if { |_key, item| item["sk"].to_s.start_with?("REQ#") }
    body
  end

  def grants(at: now, store: self.store) = PulseGrants.new(project: project, store: store, now: at, approvers: approvers_for(authoritative_pins))

  # Runs what `remote hold request` would run, against the in-process console.
  def cli(argv)
    out = StringIO.new
    err = StringIO.new
    guard = File.join(Dir.home, ApprovalConsole::HostHealth::GUARD)
    FileUtils.mkdir_p(File.dirname(guard))
    FileUtils.touch(guard)
    code = ApprovalConsoleCli.run(argv.drop(2) + [ "--sha", "b" * 40, "--repo", project ], stdin: StringIO.new, stdout: out, stderr: err, env: {},
                                  store: store, parents: -> { [] }, io: { client: client, clock: -> { @now } })
    [ out.string, err.string, code.zero? ]
  end
end
