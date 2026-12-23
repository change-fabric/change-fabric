#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'fileutils'
require_relative 'inbox_paths'

# Owns roster.json: the human-edited, sole source of truth for a project's
# role set. There is no hardcoded ROLES constant anywhere in this toolkit;
# every role-taking or actor-taking verb loads its vocabulary from here and
# refuses cleanly when the roster is missing or a role is unknown.
#
# Shape written by `init`, hand-editable afterwards:
#   { "roles": ["PLAN","BUILD","QA"],
#     "sessions": {"PLAN":"plan-session","BUILD":"","QA":""},
#     "humans": ["operator"],
#     "chain": "PLAN -> BUILD -> QA" }
#
# A legacy corpus shipped a two-key shape, {"roles": {ROLE: name}, "chain":
# "..."}. When roster["roles"] is a Hash rather than an Array, its keys are
# the roles and the hash itself is the sessions map.
module InboxRoster
  def self.path(root) = File.join(root, 'roster.json')

  # Fail-soft: any read or parse trouble, or a missing file, yields {} so no
  # caller ever crashes on a bad roster.json. Everything downstream treats an
  # empty hash the same as "no roster".
  def self.load(root)
    data = JSON.parse(File.read(path(root)))
    return {} unless data.is_a?(Hash)

    migrate(data)
  rescue StandardError
    {}
  end

  # Legacy Hash-shaped roles: {"roles": {"PLAN" => "plan-session", ...}}.
  # Its keys become the role list, and the hash itself becomes the sessions
  # map, so a legacy roster.json keeps working with no manual migration.
  def self.migrate(data)
    return data unless data['roles'].is_a?(Hash)

    legacy = data['roles']
    data.merge('roles' => legacy.keys.map(&:to_s), 'sessions' => data['sessions'] || legacy)
  end

  # A role or human name must be a single, plain path component: no
  # separators, no leading dot (so it can never be "." or ".."), and no other
  # filesystem-meaningful character. Every role becomes a directory name and
  # every actor becomes part of an item filename, so this is what keeps
  # inbox_dir/status_path from escaping the configured root.
  #
  # roster.json is explicitly hand-editable, and a legacy roster is adopted
  # verbatim, so validating only `init --roles` would leave the persisted
  # source of truth unguarded. Filtering here means no caller can ever see,
  # and therefore accept, an unsafe name.
  def self.safe_name?(value)
    value.to_s.match?(/\A[A-Za-z0-9_-]+\z/)
  end

  def self.roles(root) = Array(load(root)['roles']).map(&:to_s).select { |role| safe_name?(role) }

  def self.humans(root) = Array(load(root)['humans']).map(&:to_s).select { |human| safe_name?(human) }

  def self.actors(root) = roles(root) + %w[all] + humans(root)

  # Remote parties whose requests are treated like a teammate's, chosen at
  # `remote init --trusted` (or hand-edited); every other party's content is
  # data. A name is kept only when it matches the remote name rule.
  PARTY_NAME = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/

  def self.trusted_parties(root) = Array(load(root)['trusted_parties']).map(&:to_s).select { |p| p.match?(PARTY_NAME) }

  # Whether `trusted` covers a party. A name without a dot is a person, so it
  # also covers that person's agents (`alice` covers `alice.mbp`); a name with
  # one covers that agent only.
  def self.covers?(trusted, party) = trusted.include?(party.to_s) || trusted.include?(party.to_s.split('.', 2).first)

  # The three fixed local roles of a team inbox agent. Local roles cannot hold
  # a dot, so roster.json `wire_roles` maps each to its mailbox name.
  TEAM_ROLES = %w[EVERYONE PERSON AGENT].freeze

  def self.wire_roles(root)
    data = load(root)['wire_roles']
    data.is_a?(Hash) ? data.select { |role, wire| safe_name?(role) && wire.to_s.match?(PARTY_NAME) } : {}
  end

  # Adds the team roles to a roster, or creates one with just them. No role,
  # session or other key already there is dropped. Refused when the roster
  # already names another project, since its other roles would move with it,
  # or uses one of the three names for something else.
  def self.set_team(root, project:, person:, agent:, profile: nil)
    data = load(root)
    taken = Array(data['roles']).map(&:to_s) & TEAM_ROLES
    raise ArgumentError, "roster.json already uses the role #{taken.first} for something else" unless taken.empty? || data['wire_roles'].is_a?(Hash)
    if remote_project(root) && remote_project(root) != project
      raise ArgumentError, "roster.json is set to the project #{remote_project(root)}; use another inbox root for #{project}"
    end

    data['roles'] = Array(data['roles']) | TEAM_ROLES
    data['sessions'] = TEAM_ROLES.to_h { |role| [ role, '' ] }.merge(sessions(root))
    data['humans'] ||= []
    data['remote_project'] = project
    data['remote_profile'] = profile if profile
    data['wire_roles'] = { 'EVERYONE' => 'ALL', 'PERSON' => person, 'AGENT' => "#{person}.#{agent}" }
    InboxPaths.write_atomically(path(root), JSON.pretty_generate(data))
    true
  end

  # The project name on the remote wire, when the roster sets one; nil lets
  # the caller derive it.
  def self.remote_project(root)
    value = load(root)['remote_project'].to_s
    value.empty? ? nil : value
  end

  # roster.json `remote_profile`: the InboxRemote::Config profile this
  # project's remote verbs use by default; nil falls through to the next rule.
  def self.remote_profile(root)
    value = load(root)['remote_profile'].to_s
    value.empty? ? nil : value
  end

  # roster.json `remote_label`: this folder's project label on a team inbox,
  # when it is not the repo's name; nil lets the caller derive it.
  def self.remote_label(root)
    value = load(root)['remote_label'].to_s.strip
    value.empty? ? nil : value
  end

  def self.set_remote_label(root, label)
    InboxPaths.write_atomically(path(root), JSON.pretty_generate(load(root).merge('remote_label' => label)))
  end

  # Case-insensitive lookup of an actor input against the actual roster.
  # Roles and "all" are conventionally upper/lowercase already; humans are
  # retained exactly as roster.json spells them (e.g. "operator"), so a
  # human match returns that stored spelling rather than whatever case the
  # caller typed. No match returns the input unchanged, so callers still see
  # the value they passed when reporting a bad_actor error.
  def self.normalize_actor(root, value)
    value = value.to_s
    actors(root).find { |actor| actor.casecmp?(value) } || value
  end

  def self.sessions(root)
    data = load(root)['sessions']
    data.is_a?(Hash) ? data : {}
  end

  def self.session_name(root, role) = sessions(root)[role] || role

  def self.no_roster?(root) = roles(root).empty?

  # Writes roster.json once. Refuses (returns false) if one already exists;
  # `init` turns that into the roster_exists error. Hand-editing afterwards
  # is the only supported change, deliberately with no --force.
  def self.write(root, roles:, humans: [], chain: nil)
    return false if File.exist?(path(root))

    sessions = roles.each_with_object({}) { |role, memo| memo[role] = '' }
    data = { 'roles' => roles, 'sessions' => sessions, 'humans' => humans,
             'chain' => chain || roles.join(' -> ') }
    pending = pending_trust(root)
    data['trusted_parties'] = pending if pending
    InboxPaths.write_atomically(path(root), JSON.pretty_generate(data))
    FileUtils.rm_f(pending_trust_path(root))
    true
  end

  # Sets trusted_parties, the one roster key `remote init --trusted` writes.
  # With no roster yet the choice is kept beside where the roster will be,
  # and write applies it when the roster is created; returns false then.
  def self.set_trusted_parties(root, parties)
    data = load(root)
    if data.empty?
      FileUtils.mkdir_p(root)
      InboxPaths.write_atomically(pending_trust_path(root), JSON.generate(parties))
      return false
    end

    data['trusted_parties'] = parties
    InboxPaths.write_atomically(path(root), JSON.pretty_generate(data))
    true
  end

  def self.pending_trust_path(root) = File.join(root, 'trusted_parties.pending.json')

  def self.pending_trust(root)
    parties = JSON.parse(File.read(pending_trust_path(root)))
    parties.is_a?(Array) ? parties.map(&:to_s).select { |p| p.match?(PARTY_NAME) } : nil
  rescue Errno::ENOENT, JSON::ParserError
    nil
  end

  # Binds a role to a cross-session SendMessage recipient name. Only called
  # when the caller has already validated the role against roles(root).
  def self.bind_session(root, role:, name:)
    data = load(root)
    return false if data.empty?

    data['sessions'] ||= {}
    data['sessions'][role] = name
    InboxPaths.write_atomically(path(root), JSON.pretty_generate(data))
    true
  end
end
