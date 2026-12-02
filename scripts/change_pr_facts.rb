#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'open3'
require 'tmpdir'
require 'uri'
require_relative 'cf_state'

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
  HOST = /\A[A-Za-z0-9][A-Za-z0-9.-]*(:\d+)?\z/
  SEGMENT = /\A(?!\.+\z)[A-Za-z0-9_.-]+\z/
  # The guard's own budget for the whole local computation. A PreToolUse hook
  # that times out does not block, so the guard must deny before the host would
  # give up: every git call is killed at the deadline and the change is refused.
  DEADLINE = 45
  # Variables the child git keeps, besides the fixed GIT_* set below: the PATH
  # to find git, and the TLS and proxy settings a fetch needs. Everything else,
  # GIT_DIR, GIT_OBJECT_DIRECTORY, GIT_ALTERNATE_OBJECT_DIRECTORIES, GIT_CONFIG*
  # and the rest of the caller's environment, is dropped.
  PASSTHROUGH_ENV = %w[PATH LANG LC_ALL TMPDIR SSL_CERT_FILE SSL_CERT_DIR HTTPS_PROXY https_proxy ALL_PROXY all_proxy NO_PROXY no_proxy].freeze
  # `-c` options on every git call: no hooks, no credential helpers, and a
  # fetch that gives up on a stalled connection instead of waiting on it.
  GIT_OPTIONS = %w[-c core.hooksPath=/dev/null -c credential.helper= -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=20].freeze

  # What `local_change` found: `files` is the sorted, unique list with both names
  # of a rename; `entries` is git's own count of changed files with renames
  # detected, the number the API's changedFiles is compared with.
  Change = Struct.new(:files, :entries)

  # The files the exact commit `head_sha` changes against its merge base with
  # the PR's base branch, computed in a scratch bare repository the guard owns
  # (created under the cf state directory and removed afterwards), never in the
  # agent's checkout and never through its git configuration. The head is
  # fetched by sha and `refs/heads/<base_branch>` by name from the canonical URL
  # built from the PR URL (`remote_url` replaces it only in tests). The fetched
  # base tip must equal the API's ref for that branch, the fetched head must be
  # exactly `head_sha`, and the locally computed merge base must be an ancestor
  # of the base tip. Any failure, including the deadline, raises Unreadable.
  # `git` is the runner, `(dir, *args, auth:, timeout:) -> [stdout, ok]`.
  def local_change(url:, head_sha:, base_branch:, gh: method(:gh), remote_url: nil, git: method(:run_git), deadline: DEADLINE, state_dir: nil)
    raise Unreadable, "#{head_sha.inspect} is not a full commit sha" unless FULL_SHA.match?(head_sha.to_s)

    fetch_url, host, owner, name = canonical_remote(url, remote_url)
    clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    left = lambda do
      remaining = deadline - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - clock)
      raise Unreadable, "the change could not be computed within #{deadline}s" unless remaining.positive?

      remaining
    end
    with_scratch_repo(state_dir, git, left) do |dir|
      base = base_branch.to_s
      ok = !base.empty? && !base.start_with?('-') && git.call(dir, 'check-ref-format', "refs/heads/#{base}", timeout: left.call).last
      raise Unreadable, "#{base.inspect} is not a usable base branch name" unless ok

      auth = remote_url ? nil : fetch_auth(host, gh)
      only_https = remote_url ? [] : %w[-c protocol.allow=never -c protocol.https.allow=always]
      checked(git, dir, *only_https, 'fetch', '--quiet', '--no-tags', '--', fetch_url, "+refs/heads/#{base}:refs/cf/base", head_sha,
              auth: auth, timeout: left.call, what: "fetch of #{base} and #{head_sha} from #{host}/#{owner}/#{name}")
      tip = checked(git, dir, 'rev-parse', '--verify', 'refs/cf/base^{commit}', timeout: left.call)
      api_tip = api_base_tip(gh, host, owner, name, base, left)
      raise Unreadable, "the fetched #{base} tip #{tip} is not the API's #{api_tip}" unless api_tip == tip

      compare(git, dir, head_sha, tip, left)
    end
  end

  def compare(git, dir, head_sha, tip, left)
    fetched = checked(git, dir, 'rev-parse', '--verify', "#{head_sha}^{commit}", timeout: left.call)
    raise Unreadable, "#{head_sha} is not the commit fetched" unless fetched == head_sha

    merge_base = checked(git, dir, 'merge-base', tip, head_sha, timeout: left.call)
    raise Unreadable, "the merge base #{merge_base} is not an ancestor of the base tip" unless git.call(dir, 'merge-base', '--is-ancestor', merge_base, tip, timeout: left.call).last

    diff = %w[diff --name-only --no-ext-diff --ignore-submodules=none -z]
    names = checked(git, dir, *diff, '--no-renames', merge_base, head_sha, '--', strip: false, timeout: left.call)
    files = names.split("\0").reject(&:empty?).uniq.sort
    raise Unreadable, "#{head_sha} changes #{files.size} files; at most #{MAX_FILES} can be signed" if files.size > MAX_FILES

    entries = checked(git, dir, *diff, merge_base, head_sha, '--', strip: false, timeout: left.call).split("\0").reject(&:empty?).size
    Change.new(files, entries)
  end

  # [fetch url, host, owner, name]: https://<host>/<owner>/<repo> from the PR URL
  # alone, never a configured remote. `remote_url` is the test seam.
  def canonical_remote(url, remote_url)
    host, owner, name, = require_pr_url(url)
    raise Unreadable, "#{url} names an unusable repository" unless HOST.match?(host) && SEGMENT.match?(owner) && SEGMENT.match?(name)

    [ remote_url || "https://#{host}/#{owner}/#{name}", host, owner, name ]
  end

  def with_scratch_repo(state_dir, git, left)
    root = state_dir || File.join(CfState.root, 'merge-guard')
    FileUtils.mkdir_p(root, mode: 0o700)
    dir = Dir.mktmpdir('scratch-', root)
    checked(git, dir, 'init', '--quiet', '--bare', '--template=', timeout: left.call)
    yield dir
  rescue SystemCallError => e
    raise Unreadable, "the scratch repository could not be prepared (#{e.message})"
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  # The `-c http.<url>.extraheader` the fetch authenticates with, passed through
  # the environment (GIT_CONFIG_COUNT) so the token is never in argv or a log;
  # nil when gh has no token, which still reads a public repository.
  def fetch_auth(host, gh)
    token = gh.call('auth', 'token', '--hostname', host.sub(/:\d+\z/, '')).strip
    return nil if token.empty?

    { "http.https://#{host}/.extraheader" => "Authorization: Basic #{[ "x-access-token:#{token}" ].pack('m0')}" }
  rescue Unreadable
    nil
  end

  def api_base_tip(gh, host, owner, name, base, left)
    left.call
    segments = base.split('/').map { |part| URI.encode_www_form_component(part).gsub('+', '%20') }
    args = host == 'github.com' ? [] : [ '--hostname', host.sub(/:\d+\z/, '') ]
    gh.call('api', *args, "repos/#{owner}/#{name}/git/ref/heads/#{segments.join('/')}", '--jq', '.object.sha').strip
  end

  def checked(git, dir, *args, strip: true, what: "git #{args.first}", **opts)
    out, ok = git.call(dir, *args, **opts)
    raise Unreadable, "#{what} failed" unless ok

    strip ? out.strip : out
  end

  # One git call with a clean environment: only PATH and the TLS and proxy
  # variables are inherited, replace refs, system and global config are off,
  # HOME is the scratch directory's, and nothing can prompt. `auth` (a
  # {config key => value} map) is added through GIT_CONFIG_COUNT. Killed at
  # `timeout` seconds.
  def run_git(dir, *args, auth: nil, timeout: DEADLINE)
    env = ENV.to_h.slice(*PASSTHROUGH_ENV).merge(
      'HOME' => dir.to_s, 'GIT_CONFIG_NOSYSTEM' => '1', 'GIT_CONFIG_GLOBAL' => '/dev/null', 'GIT_NO_REPLACE_OBJECTS' => '1',
      'GIT_TERMINAL_PROMPT' => '0', 'GIT_OPTIONAL_LOCKS' => '0'
    )
    (auth || {}).each_with_index do |(key, value), index|
      env["GIT_CONFIG_KEY_#{index}"] = key
      env["GIT_CONFIG_VALUE_#{index}"] = value
    end
    env['GIT_CONFIG_COUNT'] = (auth || {}).size.to_s if auth
    capture(env, [ 'git', *GIT_OPTIONS, '-C', dir.to_s, *args ], timeout)
  rescue SystemCallError => e
    raise Unreadable, "git is unavailable (#{e.message})"
  end

  def capture(env, argv, timeout)
    Open3.popen3(env, *argv, unsetenv_others: true) do |stdin, stdout, stderr, thread|
      stdin.close
      out = Thread.new { stdout.read }
      err = Thread.new { stderr.read }
      unless thread.join(timeout)
        Process.kill('KILL', thread.pid)
        thread.join
        [ out, err ].each(&:join)
        raise Unreadable, "git #{argv[GIT_OPTIONS.size + 3]} did not finish within #{timeout.round}s"
      end
      err.join
      [ out.value, thread.value.success? ]
    end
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
