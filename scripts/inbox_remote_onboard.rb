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
module InboxRemoteOnboard
  INTAKE_TTL = '4h'
  SECRET_BYTES = 48
  PREFIX = %r{\A[A-Za-z0-9][A-Za-z0-9/_+=.@-]{0,100}\z}
  FUNCTION = /\A[A-Za-z0-9_-]{1,64}\z/
  REGION = /\A[a-z]{2}(-[a-z]+)+-\d\z/
  PROFILE = /\A[A-Za-z0-9_.-]{1,64}\z/

  USAGE = 'usage: inbox_remote_onboard.rb onboard --party P --prefix PREFIX --function NAME --profile SSO_PROFILE ' \
          '--endpoint https://... --notify <party>/<project>.<ROLE> [--party-profile SSO_PROFILE] [--inbox-profile NAME] [--region R]'

  module_function

  def queue_dir(home = Dir.home) = File.join(home, '.claude', 'cf', 'manual', 'queue')

  def minted_path(party) = File.join(InboxRemote::Config.dir, ".inbox-onboard-#{party}")

  def script_path(party, home = Dir.home) = File.join(queue_dir(home), "inbox-onboard-#{party}.sh")

  # Returns the handoff as a hash; raises ArgumentError on a bad option.
  def onboard(party:, prefix:, function:, profile:, endpoint:, notify:, party_profile: nil, inbox_profile: nil,
              region: 'us-east-1', home: Dir.home)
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

    CfSecretStore.ensure_dir(InboxRemote::Config::SLUG)
    CfSecretStore.atomic_write(minted_path(party), SecureRandom.urlsafe_base64(SECRET_BYTES))
    FileUtils.mkdir_p(queue_dir(home))
    path = script_path(party, home)
    File.write(path, script(party: party, prefix: prefix, function: function, profile: profile, region: region))
    File.chmod(0o700, path)
    secret_id = "#{prefix}/agent-inbox/secret/#{party}"
    { 'party' => party, 'secret_id' => secret_id, 'queued_script' => path, 'intake_ttl' => INTAKE_TTL,
      'inbox_profile' => inbox_profile,
      'steps' => steps(party: party, path: path, secret_id: secret_id, profile: profile, party_profile: party_profile,
                       region: region, endpoint: endpoint, notify: notify, inbox_profile: inbox_profile) }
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
      "#{notify} --profile #{inbox_profile} --subject 'blocked on human: <step number>' (works once the secret is stored, before any roster setup)."
    ].each_with_index.map { |step, i| "#{i + 1}. #{step}" }
  end

  def run(argv, out: $stdout, err: $stderr)
    verb = argv.first
    opts = {}
    OptionParser.new do |o|
      %w[party prefix function profile party-profile inbox-profile endpoint notify region].each do |k|
        o.on("--#{k} VALUE") { |v| opts[k.tr('-', '_').to_sym] = v }
      end
    end.parse!(argv.drop(1))
    unless verb == 'onboard' && %i[party prefix function profile endpoint notify].all? { |k| opts[k] }
      err.puts(USAGE)
      return 1
    end
    result = onboard(**opts)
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
