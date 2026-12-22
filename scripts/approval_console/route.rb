# frozen_string_literal: true

require_relative 'local_store'
require_relative 'recorder'
require_relative '../change_policy'

module ApprovalConsole
  # Picks which enrolled console a repo's approvals go to: the one its
  # authoritative change_policy.approvers (or legacy approval_pins) list names
  # (base or default branch, never the working tree). A repo with none, or whose policy
  # cannot be read, gets the default console. Routing only chooses where to
  # ask; every gate still checks the local pins against the authoritative
  # ones, so a wrong route fails closed rather than passing.
  module Route
    module_function

    # Raised when the listed approvers leave no single console to ask.
    class Refused < StandardError; end

    # The listed console to route to, or nil when the repo lists no approver
    # (or its policy is unreadable), which keeps the default console. A
    # malformed list refuses. Rules:
    # --approver must be listed and enrolled; no enrolled console refuses; a
    # listed default_console wins; one enrolled console is used; several with
    # no listed default refuse. Never more than one console is chosen.
    # `authority` is a resolved ChangePolicy::Authority, nil for none, or
    # :default to fetch it.
    def rp_id(root, authority: :default, approver: nil, local: LocalStore.new)
      authority = Recorder.authority_for(root) if authority == :default
      listed = authority.respond_to?(:policy) && authority.policy ? authority.policy.approvers : []
      choose(listed, approver&.to_s, local)
    rescue ChangePolicy::InvalidApprovers => e
      raise Refused, "the repo's approvers are invalid: #{e.message}"
    rescue ChangePolicy::Unreadable
      raise Refused, "--approver #{approver} given but the repo's policy cannot be read" if approver

      nil
    end

    def choose(listed, approver, local)
      if listed.empty?
        raise Refused, "--approver #{approver} given but the repo lists no approvers" if approver

        return nil
      end
      enrolled = listed.select { |a| local.console_enrolled?(a.rp_id) }
      return named(listed, enrolled, approver) if approver
      raise Refused, none_enrolled(listed) if enrolled.empty?

      default = local.named_default_console
      listed_default = enrolled.find { |a| a.rp_id == default }
      return listed_default.rp_id if listed_default
      return enrolled.first.rp_id if enrolled.size == 1

      raise Refused, "several listed consoles are enrolled here (#{enrolled.map(&:id).join(', ')}); pass --approver <id>"
    end

    def named(listed, enrolled, approver)
      found = listed.find { |a| a.id == approver }
      raise Refused, "--approver #{approver} is not listed (listed: #{listed.map(&:id).join(', ')})" unless found
      raise Refused, "--approver #{approver} (#{found.rp_id}) is not enrolled on this machine; #{enroll_hint(found.rp_id)}" unless enrolled.include?(found)

      found.rp_id
    end

    def none_enrolled(listed)
      "no listed approver console is enrolled on this machine. Listed: #{listed.map(&:rp_id).join(', ')}. #{enroll_hint(listed.first.rp_id)}"
    end

    def enroll_hint(rp_id) = "Enroll with: ruby ~/.claude/cf/bin/approval_console.rb enroll --url https://#{rp_id}/"

    # `base` bound to the repo's console, or `base` itself when it has none.
    def store(root, base: LocalStore.new, authority: :default, approver: nil)
      rp = rp_id(root, authority: authority, approver: approver, local: base)
      rp ? base.for_console(rp) : base
    end
  end
end
