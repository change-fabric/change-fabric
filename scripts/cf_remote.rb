#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'open3'
require 'optparse'
require 'securerandom'
require 'date'
require 'time'
require 'yaml'
require_relative 'cf_remote/store'
require_relative 'cf_remote/lease'
require_relative 'cf_remote/ledger'
require_relative 'test_manifest'

# Remote gate runs on AWS: request a full-suite run of one sha on CodeBuild or
# on a launch-per-run EC2 instance, wait for it, read its signed verdict, and
# report spend against the month's cap.
#
# Every aws argv is an array ending in `--profile change-fabric --region
# us-east-1`, and the caller's account is checked before any other call. A
# request is refused (exit 6) before any AWS write when month-to-date spend
# plus the run's worst-case cost would pass the cap. The executor is
# injectable: it takes argv and returns [stdout, stderr, status].
module CfRemote
  PROFILE = 'change-fabric'
  REGION = 'us-east-1'
  ACCOUNT_ID = '554340864373'
  REPO = 'change-fabric/change-fabric'
  CONFIG = File.expand_path('../config/remote.yml', __dir__)
  CHANNEL = 'gate'
  RUNNERS = %w[codebuild ec2].freeze
  HEX40 = /\A[0-9a-f]{40}\z/

  EXIT_OK = 0
  EXIT_FAIL = 1
  EXIT_USAGE = 2
  EXIT_REFUSED = 3
  EXIT_OVER_CAP = 6
  EXIT_LEASE = 7
  EXIT_AWS = 8

  # Margin past a runner's hard timeout before its reservation stops counting.
  RESERVATION_MARGIN_S = 15 * 60

  # A failure before a runner's start call was accepted: nothing launched.
  class NotLaunched < StandardError
    attr_reader :original

    def initialize(original)
      @original = original
      super(original.message)
    end
  end

  # A profile, account or config value other than the pinned ones.
  class Refused < StandardError; end
  class Usage < StandardError; end

  # Job kinds and who runs them. The gate kinds run here; the others belong
  # to the compute box launcher, which this harness only delegates to.
  ADAPTERS = {
    'gate-run-codebuild' => { runner: 'codebuild' },
    'gate-run-ec2' => { runner: 'ec2' },
    'walkthrough-render' => { delegate: 'compute_box.rb' },
    'qa-run' => { delegate: 'compute_box.rb' }
  }.freeze

  module_function

  def adapter(kind, scripts_dir: __dir__)
    spec = ADAPTERS.fetch(kind) { raise Usage, "unknown job kind #{kind}" }
    return spec unless spec[:delegate]

    path = File.join(scripts_dir, spec[:delegate])
    raise Usage, "#{kind} runs through #{spec[:delegate]}, which is not installed" unless File.file?(path)

    spec.merge(path: path)
  end

  # Loads config/remote.yml and refuses one that names another profile,
  # region or account.
  def load_config(path = CONFIG)
    config = YAML.safe_load_file(path)
    { 'profile' => PROFILE, 'region' => REGION, 'account_id' => ACCOUNT_ID }.each do |k, want|
      raise Refused, "#{File.basename(path)} #{k} is #{config[k].inspect}, only #{want} is allowed" unless config[k] == want
    end
    config
  end

  def cap_for(config, month)
    caps = config.fetch('caps_usd')
    Float(caps.fetch(month) { caps.fetch('default') })
  end

  # USD per second for a runner, from the configured rates.
  def rate_per_s(config, runner)
    rates = config.fetch('rates')
    case runner
    when 'codebuild' then rates.fetch('codebuild_general1_large_per_min') / 60.0
    when 'ec2' then rates.fetch("ec2_#{config.fetch('ec2_instance_type').tr('.', '_')}_per_h") / 3600.0
    end
  end

  def timeout_s(config, runner) = config.fetch('timeouts').fetch("#{runner}_min") * 60

  # Worst case for one run: the rate times the hard timeout.
  def estimate_usd(config, runner) = rate_per_s(config, runner) * timeout_s(config, runner)

  # Runs one gate command against AWS.
  class Harness
    def initialize(config:, executor: Open3.method(:capture3), store: nil, now: -> { Time.now.utc },
                   sleeper: ->(s) { sleep(s) }, verifier: nil, out: $stdout, poll_s: 30)
      @config, @executor, @now, @sleeper, @out, @poll_s = config, executor, now, sleeper, out, poll_s
      @store = store || S3Store.new(bucket: config.fetch('bucket'), aws: method(:aws))
      @verifier = verifier || method(:default_verifier)
    end

    # argv for the aws CLI. Public so a test can pin the exact form.
    def aws_argv(*args) = [ 'aws', *args, '--profile', PROFILE, '--region', REGION ]

    def aws(*args)
      out, err, status = @executor.call(*aws_argv(*args))
      [ out.to_s, err.to_s, status.respond_to?(:success?) ? status.success? : status ]
    end

    def aws_json(*args)
      out, err, ok = aws(*args)
      raise AwsError, "aws #{args.take(2).join(' ')} failed: #{err.lines.first&.strip}" unless ok

      out.strip.empty? ? {} : JSON.parse(out)
    end

    # Refuses unless the profile's caller is the change-fabric account.
    def guard!
      return if @guarded

      account = aws_json('sts', 'get-caller-identity')['Account']
      raise Refused, "profile #{PROFILE} resolves to account #{account.inspect}, not #{ACCOUNT_ID}" unless account == ACCOUNT_ID

      @guarded = true
    end

    def resolve_sha(ref)
      out, err, status = @executor.call('gh', 'api', "repos/#{REPO}/commits/#{ref}", '--jq', '.sha')
      ok = status.respond_to?(:success?) ? status.success? : status
      sha = out.to_s.strip
      raise Usage, "cannot resolve #{ref}: #{err.to_s.lines.first&.strip}" unless ok && HEX40.match?(sha)

      sha
    end

    def month = @now.call.strftime('%Y-%m')
    def ledger = Ledger.new(@store)
    def lease = Lease.new(@store, now: @now)

    # Starts one run per runner and returns their run refs. Reserves every
    # runner's worst case in one write first, refusing over the cap.
    #
    # A reservation is cancelled only when its runner certainly never
    # launched: the error came before the start call, or the start call itself
    # was refused. A failure after a start call was accepted leaves the
    # reservation open until it expires.
    def request(ref, runners:)
      refs = []
      sha = resolve_sha(ref)
      guard!
      at = month
      ids = reserve(runners, sha, at)
      runners.zip(ids).each { |runner, id| refs << start(runner, sha, id, at) }
      refs
    rescue NotLaunched => e
      cancel(ids.drop(refs.size), at)
      raise e.original
    rescue StandardError
      cancel(Array(ids).drop(refs.size + 1), at)
      raise
    end

    # Polls a run to its end, charges the ledger and frees the lease.
    # Returns true when the run succeeded.
    def wait(run_ref)
      guard!
      runner, id = parse_ref(run_ref)
      deadline = @now.call + CfRemote.timeout_s(@config, runner) + 900
      loop do
        result = runner == 'codebuild' ? codebuild_state(id) : ec2_state(run_ref)
        return finish(run_ref, runner, *result) if result

        raise Usage, "#{run_ref} still running past its timeout" if @now.call > deadline

        @sleeper.call(@poll_s)
      end
    end

    # True when some receipt under verdicts/<sha>/ verifies.
    def verdict(ref, policy_digest:)
      sha = resolve_sha(ref)
      guard!
      keys = @store.keys("verdicts/#{sha}/")
      return say("no receipt for #{sha}") && false if keys.empty?

      keys.any? do |key|
        problems = @verifier.call(@store.get(key)&.first, pins: Array(@config['receipt_pins']), sha: sha,
                                  policy_digest: policy_digest, file_count: TestManifest.load.size, now: @now.call)
        say(problems.empty? ? "#{key}: verified" : "#{key}: #{problems.join('; ')}")
        problems.empty?
      end
    end

    def status
      guard!
      now = @now.call
      held = ledger.reserved(month, now: now)
      say(format('month %<m>s: spent %<s>.2f USD, reserved %<r>.2f, target %<t>.2f, cap %<c>.2f',
                 m: month, s: ledger.spent(month, now: now) - held, r: held, t: @config.fetch('target_usd'),
                 c: CfRemote.cap_for(@config, month)))
      ledger_months.each do |m|
        ledger.expired(m, now: now).each do |channel, id, o|
          say("expired reservation #{channel} #{id} (#{o['estimate_usd']} USD, expired #{o['expires_at']}); " \
              'teardown closes it')
        end
      end
      leases = lease.all
      say('no live runs') if leases.empty?
      leases.each { |name, body| say("#{name}: #{body['run_ref']} until #{body['expires_at']}") }
      true
    end

    # Stops every running build and sets the ASG to 0.
    def teardown
      guard!
      project = @config.fetch('codebuild_project')
      ids = aws_json('codebuild', 'list-builds-for-project', '--project-name', project)['ids'] || []
      unless ids.empty?
        builds = aws_json('codebuild', 'batch-get-builds', '--ids', *ids)['builds'] || []
        builds.select { |b| b['buildStatus'] == 'IN_PROGRESS' }.each do |b|
          aws_json('codebuild', 'stop-build', '--id', b['id'])
          say("stopped #{b['id']}")
        end
      end
      set_desired(0)
      say("#{@config.fetch('asg_name')} desired 0")
      closed = ledger_months.sum { |m| ledger.close_expired(month: m, now: @now.call) }
      say("closed #{closed} expired reservation(s)") if closed.positive?
      true
    end

    def killswitch(state)
      verb = { 'on' => 'attach-role-policy', 'off' => 'detach-role-policy' }.fetch(state) do
        raise Usage, 'killswitch takes on or off'
      end
      guard!
      arn = "arn:aws:iam::#{ACCOUNT_ID}:policy/#{@config.fetch('deny_policy')}"
      aws_json('iam', verb, '--role-name', @config.fetch('invoker_role'), '--policy-arn', arn)
      say("kill switch #{state}")
      true
    end

    private

    def say(line)
      @out.puts(line)
      true
    end

    # One reservation per runner, each admitted against the cap in the ledger's
    # conditional write. A refusal cancels the ones already taken.
    def reserve(runners, sha, at)
      now = @now.call
      entries = runners.map do |runner|
        { 'id' => "#{runner}:pending:#{sha[0, 12]}:#{SecureRandom.uuid}", 'runner' => runner,
          'estimate_usd' => CfRemote.estimate_usd(@config, runner),
          'expires_at' => (now + CfRemote.timeout_s(@config, runner) + RESERVATION_MARGIN_S).iso8601 }
      end
      ledger.reserve_all!(month: at, channel: CHANNEL, entries: entries, cap_usd: CfRemote.cap_for(@config, at), now: now)
      entries.map { |e| e['id'] }
    end

    def cancel(ids, at)
      ids.each { |id| ledger.cancel(month: at, channel: CHANNEL, id: id) }
    end

    # This month and the one before: a reservation lives under a day.
    def ledger_months
      this = @now.call
      [ month, (Date.new(this.year, this.month, 1) << 1).strftime('%Y-%m') ]
    end

    # Raises NotLaunched for any failure before the start call was accepted.
    # A failure after it propagates as itself, and the reservation stays.
    def start(runner, sha, reservation, at)
      name = "#{CHANNEL}-#{runner}"
      run_id = runner == 'ec2' ? "ec2-#{sha[0, 12]}-#{@now.call.to_i}" : nil
      not_launched { lease.acquire(name, run_ref: reservation, ttl_s: CfRemote.timeout_s(@config, runner) + 600) }
      begin
        not_launched { put_ec2_request(sha, run_id) } if run_id
        out = not_launched { launch_call { runner == 'codebuild' ? codebuild_start_argv(sha) : desired_argv(1) } }
      rescue NotLaunched
        lease.release(name, run_ref: reservation)
        raise
      end
      run_ref = run_id ? "ec2:#{run_id}" : "codebuild:#{JSON.parse(out).fetch('build').fetch('id')}"
      record(name, run_ref)
      ledger.rekey(month: at, channel: CHANNEL, from: reservation, to: run_ref)
      say("#{run_ref} requested for #{sha}")
      run_ref
    end

    def record(name, run_ref)
      body, etag = @store.get(lease.key(name))
      @store.put(lease.key(name), body.merge('run_ref' => run_ref), if_match: etag)
    end

    def not_launched
      yield
    rescue StandardError => e
      raise NotLaunched.new(e)
    end

    # The start call. A refused call (non-zero exit) is raised as AwsError and
    # means nothing launched; its stdout is returned otherwise.
    def launch_call
      argv = yield
      out, err, ok = aws(*argv)
      raise AwsError, "aws #{argv.take(2).join(' ')} failed: #{err.lines.first&.strip}" unless ok

      out
    end

    def codebuild_start_argv(sha)
      [ 'codebuild', 'start-build', '--project-name', @config.fetch('codebuild_project'), '--source-version', sha ]
    end

    def desired_argv(count)
      [ 'autoscaling', 'set-desired-capacity', '--auto-scaling-group-name', @config.fetch('asg_name'),
        '--desired-capacity', count.to_s ]
    end

    def put_ec2_request(sha, run_id)
      @store.put("reports/#{run_id}/request.json",
                 { 'sha' => sha, 'run_id' => run_id, 'requested_at' => @now.call.iso8601 }, if_none_match: true)
    end

    def set_desired(count) = aws_json(*desired_argv(count))

    def parse_ref(run_ref)
      runner, id = run_ref.to_s.split(':', 2)
      raise Usage, "run ref #{run_ref.inspect} is not codebuild:<id> or ec2:<id>" unless RUNNERS.include?(runner) && id

      [ runner, id ]
    end

    # [ok, seconds] once the build has ended, else nil.
    def codebuild_state(id)
      build = (aws_json('codebuild', 'batch-get-builds', '--ids', id)['builds'] || []).first
      raise Usage, "no build #{id}" unless build
      return nil if build['buildStatus'] == 'IN_PROGRESS'

      [ build['buildStatus'] == 'SUCCEEDED', Time.parse(build['endTime']) - Time.parse(build['startTime']) ]
    end

    # The instance terminates itself and decrements the group, so the run is
    # over once the group is empty at desired 0. Seconds count from the lease.
    def ec2_state(run_ref)
      group = aws_json('autoscaling', 'describe-auto-scaling-groups', '--auto-scaling-group-names',
                       @config.fetch('asg_name'))['AutoScalingGroups']&.first
      return nil if group && (group['DesiredCapacity'].to_i.positive? || !Array(group['Instances']).empty?)

      held = lease.held("#{CHANNEL}-ec2")
      started = held['acquired_at'] if held && held['run_ref'] == run_ref
      [ true, started ? @now.call - Time.iso8601(started) : CfRemote.timeout_s(@config, 'ec2') ]
    end

    def finish(run_ref, runner, ok, seconds)
      usd = (CfRemote.rate_per_s(@config, runner) * seconds).round(4)
      fresh = ledger.complete(month: accounting_month(run_ref), channel: CHANNEL,
                              entry: { 'run_ref' => run_ref, 'runner' => runner, 'seconds' => seconds.round, 'usd' => usd })
      say("#{run_ref} was already charged; not charged again") unless fresh
      unless lease.release("#{CHANNEL}-#{runner}", run_ref: run_ref)
        say("lease #{CHANNEL}-#{runner} is not held by #{run_ref}; left in place")
      end
      say(format('%<r>s %<s>s after %<t>ds, %<u>.4f USD', r: run_ref, s: ok ? 'ended' : 'failed', t: seconds, u: usd))
      ok
    end

    # The month the run was reserved or recorded in, so a run that ends after
    # midnight on the first replaces its reservation where it was admitted.
    # Runs are capped well under a day, so this month and the one before cover
    # every case; a run found in neither is charged to this month.
    def accounting_month(run_ref)
      ledger_months.find { |m| ledger.knows?(month: m, channel: CHANNEL, run_ref: run_ref) } || month
    end

    # The receipt verifier lands separately; it is loaded only when a verdict
    # is asked for.
    def default_verifier(receipt, **kw)
      require_relative 'change_remote_receipt'
      ChangeRemoteReceipt.verify(receipt, **kw)
    end
  end

  USAGE = <<~TEXT
    usage: cf_remote.rb request <sha> [--runner codebuild|ec2|both]
           cf_remote.rb wait <run_ref>
           cf_remote.rb verdict <sha> --policy-digest sha256:<hex>
           cf_remote.rb status | teardown | killswitch on|off
  TEXT

  def run(argv, out: $stdout, err: $stderr, **harness_opts)
    opts = parse(argv)
    config = load_config(opts[:config] || CONFIG)
    harness = Harness.new(config: config, out: out, **harness_opts)
    dispatch(harness, config, opts) ? EXIT_OK : EXIT_FAIL
  rescue Usage, OptionParser::ParseError => e
    err.puts(e.message, USAGE)
    EXIT_USAGE
  rescue Refused => e
    err.puts("refused: #{e.message}")
    EXIT_REFUSED
  rescue OverCap => e
    err.puts("refused: #{e.message}")
    EXIT_OVER_CAP
  rescue LeaseHeld => e
    err.puts("refused: #{e.message}")
    EXIT_LEASE
  rescue AwsError, Conflict => e
    err.puts(e.message)
    EXIT_AWS
  end

  def parse(argv)
    opts = {}
    rest = OptionParser.new do |o|
      o.on('--runner R') { |v| opts[:runner] = v }
      o.on('--profile P') { |v| raise Refused, "profile #{v} refused; only #{PROFILE} is used" unless v == PROFILE }
      o.on('--policy-digest D') { |v| opts[:policy_digest] = v }
      o.on('--config PATH') { |v| opts[:config] = v }
    end.parse(argv)
    opts.merge(command: rest.shift, args: rest)
  end

  def dispatch(harness, config, opts)
    arg = opts[:args].first
    case opts[:command]
    when 'request' then harness.request(need(arg, 'sha'), runners: runners(opts[:runner] || config['default_runner']))
    when 'wait' then harness.wait(need(arg, 'run_ref'))
    when 'verdict' then harness.verdict(need(arg, 'sha'), policy_digest: need(opts[:policy_digest], '--policy-digest'))
    when 'status' then harness.status
    when 'teardown' then harness.teardown
    when 'killswitch' then harness.killswitch(need(arg, 'on or off'))
    else raise Usage, "unknown command #{opts[:command].inspect}"
    end
  end

  def need(value, what)
    raise Usage, "missing #{what}" if value.nil? || value.empty?

    value
  end

  def runners(value)
    return RUNNERS if value == 'both'
    raise Usage, "runner #{value.inspect} is not codebuild, ec2 or both" unless RUNNERS.include?(value)

    [ value ]
  end
end

exit(CfRemote.run(ARGV)) if $PROGRAM_NAME == __FILE__
