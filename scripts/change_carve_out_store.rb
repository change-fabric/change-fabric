#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'change_receipt_store'

# Phone-approved carve-out merges, keyed by repo, PR number and the exact head
# sha the phone showed. A new head needs a new approval. The merge guard reads
# it with `lookup` (P4); ApprovalConsole::Recorder is the only writer.
class ChangeCarveOutStore < ChangeReceiptStore
  DIR = 'carve_outs'

  def record(repo:, pr:, sha:, proof:, policy_sha:, recorded_by:, approver: nil)
    write({ repo: repo, pr: pr, sha: sha }, proof: proof, policy_sha: policy_sha, recorded_by: recorded_by, approver: approver)
  end

  def lookup(repo:, pr:, sha:) = read(repo: repo, pr: pr, sha: sha)

  # The second key shape: repo, PR number and the fingerprint of the approved
  # diff (ChangePrFacts.patch_sha256). The record still carries the approved
  # head's receipt; the guard verifies it against the head being landed.
  def record_patch(repo:, pr:, patch_sha256:, proof:, policy_sha:, recorded_by:, approver: nil)
    write({ repo: repo, pr: pr, patch_sha256: patch_sha256 }, proof: proof, policy_sha: policy_sha, recorded_by: recorded_by, approver: approver)
  end

  def lookup_patch(repo:, pr:, patch_sha256:) = read(repo: repo, pr: pr, patch_sha256: patch_sha256)
end
