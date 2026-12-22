#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'json'
require 'open3'
require 'openssl'
require 'optparse'
require 'time'
require_relative 'approval_console/canonical'
require_relative 'approval_console/verifier'
require_relative 'change_policy'
require_relative 'change_prod_claim'
require_relative 'change_prod_envelope'
require_relative 'change_prod_store'

# The runner-side gate: everything the generated cf-prod.yml checks before it
# touches a credential. It trusts nothing in the request or approval refs. The
# envelope is revalidated against the base-branch config, the approval proof is
# verified offline against the pinned credentials (public keys, rpId, receipt
# key, machine ids, repo) committed on base, and the approved body must be bound
# to the recomputed request digest. Any failure is a refusal with one reason.
#
# The credentials file (schema_version 2) holds one entry per approver. Every
# entry must match a `change_policy.approvers` entry in base CHANGE.md on id,
# rp_id and receipt key fingerprint, or the whole run refuses. A machine id
# belongs to exactly one entry, and the proof is verified against that entry's
# keys only, never a union of them.
#
# A proof with neither a passkey assertion nor a console receipt (`totp-terminal`,
# level :local) carries nothing cryptographic, and the machine ids are public,
# so anyone able to write refs/cf-prod/approvals could forge one. The runner
# never accepts it, for any profile: it needs a passkey assertion or a console
# receipt. Staging waits for the console receipt phase.
module ChangeProdGate
  APPROVAL_PROTOCOL = 'cf.prod.approval/2'
  # The only runner the generated workflow serves (change_config.runners.prod).
  RUNNER = 'prod'
  LOCAL_REFUSAL = 'a proof with no passkey assertion or console receipt is never accepted; ' \
                  'staging waits for the console receipt phase'
  DEFAULT_TTL_MINUTES = 30
  MAX_TTL_MINUTES = 60
  CLOCK_SKEW = 300

  AUTOPILOT_PROTOCOL = 'cf.prod.autopilot/1'
  AUTOPILOT_KEYS = %w[autopilot_id proof protocol].freeze

  CREDENTIALS_SCHEMA = 2
  CREDENTIALS_KEYS = %w[approvers repo schema_version].freeze
  ENTRY_KEYS = %w[credentials id machine_ids receipt_public_key rp_id].freeze
  REGENERATE = 'regenerate the prod runner: ruby ~/.claude/cf/bin/change_prod_runner_gen.rb'

  Result = Struct.new(:ok, :reason, :envelope, :level, :autopilot_id, :approver, keyword_init: true) do
    def ok? = ok
  end

  # `approvers` are the file's entries; `unpinned` the ids base CHANGE.md lists
  # that have no entry, so cannot approve prod.
  Pinned = Data.define(:repo, :approvers, :unpinned)
  PinnedApprover = Data.define(:id, :rp_id, :receipt_public_key, :machine_ids, :credentials)

  class Refuse < StandardError; end

  module_function

  # request_id -> Result. `config` is the base-branch frontmatter hash,
  # `credentials` the pinned credentials hash, `allowed` the environments the
  # generated workflow has jobs for.
  def verify(store:, request_id:, config:, credentials:, allowed:, now: Time.now)
    envelope = load_request(store, request_id, config)
    refuse("environment #{envelope['environment']} has no job in this workflow") unless allowed.include?(envelope['environment'])
    pinned = pinned(credentials, config)
    # An approval ref for this request keeps today's rules, whatever else exists;
    # only a request with no approval ref may fall back to an autopilot.
    return verify_autopilot(store, envelope, pinned, config, now) unless store.exists?('approvals', request_id)

    approval = load_approval(store, request_id, envelope)
    proof = approval['proof']
    body = parse_body(proof)
    approver = approver_for(pinned, body['machine_id'])
    result = check_proof(proof, envelope, body, pinned.repo, approver)
    check_level(result, config)
    check_lifetime(body, config, now)
    Result.new(ok: true, envelope: envelope, level: result.level, approver: approver.id)
  rescue Refuse, ChangeProdEnvelope::Invalid, ChangeProdStore::Error => e
    Result.new(ok: false, reason: e.message)
  end

  def refuse(reason) = raise(Refuse, reason)

  def check_level(result, config)
    refuse(LOCAL_REFUSAL) unless %i[passkey receipt].include?(result.level)
    refuse('the remote approval policy needs a console receipt: a passkey assertion alone does not prove the TOTP factor') if proof_policy(config) == 'remote' && result.level != :receipt
  end

  # No per-action approval: an unexpired, unended, pinned autopilot for this
  # repo that lists `prod` stands in for it. Any problem with every candidate is
  # a refusal naming each reason. The runner then applies the recovery
  # precondition (change_prod_recovery.rb) before any destructive statement.
  def verify_autopilot(store, envelope, pinned, config, now)
    ids = store.list('autopilots')
    refuse('no approval ref and no autopilot ref') if ids.empty?
    problems = []
    ids.each do |id|
      approver = autopilot_approver(store, id, pinned, config, now)
      return Result.new(ok: true, envelope: envelope, level: :autopilot, autopilot_id: id, approver: approver.id)
    rescue Refuse, ChangeProdStore::Error => e
      problems << "#{id[0, 12]}: #{e.message}"
    end
    refuse("no approval ref and no usable autopilot (#{problems.join('; ')})")
  end

  # The approver whose console signed autopilot `id`; refuses when it is not usable.
  def autopilot_approver(store, id, pinned, config, now)
    record = store.read('autopilots', id)
    refuse_problem(autopilot_shape_problem(record, id))
    proof = record['proof']
    body = parse_body(proof)
    refuse_problem(autopilot_scope_problem(body, id, proof, pinned.repo))
    approver = approver_for(pinned, body['machine_id'])
    refuse('ended') if store.exists?('autopilot-ends', id)
    check_level(check_autopilot_proof(proof, body, pinned.repo, approver), config)
    refuse_problem(autopilot_time_problem(body, now))
    approver
  end

  def refuse_problem(problem) = problem && refuse(problem)

  def autopilot_shape_problem(record, id)
    return 'record is not an object' unless record.is_a?(Hash)
    return "keys are not #{AUTOPILOT_KEYS.join(', ')}" unless record.keys.sort == AUTOPILOT_KEYS
    return "protocol is not #{AUTOPILOT_PROTOCOL}" unless record['protocol'] == AUTOPILOT_PROTOCOL
    return 'autopilot_id does not match its ref' unless record['autopilot_id'] == id
    return 'proof is not an object' unless record['proof'].is_a?(Hash)

    nil
  end

  def autopilot_scope_problem(body, id, proof, repo)
    return 'not an autopilot body' unless body['type'] == 'autopilot'
    return 'id is not the body hash' unless ApprovalConsole::Canonical.body_sha256(proof['body']) == id
    return 'for another repo' unless body['repo'] == repo
    return 'prod is not in its scope' unless body['scope_list'].is_a?(Array) && body['scope_list'].include?('prod')

    nil
  end

  # The signed body is bound as it is (the verifier re-derives every signed field
  # from it); the repo is the pinned one, not the body's own claim.
  def check_autopilot_proof(proof, body, repo, approver)
    keys = %w[type machine_id repo sha profile] + ApprovalConsole::Canonical::PER_TYPE.fetch('autopilot')
    expected = body.slice(*keys).merge('repo' => repo)
    result = verifier(approver).verify(proof, expected: expected)
    refuse("autopilot proof refused: #{result.reason}") unless result.ok?

    result
  end

  def autopilot_time_problem(body, now)
    created = ApprovalConsole::Canonical.parse_time(body['created_at'])
    ends = ApprovalConsole::Canonical.parse_time(body['autopilot_expires_at'])
    return 'has no valid signed times' unless created && ends
    return 'has expired' unless now < ends
    return 'is dated in the future' if created - now > CLOCK_SKEW

    nil
  end

  def load_request(store, request_id, config)
    envelope = store.read('requests', request_id)
    ChangeProdEnvelope.validate(envelope, config: config)
    refuse('request_id does not match its ref') unless envelope['request_id'] == request_id
    runner = config.dig('change_config', 'operations', envelope['op'], 'runner')
    refuse("op #{envelope['op']} is bound to runner #{runner.inspect}, not #{RUNNER}") unless runner == RUNNER
    envelope
  rescue ChangeProdStore::Missing
    refuse('no request ref')
  end

  def load_approval(store, request_id, envelope)
    approval = store.read('approvals', request_id)
    refuse('approval record is not an object') unless approval.is_a?(Hash)
    refuse("approval keys are not #{%w[protocol request_id digest proof].join(', ')}") unless approval.keys.sort == %w[digest proof protocol request_id].sort
    refuse("approval protocol is not #{APPROVAL_PROTOCOL}") unless approval['protocol'] == APPROVAL_PROTOCOL
    refuse('approval request_id does not match') unless approval['request_id'] == request_id
    refuse('approval digest does not match the request digest') unless approval['digest'] == envelope['digest']
    approval
  rescue ChangeProdStore::Missing
    refuse('no approval ref')
  end

  # The whole credentials file, checked against base CHANGE.md. One bad entry
  # refuses the run, even when another approver signed the proof.
  def pinned(credentials, config)
    refuse('pinned credentials are missing') unless credentials.is_a?(Hash)
    refuse("pinned credentials are not schema_version #{CREDENTIALS_SCHEMA}; #{REGENERATE}") unless credentials['schema_version'].eql?(CREDENTIALS_SCHEMA)
    refuse("pinned credentials keys are not #{CREDENTIALS_KEYS.join(', ')}") unless credentials.keys.sort == CREDENTIALS_KEYS
    refuse('pinned credentials need repo') unless filled?(credentials['repo'])
    entries = credentials['approvers']
    refuse('pinned credentials need a non-empty approvers list') unless entries.is_a?(Array) && !entries.empty?

    listed = listed_approvers(config)
    approvers = entries.map { |entry| pinned_approver(entry, listed) }
    refuse_repeated('approver id', approvers.map(&:id))
    refuse_repeated('machine id', approvers.flat_map(&:machine_ids))
    Pinned.new(repo: credentials['repo'], approvers: approvers, unpinned: listed.map(&:id) - approvers.map(&:id))
  end

  # change_policy.approvers from base CHANGE.md; legacy approval_pins reads as
  # one approver with id `default`. Both set, or a malformed list, refuses.
  def listed_approvers(config)
    listed = ChangePolicy.new(config.is_a?(Hash) ? config['change_policy'] : nil, nil).approvers
    refuse('base CHANGE.md lists no approver (change_policy.approvers or approval_pins)') if listed.empty?
    listed
  rescue ChangePolicy::InvalidApprovers => e
    refuse("base CHANGE.md approvers are invalid: #{e.message}")
  end

  def pinned_approver(entry, listed)
    refuse("each pinned approver needs exactly #{ENTRY_KEYS.join(', ')}") unless entry.is_a?(Hash) && entry.keys.sort == ENTRY_KEYS
    ids = entry['machine_ids']
    keys = entry['credentials']
    ok = %w[id rp_id receipt_public_key].all? { |key| filled?(entry[key]) } &&
         ids.is_a?(Array) && !ids.empty? && ids.all? { |id| filled?(id) } &&
         keys.is_a?(Hash) && !keys.empty? && keys.values.all? { |key| filled?(key) }
    refuse("pinned approver #{entry['id'].inspect} has an empty or malformed field") unless ok
    check_listed(entry, listed)
    PinnedApprover.new(**entry.transform_keys(&:to_sym))
  end

  def check_listed(entry, listed)
    match = listed.find { |approver| approver.id == entry['id'] }
    refuse("pinned approver #{entry['id'].inspect} is not listed in base CHANGE.md") unless match
    refuse("pinned approver #{match.id} has rp_id #{entry['rp_id'].inspect}, not the listed #{match.rp_id.inspect}") unless entry['rp_id'] == match.rp_id
    fingerprint = key_fingerprint(entry['receipt_public_key'])
    refuse("pinned approver #{match.id} has an unreadable receipt_public_key") unless fingerprint
    refuse("pinned approver #{match.id} has a receipt key that does not match its listed fingerprint") unless fingerprint == match.receipt_key_fingerprint
  end

  def filled?(value) = value.is_a?(String) && !value.empty?

  def refuse_repeated(what, values)
    repeated = values.tally.select { |_, count| count > 1 }.keys
    refuse("pinned credentials repeat #{what} #{repeated.join(', ')}") unless repeated.empty?
  end

  # The one approver this machine belongs to.
  def approver_for(pinned, machine_id)
    found = pinned.approvers.find { |approver| approver.machine_ids.include?(machine_id) }
    return found if found

    missing = pinned.unpinned.empty? ? '' : "; listed approvers with no prod credentials entry: #{pinned.unpinned.join(', ')}"
    refuse("approver machine is not pinned#{missing}")
  end

  # Same value as ApprovalConsole::LocalStore.key_fingerprint, which the
  # vendored set cannot load (it would pull in the local secret store).
  def key_fingerprint(pem)
    "sha256:#{Digest::SHA256.hexdigest(OpenSSL::PKey.read(pem.to_s).public_to_der)}"
  rescue OpenSSL::PKey::PKeyError, ArgumentError
    nil
  end

  def parse_body(proof)
    refuse('approval proof is not an object') unless proof.is_a?(Hash)
    ApprovalConsole::Canonical.parse(proof['body'])
  rescue ApprovalConsole::Canonical::Invalid => e
    refuse("approval body is invalid: #{e.message}")
  end

  # change_policy.prod_guard.approval.proof: `remote` (the default, and the
  # floor) needs a console receipt, which is the only evidence the TOTP factor
  # was checked; `passkey` accepts a bare passkey assertion.
  def proof_policy(config)
    value = config.dig('change_policy', 'prod_guard', 'approval', 'proof') if config.is_a?(Hash)
    value = 'remote' if value.nil?
    refuse("policy approval proof must be remote or passkey, not #{value.inspect}") unless %w[remote passkey].include?(value)
    value
  end

  def verifier(approver)
    ApprovalConsole::Verifier.new(rp_id: approver.rp_id, credentials: approver.credentials, receipt_public_key: approver.receipt_public_key)
  end

  def check_proof(proof, envelope, body, repo, approver)
    expected = ChangeProdEnvelope.approval_context(envelope, repo: repo, machine_id: body['machine_id'])
    result = verifier(approver).verify(proof, expected: expected)
    refuse("approval proof refused: #{result.reason}") unless result.ok?

    result
  end

  # The signed body's own lifetime, not the console's online expiry: refused
  # once past expires_at, longer than the policy ttl, or dated in the future.
  def check_lifetime(body, config, now)
    created = ApprovalConsole::Canonical.parse_time(body['created_at'])
    expires = ApprovalConsole::Canonical.parse_time(body['expires_at'])
    ttl = ttl_minutes(config) * 60
    refuse('approval has expired') if now >= expires
    refuse("approval lifetime exceeds the #{ttl / 60} minute policy ttl") if expires - created > ttl
    refuse('approval is dated in the future') if created - now > CLOCK_SKEW
  end

  def ttl_minutes(config)
    raw = config.dig('change_policy', 'prod_guard', 'approval', 'ttl_minutes') if config.is_a?(Hash)
    ttl = raw.nil? ? DEFAULT_TTL_MINUTES : raw
    refuse("policy ttl_minutes must be an integer from 1 to #{MAX_TTL_MINUTES}") unless ttl.is_a?(Integer) && ttl.between?(1, MAX_TTL_MINUTES)
    ttl
  end

  # The workflow runs only from the default branch, and the job checkout must be
  # exactly the approved version, reachable from the base branch.
  def provenance(root:, envelope:, github_ref:, default_branch:, base_ref: "origin/#{default_branch}")
    refuse("dispatch ref #{github_ref.inspect} is not refs/heads/#{default_branch}") unless github_ref == "refs/heads/#{default_branch}"
    head = git(root, 'rev-parse', 'HEAD').strip
    refuse("checkout #{head[0, 12]} is not the approved version #{envelope['version'][0, 12]}") unless head == envelope['version']
    _out, status = Open3.capture2e('git', '-C', root, 'merge-base', '--is-ancestor', envelope['version'], base_ref)
    refuse("version #{envelope['version'][0, 12]} is not reachable from #{base_ref}") unless status.success?
    true
  rescue Refuse => e
    Result.new(ok: false, reason: e.message)
  end

  def git(root, *args)
    out, status = Open3.capture2e('git', '-C', root, *args)
    refuse("git #{args.first} failed") unless status.success?
    out
  end

  # Single use: a conditional put in the console's table, made before any
  # credential is requested. A put that finds the key taken means the approval
  # was already consumed; a missing table or role fails closed. The run id and
  # attempt are recorded so credentials can be bound to exactly this attempt.
  def claim(claim_store:, envelope:, approver:, run_id:, attempt:, now: Time.now)
    refuse('a claim needs the approver the gate verified') if approver.to_s.empty?
    refuse('GITHUB_RUN_ID and GITHUB_RUN_ATTEMPT are required to claim') if run_id.to_s.empty? || attempt.to_s.empty?
    claim_store.put(ChangeProdClaim.item(request_id: envelope['request_id'], digest: envelope['digest'], approver: approver, run_id: run_id, attempt: attempt, now: now))
    Result.new(ok: true, envelope: envelope, approver: approver)
  rescue ChangeProdClaim::Exists => e
    Result.new(ok: false, reason: "approval already consumed: #{e.message}")
  rescue ChangeProdClaim::Unavailable, Refuse => e
    Result.new(ok: false, reason: e.message)
  end

  # Gate to the credential step, read-only. The claim job exports the identity
  # it claimed with; only that run attempt, for that digest, may proceed. A
  # rerun of any job carries a higher attempt, so it needs a fresh approval.
  # This does not re-read the table: the claim stops honest replays only.
  def issue(envelope:, run_id:, attempt:, claimed:)
    same = [ run_id, attempt ].none? { |value| value.to_s.empty? } &&
           claimed.values_at(:run_id, :attempt, :digest).none? { |value| value.to_s.empty? } &&
           claimed[:run_id] == run_id.to_s && claimed[:attempt] == attempt.to_s && claimed[:digest] == envelope['digest']
    refuse('this run attempt did not claim this approval; a rerun needs a fresh approval') unless same
    Result.new(ok: true, envelope: envelope)
  rescue Refuse => e
    Result.new(ok: false, reason: e.message)
  end

  # CLI used by the generated workflow. Exit 0 only when every check passed.
  def run(argv, env: ENV, stdout: $stdout, stderr: $stderr, now: Time.now, claim_store: nil)
    verb = argv.shift
    opts = parse(argv)
    case verb
    when 'verify' then cli_verify(opts, env, stdout, stderr, now)
    when 'claim' then cli_claim(opts, env, stdout, stderr, now, claim_store)
    when 'recheck' then cli_recheck(opts, env, stdout, stderr, now)
    when 'run' then refuse_run(stderr)
    else usage(stderr)
    end
  rescue OptionParser::ParseError, ChangeProdEnvelope::Invalid, ChangeProdStore::Error, ChangeProdClaim::Unavailable, SystemCallError, JSON::ParserError => e
    stderr.puts "[cf-prod] refused: #{e.message}"
    1
  end

  def parse(argv)
    opts = { repo: '.', remote: 'origin', allowed: [], default_branch: 'main' }
    OptionParser.new do |o|
      o.on('--request-id ID') { |v| opts[:request_id] = v }
      o.on('--repo PATH') { |v| opts[:repo] = v }
      o.on('--config PATH') { |v| opts[:config] = v }
      o.on('--credentials PATH') { |v| opts[:credentials] = v }
      o.on('--allow-environments LIST') { |v| opts[:allowed] = v.split(',') }
      o.on('--default-branch NAME') { |v| opts[:default_branch] = v }
      o.on('--version-root PATH') { |v| opts[:version_root] = v }
      o.on('--remote NAME') { |v| opts[:remote] = v }
      o.on('--claimed-run-id ID') { |v| opts[:claimed_run_id] = v }
      o.on('--claimed-attempt N') { |v| opts[:claimed_attempt] = v }
      o.on('--claimed-digest DIGEST') { |v| opts[:claimed_digest] = v }
    end.parse!(argv)
    opts
  end

  def verified(opts, env, now)
    store = ChangeProdStore.new(opts[:repo], remote: opts[:remote])
    store.fetch
    config = ChangeProdEnvelope.load_config(opts.fetch(:config))
    credentials = JSON.parse(File.read(opts.fetch(:credentials)))
    result = verify(store: store, request_id: opts.fetch(:request_id), config: config, credentials: credentials, allowed: opts[:allowed], now: now)
    opts[:loaded_config] = config
    return [ store, result ] unless result.ok? && opts[:version_root]

    prov = provenance(root: opts[:version_root], envelope: result.envelope, github_ref: env['GITHUB_REF'].to_s, default_branch: opts[:default_branch])
    [ store, prov == true ? result : prov ]
  rescue KeyError => e
    raise OptionParser::MissingArgument, e.message
  end

  def cli_verify(opts, env, stdout, stderr, now)
    _store, result = verified(opts, env, now)
    return fail_with(stderr, result) unless result.ok?

    pairs = { 'environment' => result.envelope['environment'], 'version' => result.envelope['version'], 'approver' => result.approver }
    pairs['autopilot_id'] = result.autopilot_id if result.autopilot_id
    export(env, stdout, pairs)
    stdout.puts "[cf-prod] verified #{result.envelope['digest'][0, 19]} (proof level #{result.level}, approver #{result.approver})"
    0
  end

  def cli_claim(opts, env, stdout, stderr, now, claim_store)
    _store, result = verified(opts, env, now)
    return fail_with(stderr, result) unless result.ok?

    settings = ChangeProdClaim.settings(opts[:loaded_config])
    claim_store ||= ChangeProdClaim::DynamoStore.new(table: settings[:table], region: settings[:region])
    claim = claim(claim_store: claim_store, envelope: result.envelope, approver: result.approver, run_id: env['GITHUB_RUN_ID'], attempt: env['GITHUB_RUN_ATTEMPT'], now: now)
    return fail_with(stderr, claim) unless claim.ok?

    export(env, stdout, 'claim_run_id' => env['GITHUB_RUN_ID'], 'claim_attempt' => env['GITHUB_RUN_ATTEMPT'], 'claim_digest' => result.envelope['digest'],
                        'approver' => result.approver)
    stdout.puts "[cf-prod] claimed (approver #{result.approver})"
    0
  end

  def export(env, stdout, pairs)
    lines = pairs.map { |key, value| "#{key}=#{value}" }
    env['GITHUB_OUTPUT'] ? File.open(env['GITHUB_OUTPUT'], 'a') { |file| file.puts(lines) } : stdout.puts(lines)
  end

  # Run in the credential job, just before it assumes a role: the approval may
  # have expired while the job waited, and a job rerun must not reuse the claim.
  # Verifies again and checks this is the claiming attempt.
  def cli_recheck(opts, env, stdout, stderr, now)
    _store, result = verified(opts, env, now)
    return fail_with(stderr, result) unless result.ok?

    claimed = { run_id: opts[:claimed_run_id], attempt: opts[:claimed_attempt], digest: opts[:claimed_digest] }
    issued = issue(envelope: result.envelope, run_id: env['GITHUB_RUN_ID'], attempt: env['GITHUB_RUN_ATTEMPT'], claimed: claimed)
    return fail_with(stderr, issued) unless issued.ok?

    stdout.puts "[cf-prod] approval still valid for this attempt (approver #{result.approver})"
    0
  end

  def refuse_run(stderr)
    stderr.puts '[cf-prod] refused: no op executor ships in this release; the runner verifies and claims only'
    1
  end

  def fail_with(stderr, result)
    stderr.puts "[cf-prod] refused: #{result.reason}"
    1
  end

  def usage(stderr)
    stderr.puts 'usage: change_prod_gate.rb verify|claim|recheck|run --request-id ID --repo PATH --config PATH --credentials PATH --allow-environments LIST'
    2
  end
end

exit(ChangeProdGate.run(ARGV)) if __FILE__ == $PROGRAM_NAME
