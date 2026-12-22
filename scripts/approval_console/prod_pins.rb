# frozen_string_literal: true

require 'json'
require 'openssl'
require 'optparse'
require_relative 'canonical'
require_relative 'local_store'
require_relative '../change_schema'

module ApprovalConsoleCli
  # `export-prod-pins --approver <id> [--rp-id <rp_id>]`: prints one approver
  # entry for .github/cf-prod-approval-credentials.json from this machine's own
  # enrollment. Public keys and ids only. Human-only, because the entry decides
  # who can approve prod. The matching CHANGE.md fingerprint goes to stderr, so
  # stdout stays one JSON object.
  module ProdPins
    class Refused < StandardError; end

    module_function

    def run(args, ctx)
      refusal = ApprovalConsoleCli.human_only_refusal(ctx.stdin, ctx.env, ctx.parents)
      raise Refused, refusal if refusal

      opts = parse(args)
      rp_id = console(ctx.store, opts[:rp_id])
      entry = entry(ctx.store.for_console(rp_id), opts[:approver], rp_id)
      ctx.stdout.puts JSON.pretty_generate(entry)
      ctx.stderr.puts "[approval_console] CHANGE.md receipt_key_fingerprint for #{opts[:approver]}: " \
                      "#{ApprovalConsole::LocalStore.key_fingerprint(entry['receipt_public_key'])}"
      0
    rescue Refused, OptionParser::ParseError => e
      ApprovalConsoleCli.refuse(ctx.stderr, 'export-prod-pins', e.message)
    end

    def parse(args)
      opts = {}
      rest = OptionParser.new do |o|
        o.on('--approver ID') { |value| opts[:approver] = value }
        o.on('--rp-id RP_ID') { |value| opts[:rp_id] = value }
      end.parse(args)
      raise Refused, "unexpected argument #{rest.first}" unless rest.empty?
      raise Refused, '--approver must be a lowercase slug of up to 32 characters' unless opts[:approver].to_s.match?(ChangeSchema::APPROVER_ID)

      opts
    end

    # The console asked for, else the only one enrolled. Never a silent pick.
    def console(store, wanted)
      enrolled = store.consoles
      raise Refused, 'no console is enrolled on this machine' if enrolled.empty?
      raise Refused, "several consoles are enrolled here (#{enrolled.join(', ')}); pass --rp-id" if wanted.nil? && enrolled.size > 1

      rp_id = wanted || enrolled.first
      raise Refused, "#{rp_id.inspect} is not enrolled on this machine (enrolled: #{enrolled.join(', ')})" unless store.console_enrolled?(rp_id)

      rp_id
    end

    def entry(store, approver, rp_id)
      pins = store.pins
      raise Refused, "the local pins for #{rp_id} name another console" unless pins['rp_id'] == rp_id

      keys = pins['credentials']
      raise Refused, "the local pins for #{rp_id} hold no passkey" unless keys.is_a?(Hash) && !keys.empty? && keys.values.all?(String)

      { 'id' => approver, 'rp_id' => rp_id, 'receipt_public_key' => public_pem(pins['receipt_public_key'], rp_id),
        'machine_ids' => machine_ids(store, pins), 'credentials' => keys }
    end

    # This machine, plus any other the local pins already name.
    def machine_ids(store, pins)
      ids = [ store.machine_id, *Array(pins['machine_ids']) ].uniq
      raise Refused, 'a machine id is missing or malformed' unless ids.all? { |id| id.is_a?(String) && id.match?(ApprovalConsole::Canonical::UUID) }

      ids
    end

    # Re-encoded as a public key, so a private key can never be printed.
    def public_pem(pem, rp_id)
      OpenSSL::PKey.read(pem.to_s).public_to_pem
    rescue OpenSSL::PKey::PKeyError, ArgumentError
      raise Refused, "the local receipt key for #{rp_id} is unreadable"
    end
  end
end
