# frozen_string_literal: true

require "delegate"
require "fileutils"
require "stringio"
require_relative "phone_console"
require_relative "../../scripts/approval_console"
require_relative "../../scripts/pulse_grants"

# The owner's phone and this machine's console store, kept apart from the
# inbox helpers, whose names it shares.
class TeamPhone
  include PhoneConsole

  attr_accessor :now, :peer
  attr_reader :store, :project, :db

  def initialize(project, now)
    @project = project
    FileUtils.mkdir_p(project)
    start_phone_console(now: now)
    @store = @store.for_console(host)
  end

  def host = HOST

  def repo = CfProjectIdentity.for(project).id

  # The approvers the repo's policy lists from now on. None means the legacy
  # approval_pins form, naming this console unless `pins` names another.
  def list(*entries, pins: authoritative_pins)
    @listed = entries.empty? ? legacy_authority(pins) : approvers_authority(*entries)
  end

  def legacy_authority(pins)
    ChangePolicy::Authority.new(policy: ChangePolicy.new({ "require_approval_proof" => "passkey", "approval_pins" => pins }, nil), policy_sha: POLICY_SHA, ref: "origin/main")
  end

  def policy = @listed || legacy_authority(authoritative_pins)

  def tap(scope, summary, expires: now + 7200, type: "grant")
    expiry = type == "grant" ? "grant_expires_at" : "autopilot_expires_at"
    record({ "type" => type, "repo" => repo, "sha" => "b" * 40, "profile" => nil, "summary" => summary, "scope_list" => [ scope ], expiry => expires.utc.iso8601 })
  end

  def record(attrs)
    proof = phone_proof(attrs)
    result = ApprovalConsole::Recorder.new(authority: policy, store: store, clock: -> { @now }, recorded_by: "t")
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

  def grants(approvers, at: now, store: ApprovalConsole::LocalStore.new) = PulseGrants.new(project: project, store: store, now: at, approvers: approvers)

  # Runs what `remote hold request` would run, against the in-process console
  # the policy routes the request to.
  def cli(argv)
    out = StringIO.new
    err = StringIO.new
    guard = File.join(Dir.home, ApprovalConsole::HostHealth::GUARD)
    FileUtils.mkdir_p(File.dirname(guard))
    FileUtils.touch(guard)
    code = ApprovalConsoleCli.run(argv.drop(2) + [ "--sha", "b" * 40, "--repo", project ], stdin: StringIO.new, stdout: out, stderr: err, env: {},
                                  store: ApprovalConsole::LocalStore.new, parents: -> { [] }, io: { client: routed(argv).client, clock: -> { @now }, authority: policy })
    [ out.string, err.string, code.zero? ]
  end

  def routed(argv)
    flag = argv.index("--approver")
    rp = ApprovalConsole::Route.rp_id(project, authority: policy, approver: flag && argv[flag + 1])
    [ self, peer ].compact.find { |phone| phone.host == rp } || self
  rescue ApprovalConsole::Route::Refused
    self
  end
end

# Another person's phone on another real console, enrolled on the same machine.
class SecondPhone < TeamPhone
  OTHER_HOST = "other99.lambda-url.us-east-1.on.aws"

  # Always answers and signs as OTHER_HOST.
  App = Struct.new(:app) do
    def call(event) = app.call(event.merge("requestContext" => event["requestContext"].merge("domainName" => OTHER_HOST)))
  end

  def initialize(first)
    @first = first
    super(first.project, first.now)
    first.peer = self
  end

  def host = OTHER_HOST

  def policy = @first.policy

  def enroll_totp = ApprovalConsole::LocalStore.new

  def authoritative_pins = super.merge("rp_id" => OTHER_HOST)

  # As PhoneConsole does it, but pinned under this console's own host.
  def register_machine
    seat = SimpleDelegator.new(@store)
    seat.define_singleton_method(:pin!) { |**args| __getobj__.pin!(**args, base_url: "https://#{OTHER_HOST}/", rp_id: OTHER_HOST) }
    @store = seat
    super
    @store = seat.__getobj__
    @app = App.new(@app)
    @passkey.define_singleton_method(:assert) { |body, counter:, **| super(body, rp_id: OTHER_HOST, counter: counter) }
  end
end
