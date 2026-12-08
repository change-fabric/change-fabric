#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'optparse'
require 'securerandom'
require 'shellwords'
require_relative 'inbox_remote'
require_relative 'cf_secret_store'

# Onboards a new remote inbox party, run by the inbox operator:
#
#   inbox_remote_onboard.rb onboard --party <p> --prefix <prefix> --function <name>
#                                   [--profile P] [--region R]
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
module InboxRemoteOnboard
  SECRET_BYTES = 48
  PREFIX = %r{\A[A-Za-z0-9][A-Za-z0-9/_+=.@-]{0,100}\z}
  FUNCTION = /\A[A-Za-z0-9_-]{1,64}\z/
  REGION = /\A[a-z]{2}(-[a-z]+)+-\d\z/
  PROFILE = /\A[A-Za-z0-9_.-]{1,64}\z/

  module_function

  def queue_dir(home = Dir.home) = File.join(home, '.claude', 'cf', 'manual', 'queue')

  def minted_path(party) = File.join(InboxRemote::Config.dir, ".inbox-onboard-#{party}")

  def script_path(party, home = Dir.home) = File.join(queue_dir(home), "inbox-onboard-#{party}.sh")

  # Returns the handoff as a hash; raises ArgumentError on a bad option.
  def onboard(party:, prefix:, function:, profile: nil, region: 'us-east-1', home: Dir.home)
    check!(party, InboxRemote::NAME, 'party')
    check!(prefix, PREFIX, 'prefix')
    check!(function, FUNCTION, 'function')
    check!(region, REGION, 'region')
    check!(profile, PROFILE, 'profile') if profile

    CfSecretStore.ensure_dir(InboxRemote::Config::SLUG)
    CfSecretStore.atomic_write(minted_path(party), SecureRandom.urlsafe_base64(SECRET_BYTES))
    FileUtils.mkdir_p(queue_dir(home))
    path = script_path(party, home)
    File.write(path, script(party: party, prefix: prefix, function: function, profile: profile, region: region))
    File.chmod(0o700, path)
    { 'party' => party, 'secret_id' => "#{prefix}/agent-inbox/secret/#{party}", 'queued_script' => path,
      'steps' => steps(party, path) }
  end

  def check!(value, shape, what)
    raise ArgumentError, "bad --#{what}: #{value.inspect}" unless value.to_s.match?(shape)
  end

  def script(party:, prefix:, function:, profile:, region:)
    aws = [ 'aws', *([ '--profile', profile ] if profile), '--region', region ].shelljoin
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

  def steps(party, path)
    [
      "1. Run #{path} through the approval path: approval_console.rb request --type run-script, then scripts/cf_run_approved.rb.",
      "2. Give party #{party} the secret from Secrets Manager over a private channel (a password manager share), never chat.",
      "3. On the new party's machine: secret_intake.rb intake --name CF_INBOX_SECRET, then " \
      "secret_intake.rb push CF_INBOX_SECRET --to inbox-remote:#{party}.",
      "4. There: inbox_store.rb remote init --party #{party} --endpoint <https url>, then inbox_store.rb remote whoami."
    ]
  end

  def run(argv, out: $stdout, err: $stderr)
    verb = argv.first
    opts = {}
    OptionParser.new do |o|
      %w[party prefix function profile region].each { |k| o.on("--#{k} VALUE") { |v| opts[k.to_sym] = v } }
    end.parse!(argv.drop(1))
    unless verb == 'onboard' && opts[:party] && opts[:prefix] && opts[:function]
      err.puts('usage: inbox_remote_onboard.rb onboard --party P --prefix PREFIX --function NAME [--profile P] [--region R]')
      return 1
    end
    out.puts(JSON.generate(onboard(**opts)))
    0
  rescue ArgumentError, OptionParser::ParseError => e
    err.puts("inbox_remote_onboard: #{e.message}")
    1
  end
end

exit(InboxRemoteOnboard.run(ARGV.dup)) if $PROGRAM_NAME == __FILE__
