# frozen_string_literal: true

require_relative "test_helpers"
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
require_relative "git_fixture"
require_relative "support/phone_console"
require_relative "support/prod_approvers"
require_relative "../scripts/approval_console"
require_relative "../scripts/cf_run_approved"
require_relative "../scripts/change_autopilot"
require_relative "../scripts/change_merge_guard"
require_relative "../scripts/change_override"
require_relative "../scripts/change_tag_guard"

# One machine enrolled on three real in-process consoles: approvers `a` and `b`
# are listed, `c` is not. Each gate (merge, tag, run-script, prod) must take a
# tap from either listed console, name the approver it derived, and refuse the
# unlisted one.
class ApprovalConsoleApproversE2eTest < Minitest::Test
  include TotpEnrollment
  include ProdApprovers

  REPO = "repo:github.com/acme/widgets"
  PR_URL = "https://github.com/acme/widgets/pull/612"
  TAG = "skills/v1.0.0"
  FILES = [ "CHANGE.md" ].freeze
  POLICY_SHA = "c" * 40

  # A console with its own store, receipt key and passkey, sharing the machine.
  class Console
    attr_reader :id, :rp_id, :signer, :passkey, :consumed

    def initialize(id, local, clock)
      @id = id
      @rp_id = "#{id}1234.lambda-url.us-east-1.on.aws"
      @local = local
      @clock = clock
      @db = MemoryStore.new
      @signer = SoftReceiptSigner.new
      @kms = FakeKms.new(@signer)
      @passkey = SoftAuthenticator.new
      @app = ApprovalConsoleApp.new(store: @db, kms: @kms, dm: FakeDm.new, clock: clock, qr: ->(_uri) { "<svg/>" })
      @counter = 0
      @consumed = []
      enroll
    end

    def machine = @local.machine_id

    def enroll
      seed = SoftAuthenticator.b64(@kms.encrypt(@local.seed, "machine_id" => machine))
      @db.seed("pk" => "M##{machine}", "sk" => "META", "label" => "test", "machine_key" => @local.ensure_machine_key!.public_to_pem, "failures" => 0, "version" => 0)
      @db.seed("pk" => "M##{machine}", "sk" => "SEED", "ciphertext" => seed)
      @db.seed("pk" => "CRED", "sk" => @passkey.credential_id, "cose" => SoftAuthenticator.b64(@passkey.cose_public_key), "sign_count" => 0)
      @local.pin!(base_url: "https://#{@rp_id}/", rp_id: @rp_id, credentials: @passkey.pinned, receipt_public_key: @signer.public_pem,
                  receipt_key_id: "arn:aws:kms:test:key/#{@id}")
    end

    def call(method, path, headers, body)
      @consumed << path if path.include?("consume")
      response = @app.call("requestContext" => { "http" => { "method" => method, "path" => path }, "domainName" => @rp_id },
                           "rawPath" => path, "headers" => headers, "body" => method == "GET" ? nil : body)
      [ response[:statusCode], response[:body] ]
    end

    def store = @local.for_console(@rp_id)

    def client
      ApprovalConsole::Client.for(store, transport: ->(method, url, headers, body) { call(method, URI(url).path, headers, body) }, clock: @clock)
    end

    def pending = @db.items.values.find { |item| item["sk"].to_s.start_with?("REQ#") && item["status"] == "pending" }&.fetch("body")

    def tap
      body = pending
      request = ApprovalConsole::Canonical.parse(body)["request_id"]
      code = ApprovalConsole::Totp.code(@local.seed, ApprovalConsole::Totp.step_for(@clock.call))
      fields = @passkey.assert(body, rp_id: @rp_id, counter: @counter += 1)
      status, text = call("POST", "/m/#{machine}/r/#{request}/approve", {}, JSON.generate(fields.merge("totp" => code)))
      raise "tap refused: #{status} #{text}" unless status == 200
    end

    def fingerprint = ApprovalConsole::LocalStore.key_fingerprint(@signer.public_pem)
    def listed = { "id" => @id, "rp_id" => @rp_id, "receipt_key_fingerprint" => fingerprint }

    def prod_entry
      { "id" => @id, "rp_id" => @rp_id, "receipt_public_key" => @signer.public_pem, "machine_ids" => [ machine ], "credentials" => @passkey.pinned }
    end
  end

  class MergeGuard < ChangeMergeGuard
    def initialize(event, root:, head:, policy:, proof_store:)
      super(event)
      @stub = { root: root, head: head, policy: policy }
      @proof_store = proof_store
    end

    private

    def repo_root = @stub[:root]
    def pr_facts = [ "main", @stub[:head], PR_URL ]
    def base_policy(*) = @stub[:policy]
    def changed_files(*) = FILES
    def checked_change(*, **) = ChangePrFacts::Change.new(FILES, 0, nil)
    def ci_workflow_entries(*) = %w[same same]
    def broken_head_policy(*) = nil
    def ci_violation(*) = nil
  end

  class TagGuard < ChangeTagGuard
    def initialize(event, root:, policy:, proof_store:)
      super(event)
      @stub = { root: root, policy: policy }
      @stub_store = proof_store
    end

    private

    def repo_root = @stub[:root]
    def release_repo = REPO
    def proof_store = @stub_store
    def default_branch(_source) = "main"
    def base_policy(_source, _trunk) = @stub[:policy]
  end

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    ENV.delete("CF_ALLOW_UNGATED_MERGE")
    @now = Time.at(Time.now.to_i).utc
    @local = enroll_totp
    # `c`, the unlisted one, enrolls last, so it is the machine's default console.
    @a, @b, @c = %w[a b c].map { |id| Console.new(id, @local, -> { @now }) }
    @root = checkout
    @sha = git("rev-parse", "HEAD").strip
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
  end

  def git(*args) = GitFixture.git(@root, *args)

  def checkout
    @root = File.join(@home, "checkout")
    FileUtils.mkdir_p(@root)
    GitFixture.git_init(@root, "-b", "main")
    git("remote", "add", "origin", "https://github.com/acme/widgets.git")
    git("-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "c")
    git("tag", TAG)
    @root
  end

  def policy
    @policy ||= ChangePolicy.new({ "require_approval_proof" => "passkey", "approvers" => [ @a.listed, @b.listed ],
                                   "promotion" => { "main" => { "require_change_pass" => false }, "tag:skills/v*" => { "require_change_pass" => false } } }, nil)
  end

  def authority(with = policy) = ChangePolicy::Authority.new(policy: with, policy_sha: POLICY_SHA, ref: "origin/main")

  # An authority that lists `c` alone, so its tap can be recorded at all.
  def rogue = authority(ChangePolicy.new({ "require_approval_proof" => "passkey", "approvers" => [ @c.listed ] }, nil))

  # A tap on `console`: requested there, approved there, never anywhere else.
  def proof_from(console, attrs, ttl: nil)
    @now += 30
    tapped = false
    sleeper = lambda do |_seconds|
      assert_empty ([ @a, @b, @c ] - [ console ]).filter_map(&:pending), "a request went to a second console"
      console.tap unless tapped
      tapped = true
      @now += 3
    end
    result = ApprovalConsole::Remote.approve(attrs, store: console.store, client: console.client, out: StringIO.new, ttl: ttl, sleeper: sleeper, clock: -> { @now })
    assert_predicate result, :ok?, result.error
    result.proof
  end

  def recorder(auth, console) = ApprovalConsole::Recorder.new(authority: auth, store: console.store, clock: -> { @now }, recorded_by: "t")

  # Records a tap as the CLI does. For `c` the real policy must refuse it; it is
  # then planted, so the gate itself is what has to refuse.
  def approve(console, attrs)
    proof = proof_from(console, attrs)
    expected = ApprovalConsole::Remote.expected(attrs, @local.machine_id)
    result = recorder(authority, console).record(proof, expected: expected)
    return assert_predicate(result, :ok?, result.error) unless console == @c

    assert_match(/not a listed approver/, result.error)
    assert_predicate recorder(rogue, console).record(proof, expected: expected), :ok?
  end

  def denial(guard)
    io = StringIO.new
    guard.emit(io)
    io.string.empty? ? nil : JSON.parse(io.string).dig("hookSpecificOutput", "permissionDecisionReason")
  end

  def event(command) = { "tool_name" => "Bash", "tool_input" => { "command" => command } }

  def merge_denial
    denial(MergeGuard.new(event("gh pr merge 612 --squash --match-head-commit #{@sha}"), root: @root, head: @sha, policy: policy, proof_store: @local))
  end

  def tag_denial = denial(TagGuard.new(event("git push origin #{TAG}"), root: @root, policy: policy, proof_store: @local))

  def carve_out = { "type" => "carve-out", "repo" => REPO, "sha" => @sha, "profile" => nil, "summary" => "policy", "pr_url" => PR_URL,
                    "pr_title" => "Policy", "base" => "main", "files" => FILES }
  def release = { "type" => "release", "repo" => REPO, "sha" => @sha, "profile" => nil, "tag" => TAG, "commit" => @sha }

  def test_a_merge_takes_either_listed_console_and_refuses_the_unlisted_one
    assert_match(/no phone-approved carve-out/, merge_denial)
    store = ChangeCarveOutStore.new
    [ @a, @b ].each do |console|
      approve(console, carve_out)
      assert_equal console.id, store.lookup(repo: REPO, pr: "612", sha: @sha)["approver"]
      assert_nil merge_denial, console.id
    end
    approve(@c, carve_out)
    assert_match(/not a listed approver/, merge_denial)
  end

  def test_a_tag_takes_either_listed_console_and_refuses_the_unlisted_one
    assert_match(/no phone-approved release/, tag_denial)
    ChangeGateStore.new(@sha).record(scope: "all", status: "pass", project: "app", lanes: {}, report: "r.md")
    [ @a, @b ].each do |console|
      approve(console, release)
      assert_equal console.id, ChangeReleaseStore.new.lookup(repo: REPO, tag: TAG, sha: @sha)["approver"]
      assert_nil tag_denial, console.id
    end
    approve(@c, release)
    assert_match(/not a listed approver/, tag_denial)
  end

  def queue_script(text)
    queue = File.join(@home, ".claude", "cf", "manual", "queue")
    FileUtils.mkdir_p(queue)
    File.join(queue, "0001-hello.sh").tap { |path| File.write(path, text) }
  end

  # The runner builds its client for the console that verified the receipt; the
  # stub maps that rpId to the in-process console, so a wrong pick cannot consume.
  def run_script(path)
    @out = StringIO.new
    @err = StringIO.new
    clients = [ @a, @b, @c ].to_h { |console| [ console.rp_id, console.client ] }
    stub_method(ApprovalConsole::Client, :for, ->(store, **) { clients.fetch(store.console_id) }) do
      CfRunApproved.new(home: @home, store: @local, authority: authority, clock: -> { @now }, out: @out, err: @err, env: {},
                        autopilot: ->(*) { }).run(path, repo: @root)
    end
  end

  def stub_method(owner, name, body)
    original = owner.method(name)
    owner.define_singleton_method(name, &body)
    yield
  ensure
    owner.define_singleton_method(name, original)
  end

  def test_a_script_runs_on_either_listed_tap_and_is_consumed_on_the_console_that_signed_it
    [ @a, @b, @c ].each do |console|
      text = "echo ran-for-#{console.id}\n"
      path = queue_script(text)
      approve(console, { "type" => "run-script", "repo" => REPO, "sha" => @sha, "profile" => nil, "title" => "hello", "account" => nil,
                         "script_sha256" => Digest::SHA256.hexdigest(text), "script_path" => path, "script_text" => text })
      status = run_script(path)
      next assert_equal(0, status, @err.string) && assert_includes(@out.string, "ran-for-#{console.id}") unless console == @c

      assert_equal 1, status
      assert_match(/not a listed approver/, @err.string)
      refute_includes @out.string, "ran-for-c"
    end
    assert_equal [ 1, 1, 0 ], [ @a, @b, @c ].map { |console| console.consumed.size }
  end

  def prod_verify(console, entries:, body_from: console)
    config = YAML.safe_load_file(File.expand_path("fixtures/prod/runner.yml", __dir__))
    config["change_policy"]["approvers"] = [ @a.listed, @b.listed ]
    envelope = ChangeProdEnvelope.build(config: config, op: "rotate_tenant_key", params: { "tenant_id" => "t_101" }, profile: "staging",
                                        version: @sha, requested_by: "agent:s1")
    attrs = ChangeProdEnvelope.approval_context(envelope, repo: REPO, machine_id: @local.machine_id)
    proof = proof_from(body_from, attrs, ttl: 1500)
    refs = ChangeProdStore.new(@root)
    id = envelope["request_id"]
    refs.create("requests", id, envelope, push: false)
    refs.create("approvals", id, { "protocol" => "cf.prod.approval/2", "request_id" => id, "digest" => envelope["digest"], "proof" => proof }, push: false)
    ChangeProdGate.verify(store: refs, request_id: id, config: config, credentials: credentials_file(REPO, *entries), allowed: %w[staging], now: @now)
  end

  # In prod a machine belongs to one approver, so each case pins this machine to one.
  def test_prod_takes_either_listed_console_and_refuses_the_unlisted_one
    [ @a, @b ].each do |console|
      result = prod_verify(console, entries: [ console.prod_entry ])
      assert_predicate result, :ok?, result.reason
      assert_equal console.id, result.approver
    end
    assert_match(/"c" is not listed/, prod_verify(@c, entries: [ @a.prod_entry, @c.prod_entry ]).reason)
    assert_match(/approval proof refused/, prod_verify(@c, entries: [ @a.prod_entry ]).reason)
    assert_match(/approval proof refused/, prod_verify(@b, entries: [ @a.prod_entry ]).reason, "never a union of keys")
    assert_match(/repeat machine id/, prod_verify(@a, entries: [ @a.prod_entry, @b.prod_entry ]).reason)
  end

  # --- routing across the same consoles ---

  def cli(*argv, auth: authority)
    @out = StringIO.new
    @err = StringIO.new
    ApprovalConsoleCli.run([ *argv, "--repo", @root ], stdin: StringIO.new, stdout: @out, stderr: @err, env: {}, store: ApprovalConsole::LocalStore.new,
                                                        parents: -> { [] }, io: { authority: auth, client: @b.client, ls_remote: -> { } })
  end

  def test_status_sync_and_preflight_choose_a_console_by_approver
    assert_equal 0, cli("status", "--approver", "b"), @err.string
    assert_includes @out.string, "console: https://#{@b.rp_id}/"
    assert_match(/#{@b.rp_id}.*this repo, approver b/, @out.string)
    assert_equal 0, cli("sync", "--approver", "b"), @err.string
    assert_equal 0, cli("preflight", "--type", "autopilot", "--scope", "review", "--approver", "b"), @out.string

    assert_equal 2, cli("sync")
    assert_includes @err.string, "pass --approver <id>"
    assert_equal 0, cli("status")
    assert_includes @out.string, "pass --approver <id>"
    %w[status sync].each { |verb| assert_equal 2, cli(verb, "--approver", "c"), verb }
  end

  def remote_override(*extra, console: @b)
    @err = StringIO.new
    tapped = false
    sleeper = lambda do |_seconds|
      tapped ||= console.tap || true
      @now += 3
    end
    ChangeOverride.run([ @sha, "--reason", "a reason of twenty-plus characters", "--remote", *extra ], stdin: File.open(File::NULL), stdout: StringIO.new,
                       stderr: @err, console: console.client, authority: authority, io: { sleeper: sleeper, clock: -> { @now } })
  end

  def test_a_remote_override_needs_a_choice_of_console_and_records_its_approver
    assert_equal 1, remote_override
    assert_includes @err.string, "pass --approver <id>"
    assert_nil @b.pending
    assert_equal 0, remote_override("--approver", "b"), @err.string
    assert_equal "b", ChangeOverrideStore.new(@sha).read["approver"]
  end

  def test_an_invalid_approver_list_routes_nowhere
    both = ChangePolicy.new({ "approvers" => [ @a.listed ], "approval_pins" => @a.listed.except("id") }, nil)
    assert_equal 2, cli("sync", auth: authority(both))
    assert_match(/mutually exclusive/, @err.string)
  end

  def record_window(console, hours:)
    attrs = { "type" => "autopilot", "repo" => CfProjectIdentity.for(@root).id, "sha" => @sha, "profile" => nil, "summary" => "pilot",
              "scope_list" => %w[release], "autopilot_expires_at" => (@now + hours * 3600).iso8601 }
    approve(console, attrs)
  end

  def renew_check
    @out = StringIO.new
    @err = StringIO.new
    pilot = ChangeAutopilot.new(project: @root, store: @local, now: @now, approvers: policy.approvers)
    ChangeAutopilotCLI.run(%w[renew-check], out: @out, err: @err, autopilot: pilot)
  end

  def default_console(console)
    path = File.join(@local.dir, "console.json")
    File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("default_console" => console.rp_id)))
  end

  def test_renew_check_lists_only_the_routed_consoles_windows
    record_window(@a, hours: 5)
    record_window(@b, hours: 6)
    assert_equal 0, renew_check
    assert_match(/skipped 2 window\(s\): several listed consoles/, @err.string)
    refute_includes @out.string, "--renew"

    { @a => "a", @b => "b" }.each do |console, id|
      default_console(console)
      assert_equal 10, renew_check, @err.string
      assert_equal 1, @out.string.scan("--renew").size
      assert_includes @out.string, "--approver #{id} --no-wait"
    end
  end
end
