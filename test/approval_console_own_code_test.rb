# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
require "json"
require "base64"
require_relative "support/phone_console"
require_relative "../scripts/approval_console"
require_relative "../scripts/approval_console/terminal_prompt"

# One TOTP code per console: `totp-rotate`, the seed a later `enroll` makes, and
# what the store, the server and `status` do between each step. The real console
# app and the real AwsOperator run in process; only the aws CLI is a stand-in.
class ApprovalConsoleOwnCodeTest < Minitest::Test
  include PhoneConsole

  OTHER = "beta5678.lambda-url.us-east-2.on.aws"
  NEWER = "gamma90.lambda-url.us-east-1.on.aws"
  Totp = ApprovalConsole::Totp
  Tty = Struct.new(:value) do
    def tty? = value
  end

  # The aws CLI over a MemoryStore. `fault` hits the next SEED write: one of :refused, :throttled_after
  # (a retry refused after the first attempt landed), :lost_before,
  # :lost_after (the write landed, its answer and the next read did not) or
  # :killed_after, or an error text to return unwritten; `reads_fail` is true or :once; `on_put`
  # runs just before a put.
  class FakeAws
    attr_reader :argvs
    attr_accessor :fault, :on_put, :url, :reads_fail

    def initialize(db, kms, url)
      @db = db
      @kms = kms
      @url = url
      @argvs = []
    end

    def call(argv)
      @argvs << argv
      case argv[1, 2]
      when %w[lambda get-function-configuration]
        ok(JSON.generate("TABLE_NAME" => "t", "SEED_KEY_ID" => "seed-key", "RECEIPT_KEY_ID" => "receipt-key"))
      when %w[lambda get-function-url-config] then ok("#{@url}\n")
      when %w[dynamodb get-item] then get(JSON.parse(opt(argv, "--key")))
      when %w[dynamodb put-item] then put(argv)
      when %w[kms encrypt] then encrypt(argv)
      else raise "unexpected aws call: #{argv[1, 2].join(' ')}"
      end
    end

    private

    def ok(text) = [ text, true, "" ]

    def failed(text) = [ "", false, text ]

    def opt(argv, name) = argv[argv.index(name) + 1]

    def plain(item) = item.to_h { |key, value| [ key, value["N"] ? value["N"].to_i : value["S"] ] }

    def get(key)
      if @reads_fail
        @reads_fail = false if @reads_fail == :once
        return failed("Could not connect to the endpoint URL")
      end

      row = @db.get(plain(key)["pk"], plain(key)["sk"]) or return ok("")
      ok(JSON.generate("Item" => row.compact.to_h { |k, v| [ k, v.is_a?(Integer) ? { "N" => v.to_s } : { "S" => v.to_s } ] }))
    end

    def put(argv)
      @on_put&.call
      item = plain(JSON.parse(opt(argv, "--item")))
      fault, @fault = @fault, nil if item["sk"] == "SEED"
      return failed("An error occurred (AccessDeniedException) when calling the PutItem operation: no") if fault == :refused
      return failed("Read timeout on endpoint URL") if fault == :lost_before
      return failed(fault) if fault.is_a?(String)

      done = @db.transact([ { op: :put, item: item }.merge(condition(argv)) ])
      raise Interrupt if fault == :killed_after
      @reads_fail = :once if fault == :lost_after
      return failed("Read timeout on endpoint URL") if fault == :lost_after
      return failed("An error occurred (ThrottlingException) when calling the PutItem operation (reached max retries: 2)") if fault == :throttled_after

      done ? ok("") : failed("An error occurred (ConditionalCheckFailedException) when calling the PutItem operation")
    end

    def condition(argv)
      expression = opt(argv, "--condition-expression")
      return { absent: true } if expression == "attribute_not_exists(pk)"
      raise "unexpected condition #{expression}" unless expression == "ciphertext = :was"

      { expect: { "ciphertext" => plain(JSON.parse(opt(argv, "--expression-attribute-values")))[":was"] } }
    end

    # KMS never gives the same ciphertext twice.
    def encrypt(argv)
      seed = File.binread(opt(argv, "--plaintext").delete_prefix("fileb://"))
      context = opt(argv, "--encryption-context").split("=", 2)
      @salt = @salt.to_i + 1
      ok(Base64.strict_encode64("#{@kms.encrypt(seed, [ context ].to_h)}#{' ' * @salt}"))
    end
  end

  # The person at the terminal: reads the secret off the screen, types its code.
  class Human
    attr_reader :screen

    def initialize(clock, answers: nil)
      @clock = clock
      @answers = answers
      @screen = +""
    end

    def print(text) = (@screen << text) && nil

    def puts(text = "") = (@screen << text << "\n") && nil

    def flush = nil

    def gets
      return @answers.shift if @answers

      "#{Totp.code(seed, Totp.step_for(@clock.call))}\n"
    end

    # Base32 to bytes, as an authenticator app does it.
    def seed
      bits = @screen[/secret: ([A-Z2-7]+)/, 1].each_char.map { |c| "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".index(c).to_s(2).rjust(5, "0") }.join
      [ bits[0, bits.size / 8 * 8] ].pack("B*")
    end
  end

  def setup
    @home = File.realpath(Dir.mktmpdir)
    @prev = ENV["HOME"]
    ENV["HOME"] = @home
    start_phone_console(now: Time.at(1_800_000_000))
    [ OTHER, HOST ].each { |rp_id| pin(rp_id) }
    @aws = FakeAws.new(@db, @kms, "https://#{HOST}/")
    @shared = @store.for_console(OTHER).seed
  end

  def teardown
    ENV["HOME"] = @prev
    FileUtils.remove_entry(@home)
  end

  def pin(rp_id)
    @store.pin!(base_url: "https://#{rp_id}/", rp_id: rp_id, credentials: @passkey.pinned, receipt_public_key: @signer.public_pem,
                receipt_key_id: "arn:aws:kms:test:key/receipts", now: @now)
  end

  def console(rp_id = HOST) = ApprovalConsole::LocalStore.new.for_console(rp_id)

  def human(**) = Human.new(-> { @now }, **)

  def run_cli(argv, person: human, tty: true, env: {}, parents: [])
    out = StringIO.new
    err = StringIO.new
    build = ->(profile:, region:) { ApprovalConsole::AwsOperator.new(profile: profile, region: region, runner: @aws.method(:call)) }
    bound = ApprovalConsole::Client.for(console, transport: transport, clock: -> { @now })
    status = ApprovalConsoleCli.run(argv, stdin: Tty.new(tty), stdout: out, stderr: err, env: env, store: ApprovalConsole::LocalStore.new,
                                          tty_open: -> { person }, parents: -> { parents }, now: @now,
                                          io: { operator: build, clock: -> { @now }, client: bound, authority: nil, ls_remote: -> { } })
    [ status, out.string, err.string ]
  end

  def rotate(*extra, **) = run_cli([ "totp-rotate", "--console", HOST, "--profile", "p", "--label", "Alpha", *extra ], **)

  def code_of(seed) = Totp.code(seed, Totp.step_for(@now))

  def server_row = @db.get("M##{mid}", "SEED")

  # Sends one request and answers it on the phone with `code`: the HTTP status.
  def approve_on_phone(code, body: open_request)
    @counter += 1
    rid = ApprovalConsole::Canonical.parse(body)["request_id"]
    fields = @passkey.assert(body, rp_id: HOST, counter: @counter)
    @app.call("requestContext" => { "http" => { "method" => "POST", "path" => "/m/#{mid}/r/#{rid}/approve" }, "domainName" => HOST },
              "headers" => {}, "body" => JSON.generate(fields.merge("totp" => code)))[:statusCode]
  end

  def open_request
    attrs = { "type" => "override", "repo" => "repo:x/y", "sha" => "a" * 40, "profile" => nil, "reason" => "why" }
    bound = ApprovalConsole::Client.for(console, transport: transport, clock: -> { @now })
    ApprovalConsole::Remote.submit(attrs, store: console, client: bound, now: @now).first
  end

  def terminal(code, client:, store: console)
    out = StringIO.new
    attrs = { "type" => "override", "repo" => "repo:x/y", "sha" => "a" * 40, "profile" => nil, "reason" => "why" }
    result = ApprovalConsole::TerminalPrompt.approve(attrs, stdin: StringIO.new("#{code}\n"), stdout: out, store: store, now: @now, client: client)
    [ result, out.string ]
  end

  def assert_untouched(row)
    assert_equal row, server_row
    refute_predicate console.own_code, :exist?
    refute_predicate console.own_code, :unfinished?
    @now += 30
    assert_equal 200, approve_on_phone(code_of(@shared)), "the old code still approves"
  end

  # --- the change itself ---

  def test_a_rotated_console_takes_only_its_new_code
    person = human
    status, _out, err = rotate(person: person)

    assert_equal 0, status, err
    @now += 30
    assert_equal 401, approve_on_phone(code_of(@shared)), "the shared code no longer works here"
    assert_equal 200, approve_on_phone(code_of(person.seed))
    assert_equal @shared, console(OTHER).seed, "the other console keeps the shared code"
    refute_equal @shared, console.seed
  end

  def test_an_open_request_stays_valid_and_needs_the_new_code
    body = open_request
    person = human
    rotate(person: person)
    @now += 30
    assert_equal 401, approve_on_phone(code_of(@shared), body: body)
    assert_equal 200, approve_on_phone(code_of(person.seed), body: body)
  end

  def test_the_secret_reaches_only_the_terminal
    person = human
    status, out, err = rotate(person: person)
    assert_equal 0, status
    secret = ApprovalConsole::Base32.encode(person.seed)
    forms = [ secret, person.seed, Base64.strict_encode64(person.seed), Base64.urlsafe_encode64(person.seed, padding: false), person.seed.unpack1("H*") ]
    seen = [ out, err, *@aws.argvs.flatten ].map(&:b)

    forms.each { |form| refute(seen.any? { |text| text.include?(form.b) }, "the secret left the terminal") }
    assert person.screen.end_with?(ApprovalConsoleCli::ALT_OFF), "the screen is cleared"
    assert_equal [ 0o600 ], console.seed_files.map { |file| File.stat(file).mode & 0o777 }.uniq
    assert_empty Dir.glob(File.join(@store.dir, "**", "{seed*,*.tmp}")), "no temporary copy is left"
  end

  def test_the_new_row_closes_the_one_time_secret_page
    rotate
    assert server_row["shown_at"]
  end

  def test_a_second_rotation_replaces_the_first
    first = human
    rotate(person: first)
    @now += 60
    second = human
    assert_equal 0, rotate(person: second).first
    @now += 30
    assert_equal 401, approve_on_phone(code_of(first.seed))
    assert_equal 200, approve_on_phone(code_of(second.seed))
  end

  def test_only_if_shared_leaves_a_rotated_console_alone
    rotate
    row = server_row
    status, _out, err = rotate("--only-if-shared", person: nil)
    assert_equal 0, status
    assert_match(/already has its own code/, err)
    assert_equal row, server_row
  end

  # --- refusals: nothing is written ---

  def test_it_needs_a_person_at_a_terminal
    row = server_row
    [ { tty: false }, { env: { "CLAUDECODE" => "1" } }, { parents: %w[zsh claude] } ].each do |how|
      assert_equal 2, rotate(**how).first, how.inspect
    end
    assert_empty @aws.argvs, "refused before any AWS call"
    assert_untouched(row)
  end

  def test_no_valid_code_typed_changes_nothing
    row = server_row
    [ nil, [ "000000\n", "x\n", "\n" ], [] ].each do |answers|
      person = answers && human(answers: answers)
      status, _out, err = rotate(person: person)
      assert_equal 2, status
      assert_match(/old code still works/, err)
    end
    assert_equal row, server_row
    assert_untouched(row)
  end

  def test_the_wrong_account_stops_before_a_secret_is_shown
    row = server_row
    person = human
    @aws.url = "https://#{NEWER}/"
    assert_match(/answers on/, rotate(person: person)[2])

    @aws.url = "https://#{HOST}/"
    meta = @db.get("M##{mid}", "META")
    @db.seed(meta.merge("machine_key" => OpenSSL::PKey::EC.generate("prime256v1").public_to_pem))
    assert_match(/does not hold this machine's key/, rotate(person: person)[2])
    @db.seed(meta)

    assert_empty person.screen
    assert_untouched(row)
  end

  def test_an_unknown_console_or_a_bad_label_is_refused
    assert_equal 2, run_cli([ "totp-rotate", "--console", NEWER, "--profile", "p", "--label", "Alpha" ]).first
    [ "../x", "", "a\nb" ].each do |label|
      assert_equal 1, run_cli([ "totp-rotate", "--console", HOST, "--profile", "p", "--label", label ]).first
    end
    assert_empty @aws.argvs
  end

  # --- interruptions between each step ---

  def test_a_write_the_service_refused_leaves_the_old_code
    row = server_row
    @aws.fault = :refused
    status, _out, err = rotate
    assert_equal 2, status
    assert_match(/old code still works/, err)
    assert_untouched(row)
  end

  def test_a_crash_after_the_swap_keeps_the_new_code_working_and_the_next_run_finishes
    person = human
    @aws.fault = :killed_after
    assert_raises(Interrupt) { rotate(person: person) }

    assert_predicate console.own_code, :unfinished?
    refute_predicate console.own_code, :exist?, "the local rename never happened"
    @now += 30
    assert_equal 200, approve_on_phone(code_of(person.seed))
    @now += 30
    online = ApprovalConsole::Client.for(console, transport: transport, clock: -> { @now })
    assert_predicate terminal(code_of(person.seed), client: online).first, :ok?

    status, _out, err = rotate("--only-if-shared", person: nil)
    assert_equal 0, status, err
    assert_match(/finished the earlier change/, err)
    assert_equal person.seed, console.seed
    refute_predicate console.own_code, :unfinished?
  end

  def test_a_lost_answer_after_the_write_is_kept_and_finished
    person = human
    @aws.fault = :lost_after
    assert_match(/not known which code/, rotate(person: person)[2])
    assert_predicate console.own_code, :unfinished?
    assert_equal 0, rotate(person: nil).first
    assert_equal person.seed, console.seed
  end

  def test_a_lost_request_is_kept_and_the_next_run_sends_the_same_change
    row = server_row
    person = human
    @aws.fault = :lost_before
    assert_match(/not known which code/, rotate(person: person)[2])
    assert_equal row, server_row
    @now += 30
    assert_equal 200, approve_on_phone(code_of(@shared)), "the old code works until the change lands"

    assert_equal 0, rotate(person: nil).first
    @now += 30
    assert_equal 200, approve_on_phone(code_of(person.seed))
  end

  def test_a_read_that_fails_never_drops_an_unfinished_change
    person = human
    @aws.fault = :lost_after
    rotate(person: person)
    @aws.reads_fail = true
    assert_equal 2, rotate(person: nil).first
    assert_predicate console.own_code, :unfinished?
    @aws.reads_fail = false
    assert_equal 0, rotate(person: nil).first
    assert_equal person.seed, console.seed
  end

  def test_a_retry_refused_after_the_first_attempt_landed_keeps_the_new_code
    person = human
    @aws.fault = :throttled_after
    status, _out, err = rotate(person: person)
    assert_equal 0, status, err
    assert_equal person.seed, console.seed
  end

  def test_a_refused_retry_is_kept_when_the_row_cannot_be_read
    person = human
    @aws.on_put = -> { @aws.reads_fail = true }
    @aws.fault = :throttled_after
    assert_match(/not known which code/, rotate(person: person)[2])
    @aws.reads_fail = false
    @aws.on_put = nil
    assert_equal 0, rotate(person: nil).first
    assert_equal person.seed, console.seed
  end

  def test_a_second_run_never_stages_over_an_unfinished_one
    first = human
    second = human
    test = self
    second.define_singleton_method(:gets) do
      test.lose_the_answer { test.rotate(person: first) } unless @ran
      @ran = true
      super()
    end
    assert_match(/another run left a change unfinished/, rotate(person: second)[2])
    assert_equal 0, rotate(person: nil).first
    assert_equal first.seed, console.seed
  end

  def lose_the_answer
    @aws.fault = :lost_after
    yield
  end

  def test_a_run_that_waited_for_another_finisher_reports_done
    rotate
    ctx = ApprovalConsoleCli::Context.new(store: console, io: { clock: -> { @now } })
    assert_equal :done, ApprovalConsoleCli::NewCode.finish(nil, { "TABLE_NAME" => "t" }, ctx)
  end

  def test_a_failed_rename_keeps_the_staged_seed
    person = human
    broken = File.join(@store.dir, "consoles", HOST, "own_code.json")
    FileUtils.mkdir_p(File.join(broken, "in-the-way"))
    assert_raises(SystemCallError) { rotate(person: person) }
    FileUtils.rm_rf(broken)
    assert_predicate console.own_code, :unfinished?
    assert_equal 0, rotate(person: nil).first
    assert_equal person.seed, console.seed
  end

  def test_a_damaged_staged_file_is_replaced_by_a_new_rotation
    @aws.fault = :lost_after
    rotate
    File.write(console.seed_files.find { |path| path.end_with?("next.json") }, "{")
    @now += 60
    assert_match(/change is unfinished/, terminal(code_of(@shared), client: nil).first.error)
    assert_match(/change unfinished/, run_cli(%w[status])[1])
    abandoned = rotate(person: human(answers: []))[2]
    assert_match(/not known which code/, abandoned)
    refute_match(/old code still works/, abandoned)
    assert_predicate console.own_code, :unfinished?, "an abandoned run still fails closed"

    person = human
    assert_equal 0, rotate("--only-if-shared", person: person).first
    @now += 30
    assert_equal 200, approve_on_phone(code_of(person.seed))
  end

  def test_a_refused_write_over_a_damaged_staged_file_is_not_called_unchanged
    @aws.fault = :lost_after
    rotate
    File.write(console.seed_files.find { |path| path.end_with?("next.json") }, "{")
    person = human
    2.times do |run|
      @aws.fault = :refused
      told = rotate(person: run.zero? ? person : nil)[2]
      assert_match(/not known which code/, told, "run #{run}")
      refute_match(/old code still works/, told)
    end
    assert_equal 0, rotate(person: nil).first
    assert_equal person.seed, console.seed
  end

  def test_only_a_named_refusal_counts_as_not_written
    %w[503 500 InternalServerError ServiceUnavailable RequestTimeoutException SomethingNew].each do |code|
      @aws.fault = "An error occurred (#{code}) when calling the PutItem operation"
      assert_match(/not known which code/, rotate[2], code)
      console.own_code.discard
    end
    %w[AccessDeniedException ValidationException ExpiredTokenException ThrottlingException].each do |code|
      @aws.fault = "An error occurred (#{code}) when calling the PutItem operation"
      assert_match(/old code still works/, rotate[2], code)
    end
  end

  def test_valid_json_with_bad_contents_is_damage
    rotate
    file = console.seed_files.find { |path| path.include?(HOST) }
    good = JSON.parse(File.read(file))
    fence = good["state"]
    bad = [ "", "eA==", "not base64", Base64.strict_encode64("x" * 21), nil ].map { |seed| good.merge("seed" => seed) }
    bad += [ {}, nil, fence.except("lockouts"), fence.merge("last_step" => "1"), fence.merge("failures" => nil), fence.merge("failures" => -1),
             fence.merge("locked_until" => "soon"), fence.merge("locked_until" => 5) ].map { |state| good.merge("state" => state) }
    bad.each do |content|
      File.write(file, JSON.generate(content))
      refute_predicate console.own_code, :usable?, content.inspect
      assert_equal :code_unreadable, console.consume("123456", now: @now + 60).reason
      assert_match(/code unreadable/, run_cli(%w[status])[1])
    end
    assert_equal 0, rotate("--only-if-shared").first
    assert_predicate console.own_code, :usable?
  end

  # Stops the write of own_code.set, the step after the rename.
  def crash_before_the_mark
    blocker = File.join(@store.dir, "consoles", HOST, "own_code.set")
    FileUtils.mkdir_p(File.join(blocker, "in-the-way"))
    assert_raises(SystemCallError) { rotate }
    FileUtils.rm_rf(blocker)
  end

  def test_a_crash_after_the_rename_loses_no_approval_and_no_lockout
    20.times do
      console.consume("12345x", now: @now)
      state = JSON.parse(File.read(@store.path("totp_state.json")))
      @now = Time.iso8601(state["locked_until"]) + 1 if state["locked_until"] && state["lockouts"] < 4
      pin(HOST)
    end
    crash_before_the_mark
    state = console.own_code.state
    assert_equal 4, state["lockouts"]
    assert_operator Time.iso8601(state["locked_until"]), :>, @now + 3600

    @now += 30
    online = ApprovalConsole::Client.for(console, transport: transport, clock: -> { @now })
    assert_predicate terminal(code_of(console.seed), client: online).first, :ok?
    File.delete(console.seed_files.find { |path| path.include?(HOST) })
    assert_predicate console.own_code, :exist?, "the next write set the mark"
  end

  def test_an_unreadable_fence_adds_a_lockout_and_never_shortens_one
    late = (@now + 100_000).utc.iso8601
    [ [ nil, (@now + 86_400).utc.iso8601 ], [ late, late ] ].each do |staged, expected|
      File.write(@store.path("totp_state.json"), "{")
      assert_equal expected, console.carried_state({ "locked_until" => staged, "lockouts" => 4 }, now: @now)["locked_until"]
    end
    assert_equal 0, rotate.first, "a damaged shared fence does not block a rotation"
  end

  def test_a_shared_fence_with_a_wrong_type_counts_as_unreadable
    fence = JSON.parse(File.read(@store.path("totp_state.json")))
    [ { "last_step" => "9" }, { "failures" => nil }, { "lockouts" => "2" }, { "locked_until" => "soon" } ].each do |bad|
      FileUtils.rm_f(Dir.glob(File.join(@store.dir, "consoles", HOST, "own_code*")))
      File.write(@store.path("totp_state.json"), JSON.generate(fence.merge(bad)))
      assert_equal 0, rotate.first, bad.inspect
      assert_predicate console.own_code, :usable?, bad.inspect
      assert_equal (@now + 86_400).utc.iso8601, console.own_code.state["locked_until"]
    end
  end

  def test_a_run_overtaken_at_its_prompt_leaves_the_other_code_in_use
    first = human
    second = human
    test = self
    first.define_singleton_method(:gets) do
      test.rotate(person: second) unless @ran
      @ran = true
      super()
    end
    assert_match(/another run settled this change first; .* which code Alpha uses now/, rotate(person: first)[2])
    refute_predicate console.own_code, :unfinished?
    @now += 60
    assert_predicate console.consume(code_of(second.seed), now: @now), :ok?
  end

  def test_a_voided_change_is_never_reported_as_done
    rotate
    console.own_code.void
    ctx = ApprovalConsoleCli::Context.new(store: console, io: { clock: -> { @now } })
    assert_equal :changed, ApprovalConsoleCli::NewCode.finish(nil, { "TABLE_NAME" => "t" }, ctx)
  end

  def test_a_row_changed_by_something_else_wins
    other = server_row.merge("ciphertext" => "someone-elses")
    @aws.on_put = -> { @db.seed(other) }
    status, _out, err = rotate
    assert_equal 2, status
    assert_match(/changed by something else/, err)
    assert_equal other, server_row
    assert_equal :rotation_unfinished, console.consume(code_of(@shared), now: @now + 60).reason, "the old seed is gone from the console too"

    @aws.on_put = nil
    person = human
    assert_equal 0, rotate(person: person).first, "and a new rotation gets past it"
    assert_equal person.seed, console.seed
  end

  # --- the fence, the lockout and the offline queue ---

  def test_the_replay_fence_is_per_console_once_a_console_has_its_own_code
    rotate
    @now += 60
    assert_predicate console.consume(code_of(console.seed), now: @now), :ok?
    assert_predicate console(OTHER).consume(code_of(@shared), now: @now), :ok?, "the same 30 seconds on another console"
    assert_equal :replay, console.consume(code_of(console.seed), now: @now).reason
    assert_equal :replay, console(OTHER).consume(code_of(@shared), now: @now).reason
    assert_equal :invalid, console.consume(Totp.code(@shared, Totp.step_for(@now) + 1), now: @now).reason
  end

  def test_the_code_typed_to_confirm_is_spent_and_a_lockout_stays_on_its_console
    rotate
    assert_equal :replay, console.consume(code_of(console.seed), now: @now).reason
    5.times { console.consume("12345x", now: @now) }
    assert_equal :locked, console.consume(code_of(console.seed), now: @now).reason
    assert_predicate console(OTHER).consume(code_of(@shared), now: @now), :ok?
  end

  def test_rotating_never_clears_a_lockout
    2.times do
      5.times { console.consume("12345x", now: @now) }
      rotate
      @now += 30
      assert_equal :locked, console.consume(code_of(console.seed), now: @now).reason
      @now += 2 * 86_400
      pin(HOST)
    end
  end

  def test_a_code_spent_while_the_change_was_unfinished_stays_spent
    person = human
    @aws.fault = :lost_after
    rotate(person: person)
    @now += 60
    online = ApprovalConsole::Client.for(console, transport: transport, clock: -> { @now })
    assert_predicate terminal(code_of(person.seed), client: online).first, :ok?
    rotate(person: nil)
    pin(HOST)
    assert_equal :replay, console.consume(code_of(person.seed), now: @now).reason
  end

  def test_offline_approvals_are_synced_with_the_old_code_first
    result, = terminal(code_of(@shared), client: nil)
    assert_predicate result, :ok?
    assert_equal 1, console.unsynced.size
    @now += 60
    assert_equal 0, rotate.first
    assert_empty console.pending
    assert_equal 0, @db.get("M##{mid}", "META")["failures"].to_i, "no old code was offered against the new seed"
  end

  def test_an_offline_approval_queued_during_the_prompt_stops_the_change
    row = server_row
    person = human
    test = self
    person.define_singleton_method(:gets) do
      test.terminal(test.code_of(test.console.seed), client: nil)
      super()
    end
    assert_match(/queued meanwhile/, rotate(person: person)[2])
    assert_equal row, server_row
    assert_equal 1, console.unsynced.size
  end

  def test_an_offline_code_is_refused_while_a_change_is_unfinished
    person = human
    @aws.fault = :lost_after
    rotate(person: person)
    @now += 60
    [ @shared, person.seed ].each do |seed|
      result, = terminal(code_of(seed), client: nil)
      assert_match(/change is unfinished/, result.error)
    end
    assert_empty console.pending
    assert_predicate console(OTHER).consume(code_of(@shared), now: @now), :ok?
  end

  def test_a_damaged_or_lost_code_file_fails_closed_prints_nothing_and_can_be_replaced
    [ ->(text) { text.sub('"seed": ', '"seed": x') }, ->(text) { text.sub("{", "") }, ->(text) { text[0, 40] }, ->(_) { } ].each do |damage|
      rotate
      seed = console.seed
      file = console.seed_files.find { |path| path.include?(HOST) }
      damage.call(File.read(file)).then { |text| text ? File.write(file, text) : File.delete(file) }
      @now += 60

      assert_equal :code_unreadable, console.consume(code_of(@shared), now: @now).reason
      failure = assert_raises(ApprovalConsole::OwnCode::Unreadable) { console.seed }
      assert_nil failure.cause, "a JSON error quotes the file"
      online = ApprovalConsole::Client.for(console, transport: transport, clock: -> { @now })
      result, prompt = terminal(code_of(seed), client: online)
      assert_predicate result, :ok?, "the console accepted it: #{result.error}"
      assert_match(/its own entry/, prompt)
      shown = run_cli(%w[status]).join("\n") + terminal(code_of(seed), client: nil).first.error + failure.message
      assert_match(/run totp-rotate for it/, shown)
      Base64.strict_encode64(seed).each_char.each_cons(8) { |part| refute_includes shown, part.join }

      assert_equal 0, rotate("--only-if-shared").first
      assert_equal :locked, console.consume(code_of(console.seed), now: @now + 30).reason, "the lost fence counts as a lockout"
      @now += 90_000
      pin(HOST)
    end
  end

  # --- what the person is told ---

  def test_the_prompt_names_the_entry_and_the_console
    _result, shown = terminal("000000", client: nil)
    assert_match(/shared entry, for console #{Regexp.escape(HOST)}/, shown)
    rotate
    _result, shown = terminal("000000", client: nil)
    assert_match(/the Alpha entry, for console #{Regexp.escape(HOST)}/, shown)
    @now += 60
    @aws.fault = :lost_after
    rotate
    _result, shown = terminal("000000", client: nil)
    assert_match(/the old or the new entry \(a code change is unfinished, so either may be live\)/, shown)
  end

  def test_status_shows_each_console_and_an_unfinished_change_but_no_secret
    person = human
    @aws.fault = :lost_after
    rotate(person: person)
    unfinished = run_cli(%w[status])[1]
    assert_match(/code shared; change unfinished/, unfinished)
    rotate(person: nil)
    done = run_cli(%w[status])[1]
    assert_match(/code own \(Alpha\)$/, done)
    assert_match(/code shared$/, done)
    [ unfinished, done ].each do |text|
      refute_includes text, ApprovalConsole::Base32.encode(person.seed)
      refute_includes text, Base64.strict_encode64(person.seed)
    end
  end

  def test_the_host_check_covers_every_seed_file
    rotate
    assert_empty ApprovalConsole::HostHealth.check(store: @store, home: @home).reasons
    File.chmod(0o644, console.seed_files.last)
    assert_match(/not 600/, ApprovalConsole::HostHealth.check(store: @store, home: @home).reasons.join)
  end

  # --- stores and machines that know nothing of this ---

  def test_a_store_without_own_codes_reads_as_before
    assert_equal @shared, console.seed
    assert_predicate console.consume(code_of(@shared), now: @now), :ok?
    assert_equal :replay, console(OTHER).consume(code_of(@shared), now: @now).reason, "a shared code keeps one fence"
    assert_equal Totp.step_for(@now), JSON.parse(File.read(@store.path("totp_state.json")))["last_step"]
  end

  def test_another_mac_on_the_same_console_is_not_touched
    theirs = { "pk" => "M#other-mac", "sk" => "SEED", "ciphertext" => "theirs" }
    @db.seed(theirs)
    rotate
    assert_equal theirs, @db.get("M#other-mac", "SEED")
  end

  # --- enroll ---

  def seed_row(rp_id, person: human)
    ctx = ApprovalConsoleCli::Context.new(stderr: StringIO.new, store: ApprovalConsole::LocalStore.new, tty_open: -> { person }, io: { clock: -> { @now } })
    operator = ApprovalConsole::AwsOperator.new(profile: "p", region: "r", runner: @aws.method(:call))
    ApprovalConsoleCli::Enroll.seed_row(operator, operator.function_env("f"), { rp_id: rp_id, label: "Gamma" }, ctx)
  end

  def stored_seed = @kms.decrypt(Base64.urlsafe_decode64(server_row["ciphertext"]), "machine_id" => mid)

  def test_a_later_console_gets_its_own_code_at_enroll
    @db.items.delete([ "M##{mid}", "SEED" ])
    person = human
    assert_equal :done, seed_row(NEWER, person: person)
    assert_equal person.seed, console(NEWER).seed
    assert_equal person.seed, stored_seed
    assert_equal @shared, console(OTHER).seed
  end

  def test_the_first_console_keeps_the_seed_from_totp_enroll
    FileUtils.rm_rf(@store.path("consoles"))
    @db.items.delete([ "M##{mid}", "SEED" ])
    assert_equal :created, seed_row(NEWER, person: nil)
    assert_equal @shared, stored_seed
  end

  def test_enrolling_again_never_changes_a_row_and_restores_a_lost_one
    rotate
    row = server_row
    assert_equal :exists, seed_row(HOST, person: nil)
    assert_equal row, server_row
    @db.items.delete([ "M##{mid}", "SEED" ])
    assert_equal :created, seed_row(HOST, person: nil)
    assert_equal console.seed, stored_seed
  end

  def test_a_lost_row_of_a_shared_console_gets_the_shared_seed_back
    @db.items.delete([ "M##{mid}", "SEED" ])
    assert_equal :created, seed_row(HOST, person: nil)
    assert_equal @shared, stored_seed
  end

  def test_an_enroll_cut_off_by_aws_says_so_and_status_lists_it
    @db.items.delete([ "M##{mid}", "SEED" ])
    @aws.url = "https://#{NEWER}/"
    person = human
    @aws.fault = :lost_after
    status, _out, err = run_cli([ "enroll", "--url", "https://#{NEWER}/", "--profile", "p", "--label", "Gamma" ], person: person)
    assert_equal 2, status
    assert_match(/Keep both app entries and run enroll again/, err)
    assert_match(/#{Regexp.escape(NEWER)} not enrolled yet; it has a code here/, run_cli(%w[status])[1])
    assert_equal :done, seed_row(NEWER, person: nil)
    assert_equal person.seed, console(NEWER).seed
  end

  def test_enroll_settles_a_voided_change_when_it_restores_the_row
    @aws.fault = :lost_before
    rotate
    @db.items.delete([ "M##{mid}", "SEED" ])
    assert_match(/changed by something else/, rotate(person: nil)[2])
    assert_equal :created, seed_row(HOST, person: nil)
    refute_predicate console.own_code, :unfinished?
    assert_equal @shared, stored_seed
  end

  def test_enroll_never_discards_a_change_staged_after_its_put
    @db.items.delete([ "M##{mid}", "SEED" ])
    console.own_code.void
    fence = console.fresh_state(1)
    @aws.on_put = -> { console.own_code.stage(seed: "s" * 20, label: "Other", ciphertext: "c", replaces: nil, state: fence) }
    assert_equal :created, seed_row(HOST, person: nil)
    assert_predicate console.own_code, :resumable?, "the other run's only copy is kept"
  end

  def test_an_interrupted_enroll_is_finished_by_the_next
    @db.items.delete([ "M##{mid}", "SEED" ])
    person = human
    @aws.fault = :killed_after
    assert_raises(Interrupt) { seed_row(NEWER, person: person) }
    assert_equal :done, seed_row(NEWER, person: nil)
    assert_equal person.seed, console(NEWER).seed
  end
end
