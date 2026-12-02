#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'open3'
require 'securerandom'

# Shared plumbing for the two content-diff merge hooks (change_stale_remind.rb,
# change_post_merge_check.rb): resolving the repo root, the PR a `gh pr merge`
# command targets, and fetching a branch before diffing against it.
module ChangePrFacts
  # Raised when the PR facts cannot be read completely; callers fail closed.
  class Unreadable < StandardError; end

  # The approval console signs at most this many files (Canonical::MAX_FILES).
  MAX_FILES = 3000
  PR_URL = %r{\Ahttps://([^/\s]+)/([^/\s]+)/([^/\s]+)/pull/(\d+)/?\z}

  module_function

  # [host, owner, name, number] from a pull request URL, else nil.
  def parse_url(url) = PR_URL.match(url.to_s)&.captures

  # The console's repo identity for a PR URL's repository: repo:host/owner/name.
  def repo_id(url)
    host, owner, name, = require_pr_url(url)
    "repo:#{host}/#{owner}/#{name}"
  end

  # { sha:, base:, title: } from `gh pr view <url>`. The head sha is what the
  # approval binds; never the working tree's HEAD.
  def head(url, runner: method(:gh))
    out = runner.call('pr', 'view', url, '--json', 'headRefOid,baseRefName,title')
    data = JSON.parse(out)
    sha, base, title = data.values_at('headRefOid', 'baseRefName', 'title')
    raise Unreadable, "gh returned no head for #{url}" if [ sha, base, title ].any? { |v| v.to_s.strip.empty? }

    { sha: sha, base: base, title: title }
  rescue JSON::ParserError => e
    raise Unreadable, "gh pr view returned unreadable JSON (#{e.message})"
  end

  FULL_SHA = /\A(\h{40}|\h{64})\z/
  GIT_ENV = { 'GIT_TERMINAL_PROMPT' => '0' }.freeze

  # The sorted, unique file names the exact commit `head_sha` changes against
  # its merge base with the PR's base branch, computed in the local checkout:
  # nothing about the head, base or file list is taken from the PR API except
  # the base branch's name. Fetches `refs/heads/<base_branch>` and `head_sha`
  # from `remote` (the PR's own repository), requires the fetched head to be
  # exactly `head_sha`, computes the merge base locally and requires it to be an
  # ancestor of the fetched base tip. `--no-renames` lists both names of a
  # rename. Any failure raises Unreadable, so a caller fails closed. `git` is
  # the runner, `(root, *args) -> [stdout, ok]`.
  def local_change(root, head_sha:, base_branch:, remote:, git: method(:run_git))
    raise Unreadable, "#{head_sha.inspect} is not a full commit sha" unless FULL_SHA.match?(head_sha.to_s)

    base = base_branch.to_s
    ok = !base.empty? && !base.start_with?('-') && git.call(root, 'check-ref-format', "refs/heads/#{base}").last
    raise Unreadable, "#{base.inspect} is not a usable base branch name" unless ok

    tip = fetch_base_and_head(root, remote, base, head_sha, git)
    raise Unreadable, "#{head_sha} is not the commit fetched from #{remote}" unless checked(git, root, 'rev-parse', '--verify', "#{head_sha}^{commit}") == head_sha

    merge_base = checked(git, root, 'merge-base', tip, head_sha)
    raise Unreadable, "the merge base #{merge_base} is not an ancestor of the base tip" unless git.call(root, 'merge-base', '--is-ancestor', merge_base, tip).last

    names = checked(git, root, 'diff', '--name-only', '--no-renames', '--no-ext-diff', '--ignore-submodules=none', '-z', merge_base, head_sha, '--', strip: false)
    files = names.split("\0").reject(&:empty?).uniq.sort
    raise Unreadable, "#{head_sha} changes #{files.size} files; at most #{MAX_FILES} can be signed" if files.size > MAX_FILES

    files
  end

  # Fetches the base branch into a private ref (removed again) and the head by
  # sha, and returns the base tip the fetch brought.
  def fetch_base_and_head(root, remote, base, head_sha, git)
    ref = "refs/cf/merge-guard/#{Process.pid}-#{SecureRandom.hex(6)}"
    checked(git, root, 'fetch', '--quiet', '--no-tags', '--', remote.to_s, "+refs/heads/#{base}:#{ref}", head_sha, what: "fetch of #{base} and #{head_sha} from #{remote}")
    checked(git, root, 'rev-parse', '--verify', "#{ref}^{commit}")
  ensure
    git.call(root, 'update-ref', '-d', ref) if ref
  end

  def checked(git, root, *args, strip: true, what: "git #{args.first}")
    out, ok = git.call(root, *args)
    raise Unreadable, "#{what} failed" unless ok

    strip ? out.strip : out
  end

  def run_git(root, *args)
    out, _err, status = Open3.capture3(GIT_ENV, 'git', '-C', root.to_s, *args)
    [ out, status.success? ]
  rescue SystemCallError => e
    raise Unreadable, "git is unavailable (#{e.message})"
  end

  def require_pr_url(url) = parse_url(url) || raise(Unreadable, "#{url} is not a pull request URL")

  def gh(*args)
    out, err, status = Open3.capture3('gh', *args)
    raise Unreadable, "gh #{args.first(2).join(' ')} failed: #{err.strip[0, 200]}" unless status.success?

    out
  rescue SystemCallError => e
    raise Unreadable, "gh is unavailable (#{e.message})"
  end

  def repo_root
    out, status = Open3.capture2e('git', 'rev-parse', '--show-toplevel')
    status.success? ? out.strip : nil
  rescue StandardError
    nil
  end

  def fetch(root, branch)
    Open3.capture2e('git', '-C', root, 'fetch', '--quiet', 'origin', branch)
  rescue StandardError
    nil
  end

  # [base_branch, head_sha] for the PR the command targets, or nil. Pass
  # `state: 'MERGED'` to require the PR be in that state, which
  # change_post_merge_check.rb uses to make sure a merge actually went
  # through before treating trunk as something that should already reflect
  # the head.
  def resolve(command, state: nil)
    ref = merge_ref(command)
    fields = %w[baseRefName headRefOid]
    fields.unshift('state') if state
    args = [ 'gh', 'pr', 'view' ]
    args << ref if ref
    args += [ '--json', fields.join(','), '-q', fields.map { |f| ".#{f}" }.join(' + "\t" + ') ]
    out, status = Open3.capture2e(*args)
    return nil unless status.success?

    values = out.strip.split("\t", fields.size)
    return nil if state && values.shift != state

    base, sha = values
    base && sha ? [ base, sha ] : nil
  rescue StandardError
    nil
  end

  # `gh pr merge` flags whose next token is a value, never the PR selector.
  VALUE_FLAGS = %w[--match-head-commit --body -b --body-file -F --subject -t --author-email -A].freeze

  def merge_ref(command)
    tokens = command.to_s.split
    idx = tokens.index('merge')
    return nil unless idx

    previous = nil
    tokens[(idx + 1)..].each do |token|
      return token unless token.start_with?('-') || VALUE_FLAGS.include?(previous)

      previous = token
    end
    nil
  end
end
