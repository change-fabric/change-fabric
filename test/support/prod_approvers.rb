# frozen_string_literal: true

require "yaml"
require_relative "soft_authenticator"
require_relative "../../scripts/change_prod_gate"

# Approvers for the prod gate tests: each has its own console (rpId, passkey,
# receipt key) and machine, listed in CHANGE.md and pinned in the credentials
# file the way a consumer repo holds them.
module ProdApprovers
  Approver = Data.define(:id, :rp_id, :machine, :passkey, :signer) do
    def self.make(id, rp_id:, machine:) = new(id: id, rp_id: rp_id, machine: machine, passkey: SoftAuthenticator.new, signer: SoftReceiptSigner.new)

    def listed
      { "id" => id, "rp_id" => rp_id, "receipt_key_fingerprint" => ChangeProdGate.key_fingerprint(signer.public_pem) }
    end

    def pinned
      { "id" => id, "rp_id" => rp_id, "receipt_public_key" => signer.public_pem, "machine_ids" => [ machine ], "credentials" => passkey.pinned }
    end
  end

  def runner_config(*approvers, path: File.expand_path("../fixtures/prod/runner.yml", __dir__))
    config = YAML.safe_load_file(path)
    config["change_policy"]["approvers"] = approvers.map(&:listed)
    config
  end

  def credentials_file(repo, *entries) = { "schema_version" => 2, "repo" => repo, "approvers" => entries }
end
