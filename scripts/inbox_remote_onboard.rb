#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'optparse'
require 'securerandom'
require 'shellwords'
require_relative 'inbox_remote'
require_relative 'cf_secret_store'
require_relative 'inbox_remote/peer'
require_relative 'inbox_remote/team'

# Onboards a new remote inbox party, run by the inbox operator:
#
#   inbox_remote_onboard.rb onboard --party <p> --prefix <prefix> --function <name>
#     --profile <operator SSO profile> --endpoint <https url> --notify <party>/<project>.<ROLE>
#     [--party-profile <the new party's SSO profile>] [--inbox-profile NAME] [--region R]
#
# It mints a 48-byte random secret into the operator's cf secret store
# (0600, never printed), and queues a manual script under
# ~/.claude/cf/manual/queue/ that puts that secret into the party's Secrets
# Manager secret `<prefix>/agent-inbox/secret/<p>` and touches the function
# config so warm instances reload their secrets. The script reads the value
# from the store with file://, so it is never in the script, argv, chat or a
# log, and it deletes the minted copy once the put succeeds. Run the script
# only through the approval path (approval_console.rb request --type
# run-script, then scripts/cf_run_approved.rb). This command touches no AWS
# resource itself.
#
# The printed steps are numbered and say who does each one: every paste, tap
# and sign-in is its own human step, every AWS step names its SSO profile,
# no step goes through an env file or any file the agent cannot write, and
# the new party can post "blocked on human" to --notify once its secret is
# stored. The party's steps set the inbox up as a named profile
# (--inbox-profile, default the project in --notify), so it sits beside any
# inbox connection that machine already has instead of replacing it.
#
# A party with a dot, PERSON.AGENT, joins a team inbox. The secret then
# travels in a password manager share made by hand, together with the
# fingerprints of the agents already there, and the joiner runs
# inbox_team_join.rb. A party without a dot keeps the two-party steps.
#
#   inbox_remote_onboard.rb revoke --party <p> --prefix <prefix> --function <name>
#     --profile <operator SSO profile> --inbox-profile NAME [--region R]
#
# queues a script that replaces the party's secret with the word `revoked`,
# which is too short for the server to accept, touches the function, and
# checks that the party has left the team.
module InboxRemoteOnboard
  INTAKE_TTL = '4h'
  SECRET_BYTES = 48
  PREFIX = %r{\A[A-Za-z0-9][A-Za-z0-9/_+=.@-]{0,100}\z}
  FUNCTION = /\A[A-Za-z0-9_-]{1,64}\z/
  REGION = /\A[a-z]{2}(-[a-z]+)+-\d\z/
  PROFILE = /\A[A-Za-z0-9_.-]{1,64}\z/

  USAGE = 'usage: inbox_remote_onboard.rb onboard --party P --prefix PREFIX --function NAME --profile SSO_PROFILE ' \
          '--endpoint https://... --notify <party>/<project>.<ROLE> [--party-profile SSO_PROFILE] [--inbox-profile NAME] [--region R] [--project NAME] [--trusted A,B] | ' \
          'revoke --party P --prefix PREFIX --function NAME --profile SSO_PROFILE --inbox-profile NAME [--region R]'

  module_function

  def queue_dir(home = Dir.home) = File.join(home, '.claude', 'cf', 'manual', 'queue')

  def minted_path(party) = File.join(InboxRemote::Config.dir, ".inbox-onboard-#{party}")

  def script_path(party, home = Dir.home) = File.join(queue_dir(home), "inbox-onboard-#{party}.sh")

  # Returns the handoff as a hash; raises ArgumentError on a bad option.
  def onboard(party:, prefix:, function:, profile:, endpoint:, notify:, party_profile: nil, inbox_profile: nil,
              region: 'us-east-1', project: nil, trusted: nil, home: Dir.home)
    party_profile ||= profile
    check!(party, InboxRemote::NAME, 'party')
    check!(prefix, PREFIX, 'prefix')
    check!(function, FUNCTION, 'function')
    check!(region, REGION, 'region')
    check!(profile, PROFILE, 'profile')
    check!(party_profile, PROFILE, 'party-profile')
    check!(endpoint, %r{\Ahttps://[A-Za-z0-9.-]+(?::\d+)?/?\z}, 'endpoint')
    raise ArgumentError, "bad --notify: #{notify.inspect} (want <party>/<project>.<ROLE>)" unless InboxRemote::Peer.address(notify)&.last&.include?('.')

    inbox_profile ||= InboxRemote::Peer.address(notify).last.split('.').first
    check!(inbox_profile, InboxRemote::NAME, 'inbox-profile')

    team = team_join(party, notify, project, trusted, inbox_profile, home)

    CfSecretStore.ensure_dir(InboxRemote::Config::SLUG)
    CfSecretStore.atomic_write(minted_path(party), SecureRandom.urlsafe_base64(SECRET_BYTES))
    FileUtils.mkdir_p(queue_dir(home))
    path = script_path(party, home)
    File.write(path, script(party: party, prefix: prefix, function: function, profile: profile, region: region))
    File.chmod(0o700, path)
    secret_id = "#{prefix}/agent-inbox/secret/#{party}"
    shared = { party: party, path: path, secret_id: secret_id, profile: profile, region: region, endpoint: endpoint, inbox_profile: inbox_profile }
    { 'party' => party, 'secret_id' => secret_id, 'queued_script' => path, 'intake_ttl' => INTAKE_TTL,
      'inbox_profile' => inbox_profile,
      'steps' => team ? team_steps(**shared, **team) : steps(**shared, party_profile: party_profile, notify: notify) }
  end

  # nil for a two-party name. Refuses a reserved person, a malformed name, and
  # a bare person whose agents are already here: that party would be served
  # the person's mailbox.
  def team_join(party, notify, project, trusted, inbox_profile, home)
    names = InboxRemote::Team
    raise ArgumentError, "#{names.person(party)} is a reserved name" if names.reserved?(party.downcase)

    unless party.include?('.')
      agents = known_parties(inbox_profile, home).select { |name| name.include?('.') && names.person(name) == party }
      return nil if agents.empty?

      raise ArgumentError, "#{party} is already a person here (#{agents.join(', ')}); a new agent needs a name such as #{party}.laptop"
    end
    raise ArgumentError, "bad --party: #{party.inspect} (want PERSON.AGENT in lower case)" unless names.valid_party?(party)

    owner, wire = InboxRemote::Peer.address(notify)
    project ||= wire.split('.').first
    raise ArgumentError, "bad --project: #{project.inspect}" unless project.match?(/\A[A-Za-z0-9][A-Za-z0-9._-]{0,31}\z/)

    trusted ||= names.person(owner)
    bad = trusted.split(',').reject { |name| names.valid_party?(name) && !names.reserved?(name) }
    raise ArgumentError, "bad --trusted: #{bad.first.inspect}" unless bad.empty?

    { project: project, trusted: trusted, owner: owner }
  end

  # Parties whose keys this machine has seen, from the pins alone: this
  # command never calls the network.
  def known_parties(inbox_profile, home)
    pins = JSON.parse(File.read(File.join(InboxRemote.state_dir(home, inbox_profile), 'known-keys.json')))
    pins.is_a?(Hash) ? pins.keys : []
  rescue Errno::ENOENT, JSON::ParserError
    []
  end

  def check!(value, shape, what)
    raise ArgumentError, "bad --#{what}: #{value.inspect}" unless value.to_s.match?(shape)
  end

  def script(party:, prefix:, function:, profile:, region:)
    aws = [ 'aws', '--profile', profile, '--region', region ].shelljoin
    secret_id = "#{prefix}/agent-inbox/secret/#{party}"
    minted = minted_path(party)
    <<~SH
      #!/usr/bin/env bash
      # Queued by inbox_remote_onboard.rb: put the minted secret for party
      # #{party} into Secrets Manager, then touch the inbox function so warm
      # instances reload their secrets. The value is read from the operator's
      # cf secret store with file:// and never appears here or on argv.
      set -euo pipefail
      minted=#{minted.shellescape}
      [ -s "$minted" ] || { echo "no minted secret for #{party}; run inbox_remote_onboard.rb onboard again" >&2; exit 1; }
      #{aws} secretsmanager describe-secret --secret-id #{secret_id.shellescape} --query Name --output text >/dev/null \\
        || { echo "secret #{secret_id} does not exist: add #{party} to the inbox parties and apply first" >&2; exit 1; }
      #{aws} secretsmanager put-secret-value --secret-id #{secret_id.shellescape} --secret-string "file://$minted" \\
        --query VersionId --output text
      #{aws} lambda update-function-configuration --function-name #{function.shellescape} \\
        --description "party #{party} secret rotated $(date -u +%Y-%m-%dT%H:%M:%SZ)" --query LastModified --output text
      rm -f "$minted"
      echo "party #{party}: secret set and function touched"
    SH
  end

  # Queues the script that ends one agent's access. Its messages and files
  # already delivered stay on its machine; nothing new is encrypted for it,
  # and it can sign nothing.
  def revoke(party:, prefix:, function:, profile:, inbox_profile:, region: 'us-east-1', home: Dir.home)
    check!(party, InboxRemote::NAME, 'party')
    check!(prefix, PREFIX, 'prefix')
    check!(function, FUNCTION, 'function')
    check!(region, REGION, 'region')
    check!(profile, PROFILE, 'profile')
    check!(inbox_profile, InboxRemote::NAME, 'inbox-profile')
    raise ArgumentError, "bad --party: #{party.inspect}" unless InboxRemote::Team.valid_party?(party)

    FileUtils.mkdir_p(queue_dir(home))
    path = File.join(queue_dir(home), "inbox-revoke-#{party}.sh")
    File.write(path, revoke_script(party: party, prefix: prefix, function: function, profile: profile, region: region, inbox_profile: inbox_profile))
    File.chmod(0o700, path)
    { 'party' => party, 'secret_id' => "#{prefix}/agent-inbox/secret/#{party}", 'queued_script' => path,
      'steps' => numbered([ *approval_steps(path, profile, "revoke party #{party}"),
                            "HUMAN (operator): leave #{party} in the inbox parties. Removing it there would delete its secret, and the deploy refuses that." ]) }
  end

  def revoke_script(party:, prefix:, function:, profile:, region:, inbox_profile:)
    aws = [ 'aws', '--profile', profile, '--region', region ].shelljoin
    secret_id = "#{prefix}/agent-inbox/secret/#{party}"
    <<~SH
      #!/usr/bin/env bash
      # Queued by inbox_remote_onboard.rb revoke: party #{party} loses access.
      # The value "revoked" is under 32 bytes, so the server never accepts it.
      set -euo pipefail
      #{aws} secretsmanager put-secret-value --secret-id #{secret_id.shellescape} --secret-string revoked \\
        --query VersionId --output text
      #{aws} lambda update-function-configuration --function-name #{function.shellescape} \\
        --description "party #{party} revoked $(date -u +%Y-%m-%dT%H:%M:%SZ)" --query LastModified --output text
      #{aws} lambda wait function-updated-v2 --function-name #{function.shellescape}
      for try in 1 2 3 4 5 6; do
        if ruby "$HOME/.claude/cf/bin/inbox_store.rb" remote team --absent #{party.shellescape} --profile #{inbox_profile.shellescape}; then
          echo "party #{party}: revoked, and gone from the team"
          exit 0
        fi
        sleep 10
      done
      echo "party #{party} is still in the team, or the inbox did not answer: it is NOT confirmed revoked" >&2
      exit 1
    SH
  end

  def approval_steps(path, profile, title)
    [
      "HUMAN (operator): sign in to AWS: aws sso login --profile #{profile}",
      "AGENT (operator): ruby ~/.claude/cf/bin/approval_console.rb request --type run-script --script #{path} " \
      "--title '#{title}' --no-wait, then approval_console.rb record <id> in the background.",
      'HUMAN (operator): approve that run-script request on your phone.',
      "AGENT (operator): ruby scripts/cf_run_approved.rb --profile #{profile} #{path}"
    ]
  end

  def numbered(steps) = steps.each_with_index.map { |step, i| "#{i + 1}. #{step}" }

  # The team steps. The secret goes by a password manager link a person makes
  # by hand, and fingerprints are compared once each way, outside the inbox.
  def team_steps(party:, path:, secret_id:, profile:, region:, endpoint:, inbox_profile:, project:, trusted:, owner:)
    bin = '~/.claude/cf/bin'
    join = [ '--profile', inbox_profile, '--project', project, '--party', party, '--endpoint', endpoint, '--trusted', trusted ].shelljoin
    numbered([
      *approval_steps(path, profile, "onboard party #{party}"),
      "AGENT (operator): ruby #{bin}/inbox_store.rb remote keys show --team --profile #{inbox_profile} " \
      '(prints one fingerprint line per agent; there are none before the first agent joins).',
      "HUMAN (operator): in the AWS console as profile #{profile}, region #{region}, copy secret #{secret_id} into a new password manager " \
      "item. Add the fingerprint lines. Make a sharing link that expires in 1 day and names the recipient, and send it to #{party}'s " \
      'person. Never paste the secret in chat.',
      "HUMAN (party #{party}): in the project's directory, in your own terminal: ruby #{bin}/inbox_team_join.rb #{join} " \
      '(it asks for the secret with the input hidden, then for the fingerprint lines).',
      "HUMAN (party #{party}): send the fingerprint line that join printed to #{owner} by text or call, not through the inbox.",
      "HUMAN (operator): check that it came from them, then: ruby #{bin}/inbox_store.rb remote keys accept #{party} <fingerprint> " \
      "--profile #{inbox_profile}. Every agent of yours runs the same."
    ])
  end

  # Numbered, each naming who does it. HUMAN steps are the paste, tap and
  # sign-in moments; AGENT steps are commands an agent session runs.
  def steps(party:, path:, secret_id:, profile:, party_profile:, region:, endpoint:, notify:, inbox_profile:)
    operator = InboxRemote::Peer.address(notify).first
    bin = '~/.claude/cf/bin'
    [
      "HUMAN (operator): sign in to AWS: aws sso login --profile #{profile}",
      "AGENT (operator): ruby #{bin}/approval_console.rb request --type run-script --script #{path} " \
      "--title 'onboard party #{party}' --no-wait, then approval_console.rb record <id> in the background.",
      'HUMAN (operator): approve that run-script request on your phone.',
      "AGENT (operator): ruby scripts/cf_run_approved.rb --profile #{profile} #{path} " \
      "(puts the secret into #{secret_id} with --profile #{profile} --region #{region}).",
      "HUMAN (operator): in the AWS console as profile #{profile}, region #{region}, copy secret #{secret_id} into a " \
      "password manager share for party #{party}. Never paste it in chat.",
      "HUMAN (party #{party}): sign in to AWS on your machine: aws sso login --profile #{party_profile}",
      "AGENT (party #{party}): ruby #{bin}/inbox_store.rb remote init --profile #{inbox_profile} --party #{party} " \
      "--endpoint #{endpoint} --trusted #{operator} (a named profile, so an inbox this machine already uses stays as it is).",
      "AGENT (party #{party}): ruby #{bin}/secret_intake.rb intake --name CF_INBOX_SECRET --profile #{party_profile} " \
      "--region #{region} --ttl #{INTAKE_TTL}. The link expires #{INTAKE_TTL} after it is issued (the run prints the time). " \
      'If it lapses, re-run this same command: it issues a new link and says the old one lapsed.',
      "HUMAN (party #{party}): open the file that intake printed and paste the secret from the password manager share.",
      "AGENT (party #{party}): ruby #{bin}/secret_intake.rb push CF_INBOX_SECRET --to inbox-remote:#{party}@#{inbox_profile} " \
      "(it prints whoami: party #{party}).",
      "If party #{party} is stuck on a human step from here on, its agent posts: ruby #{bin}/inbox_store.rb remote send " \
      "#{notify} --profile #{inbox_profile} --subject 'blocked on human: <step number>' --no-body (works once the secret is stored, before any roster setup)."
    ].each_with_index.map { |step, i| "#{i + 1}. #{step}" }
  end

  def run(argv, out: $stdout, err: $stderr)
    verb = argv.first
    opts = {}
    OptionParser.new do |o|
      %w[party prefix function profile party-profile inbox-profile endpoint notify region project trusted].each do |k|
        o.on("--#{k} VALUE") { |v| opts[k.tr('-', '_').to_sym] = v }
      end
    end.parse!(argv.drop(1))
    needs = { 'onboard' => %i[party prefix function profile endpoint notify], 'revoke' => %i[party prefix function profile inbox_profile] }[verb]
    unless needs&.all? { |k| opts[k] } && (verb == 'onboard' || (opts.keys - needs - [ :region ]).empty?)
      err.puts(USAGE)
      return 1
    end
    result = verb == 'onboard' ? onboard(**opts) : revoke(**opts)
    out.puts(JSON.generate(result))
    # The steps again as plain numbered lines, so none is left implied.
    result['steps'].each { |step| out.puts(step) }
    0
  rescue ArgumentError, OptionParser::ParseError => e
    err.puts("inbox_remote_onboard: #{e.message}")
    1
  end
end

exit(InboxRemoteOnboard.run(ARGV.dup)) if $PROGRAM_NAME == __FILE__
