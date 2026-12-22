#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'json'
require 'fileutils'
require 'open3'
require 'tmpdir'
require 'uri'
require_relative 'cf_state'
require_relative 'change_frontmatter'
require_relative 'merge_command'

# Shared plumbing for the two content-diff merge hooks (change_stale_remind.rb,
# change_post_merge_check.rb): resolving the repo root, the PR a `gh pr merge`
# command targets, and fetching a branch before diffing against it.
module ChangePrFacts
  # Raised when the PR facts cannot be read completely; callers fail closed.
  class Unreadable < StandardError; end
  # Raised when the merge check's time budget is spent; never swallowed.
  class TimedOut < Unreadable; end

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
  # The merge guard's one overall budget for everything it does over the network
  # (pr views, the token, the API, the fetches, the base policy read). A
  # PreToolUse hook that times out does not block, so the guard must deny before
  # the host would give up: every subprocess is killed at the deadline and the
  # merge is refused.
  DEADLINE = 45
  # Seconds to wait for an output reader after the child's group is killed.
  READER_GRACE = 1

  # A monotonic countdown shared by every step of one guard run.
  class Budget
    def initialize(seconds = DEADLINE)
      @seconds = seconds
      @until = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    end

    # Seconds still available; raises Unreadable once there are none.
    def left
      remaining = @until - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise TimedOut, "the merge check did not finish within #{@seconds}s" unless remaining.positive?

      remaining
    end
  end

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
  Change = Struct.new(:files, :entries, :patch_sha256)

  # The files the exact commit `head_sha` changes against its merge base with
  # the PR's base branch, computed in a scratch bare repository the guard owns
  # (created under the cf state directory and removed afterwards), never in the
  # agent's checkout and never through its git configuration. The head is
  # fetched by sha and `refs/heads/<base_branch>` by name from the canonical URL
  # built from the PR URL (`remote_url` replaces it only in tests). The fetched
  # base tip must equal the API's ref for that branch, the fetched head must be
  # exactly `head_sha`, and the locally computed merge base must be an ancestor
  # of the base tip. Any failure, including the budget, raises Unreadable.
  # `git` is the runner, `(dir, *args, auth:, timeout:) -> [stdout, ok]`.
  #
  # With `patch: true` the change also carries `patch_sha256`, the fingerprint
  # of the diff (see `patch_sha256`), computed in the same scratch repository
  # from the same head and base, so it can never describe another head.
  def local_change(head_sha:, patch: false, **opts)
    Session.open(head_sha: head_sha, **opts) { |session| session.change(patch: patch) }
  end

  # The patch fingerprint of a `local_change(..., patch: true)` result: the
  # SHA-256 hex of the exact diff bytes of the merge base against the head, each
  # file's paths, modes and (through --full-index) before and after blob ids
  # included, or nil when there is none: an empty or binary diff, a submodule,
  # or a hunk whose pre-image or post-image block fits more than one place in
  # its file. nil always means "no fingerprint": the exact-head rule applies.
  def patch_sha256(change) = change.patch_sha256

  PATCH_DIFF = %w[-c core.quotepath=true -c diff.algorithm=myers diff --no-ext-diff --no-textconv --no-color --no-renames --full-index -U3].freeze
  HUNK_HEADER = /\A@@ -\d+(?:,\d+)? \+\d+(?:,\d+)? @@/
  GITLINK_MODE = '160000'
  # A larger diff has no fingerprint: walking it is Ruby work no subprocess
  # timeout bounds, and it runs before any approval is known.
  MAX_PATCH_BYTES = 4 * 1024 * 1024

  # The fingerprint rule, in the scratch repository holding both commits.
  def fingerprint(git, dir, base, head_sha, left, net)
    diff = checked(git, dir, *net[:only_https], *PATCH_DIFF, base, head_sha, '--', strip: false, timeout: left.call, auth: net[:auth]).b
    return nil if diff.empty? || diff.bytesize > MAX_PATCH_BYTES || diff.match?(/^(Binary files |GIT binary patch)/n)

    raw = checked(git, dir, *net[:only_https], 'diff', '--raw', '-z', '--no-ext-diff', '--no-renames', '--full-index', base, head_sha, '--', strip: false, timeout: left.call, auth: net[:auth]).b
    entries = raw_entries(raw)
    chunks = diff.split(/^diff --git /n).reject(&:empty?)
    return nil unless entries && chunks.size == entries.size
    return nil if entries.any? { |entry| entry[:modes].include?(GITLINK_MODE) }

    ok = chunks.zip(entries).all? { |chunk, entry| hunks_unique?(git, dir, chunk, entry, base, head_sha, left, net) }
    ok ? Digest::SHA256.hexdigest(diff) : nil
  end

  # [{ path:, status:, modes: }] in diff order from `git diff --raw -z`; nil
  # when the output is not the expected shape.
  def raw_entries(raw)
    tokens = raw.split("\0")
    entries = []
    until tokens.empty?
      meta = tokens.shift.to_s.split(' ')
      path = tokens.shift
      return nil unless meta.size == 5 && meta.first.start_with?(':') && path && !path.empty?

      entries << { path: path, status: meta.last[0], modes: [ meta[0][1..], meta[1] ] }
    end
    entries
  end

  # True when every hunk's pre-image block and post-image block occur exactly
  # once, as consecutive lines, in the file's pre-image and post-image. A new
  # file has no pre-image and a deleted file no post-image: that side is skipped.
  def hunks_unique?(git, dir, chunk, entry, base, head_sha, left, net)
    blocks = hunk_blocks(chunk)
    return true if blocks.empty?

    path = entry[:path].dup.force_encoding(Encoding::UTF_8)
    sides = { pre: entry[:status] == 'A' ? nil : base, post: entry[:status] == 'D' ? nil : head_sha }
    files = sides.transform_values do |commit|
      commit && checked(git, dir, *net[:only_https], 'show', "#{commit}:#{path}", strip: false, timeout: left.call, auth: net[:auth]).b.each_line.to_a
    end
    blocks.all? do |block|
      block.all? { |side, lines| files[side].nil? || lines.empty? || occurrences(files[side], lines, left) == 1 }
    end
  end

  # One { pre: [lines], post: [lines] } per hunk, each line with its newline
  # (none when git marks "No newline at end of file").
  def hunk_blocks(chunk)
    blocks = []
    current = nil
    touched = []
    chunk.each_line("\n") do |raw|
      line = raw.chomp("\n")
      if HUNK_HEADER.match?(line)
        current = { pre: [], post: [] }
        blocks << current
      elsif current && line.start_with?('\\')
        touched.each { |lines| lines[-1] = lines[-1].chomp("\n") }
      elsif current
        touched = { ' ' => %i[pre post], '-' => %i[pre], '+' => %i[post] }.fetch(line[0], []).map { |side| current[side] }
        touched.each { |lines| lines << "#{line[1..]}\n".b }
      end
    end
    blocks
  end

  # How many places `block` occurs in `file` as consecutive lines (stops at two).
  # The shared deadline is checked as the scan goes: this is Ruby work no
  # subprocess timeout bounds.
  def occurrences(file, block, left)
    count = 0
    (0..(file.size - block.size)).each do |start|
      left.call if (start % 1024).zero?
      next unless file[start] == block.first && file[start, block.size] == block

      count += 1
      break if count > 1
    end
    count
  end


  # One scratch repository and one fetch for everything the guard reads about a
  # PR: `change_md` (CHANGE.md at the tip of the base branch, nil when it has
  # none) and `change` (the changed files) share them, and both draw on the one
  # budget. The fetch is blobless (`--filter=blob:none`): the merge base and the
  # name-only diff need commits and trees only, and the rare blob (CHANGE.md, a
  # rename's content) is fetched on demand through the promisor remote git
  # records for the URL, so later git calls carry the same https-only and auth
  # settings. A server without filter support ignores the filter and sends
  # everything: slower, never wrong.
  class Session
    def self.open(**args)
      session = new(**args)
      yield session
    ensure
      session&.close
    end

    def initialize(url:, base_branch:, head_sha: nil, gh: ChangePrFacts.method(:gh), remote_url: nil, git: ChangePrFacts.method(:run_git), budget: Budget.new, state_dir: nil)
      raise Unreadable, "#{head_sha.inspect} is not a full commit sha" if head_sha && !FULL_SHA.match?(head_sha.to_s)

      @url = url
      @base = base_branch.to_s
      @head_sha = head_sha
      @gh = gh
      @remote_url = remote_url
      @git = git
      @budget = budget
      @state_dir = state_dir
    end

    def change(patch: false)
      raise Unreadable, 'no head was fetched' unless @head_sha

      prepare
      ChangePrFacts.compare(@git, @dir, @head_sha, @tip, @budget.method(:left), @net, patch: patch)
    end

    def change_md
      prepare
      change_md_at(@tip)
    end

    # True when `path` differs between a merge base and the base tip: the base
    # changed it after the PR branched, so what a merge produces is neither
    # side's file and cannot be judged from the head alone.
    def base_moved?(path)
      raise Unreadable, 'no head was fetched' unless @head_sha

      prepare
      bases = ChangePrFacts.checked(@git, @dir, 'merge-base', '--all', @tip, @head_sha, timeout: @budget.left).split("\n")
      raise Unreadable, 'the PR has no merge base' if bases.empty?

      tip = tree_entry(@tip, path)
      bases.any? { |base| tree_entry(base, path) != tip }
    end

    # CHANGE.md as the PR head carries it, or nil. Never a policy source: the
    # guard only checks that it would still be readable once merged.
    def head_change_md
      raise Unreadable, 'no head was fetched' unless @head_sha

      prepare
      change_md_at(@head_sha)
    end

    # [base tip entry, head entry] for `path`: each its "mode type sha" from
    # the commit's tree (trees are fetched, so no blob is), or nil where the
    # path is absent. Unreadable raises.
    def tree_entries(path)
      raise Unreadable, 'no head was fetched' unless @head_sha

      prepare
      [ @tip, @head_sha ].map { |rev| tree_entry(rev, path) }
    end

    def close
      FileUtils.rm_rf(@dir) if @dir
    end

    private

    def tree_entry(rev, path)
      listed = ChangePrFacts.checked(@git, @dir, 'ls-tree', '-z', rev, '--', path, strip: false, timeout: @budget.left)
      entry = listed.split("\0").find { |line| line.end_with?("\t#{path}") }
      entry&.split("\t", 2)&.first
    end

    # The size is read before the content, so an oversized file is neither
    # shown nor parsed; a size that cannot be read raises too.
    def change_md_at(rev)
      listed = ChangePrFacts.checked(@git, @dir, 'ls-tree', '--name-only', rev, '--', 'CHANGE.md', timeout: @budget.left)
      return nil if listed.empty?

      size = ChangePrFacts.checked(@git, @dir, *@net[:only_https], 'cat-file', '-s', "#{rev}:CHANGE.md", timeout: @budget.left, auth: @net[:auth])
      raise Unreadable, 'the size of CHANGE.md could not be read' unless size.match?(/\A\d+\z/)
      raise Unreadable, "CHANGE.md is #{size} bytes, over the #{ChangeFrontmatter::MAX_BYTES} byte limit" if size.to_i > ChangeFrontmatter::MAX_BYTES

      ChangePrFacts.checked(@git, @dir, *@net[:only_https], 'show', "#{rev}:CHANGE.md", strip: false, timeout: @budget.left, auth: @net[:auth])
    end

    # Once: a failure is remembered, so a second read never fetches again.
    def prepare
      raise @failure if @failure
      return if @tip

      fetch_base
    rescue Unreadable => e
      @failure = e
      raise
    rescue SystemCallError => e
      @failure = Unreadable.new("the scratch repository could not be prepared (#{e.message})")
      raise @failure
    end

    def fetch_base
      fetch_url, host, owner, name = ChangePrFacts.canonical_remote(@url, @remote_url)
      @dir = ChangePrFacts.create_scratch_repo(@state_dir, @git, @budget)
      ok = !@base.empty? && !@base.start_with?('-') && @git.call(@dir, 'check-ref-format', "refs/heads/#{@base}", timeout: @budget.left).last
      raise Unreadable, "#{@base.inspect} is not a usable base branch name" unless ok

      @net = { only_https: @remote_url ? [] : %w[-c protocol.allow=never -c protocol.https.allow=always],
               auth: @remote_url ? nil : ChangePrFacts.fetch_auth(host, @gh, @budget) }
      ChangePrFacts.checked(@git, @dir, *@net[:only_https], 'fetch', '--quiet', '--no-tags', '--filter=blob:none', '--', fetch_url, "+refs/heads/#{@base}:refs/cf/base", *@head_sha,
                            auth: @net[:auth], timeout: @budget.left, what: "fetch of #{@base} from #{host}/#{owner}/#{name}")
      tip = ChangePrFacts.checked(@git, @dir, 'rev-parse', '--verify', 'refs/cf/base^{commit}', timeout: @budget.left)
      api_tip = ChangePrFacts.api_base_tip(@gh, host, owner, name, @base, @budget)
      raise Unreadable, "the fetched #{@base} tip #{tip} is not the API's #{api_tip}" unless api_tip == tip

      @tip = tip
    end
  end

  # `net` carries the https-only options and the auth of the fetch: a diff or a
  # show may fetch a missing blob on demand and must do it the same way.
  def compare(git, dir, head_sha, tip, left, net, patch: false)
    fetched = checked(git, dir, 'rev-parse', '--verify', "#{head_sha}^{commit}", timeout: left.call)
    raise Unreadable, "#{head_sha} is not the commit fetched" unless fetched == head_sha

    merge_base = checked(git, dir, 'merge-base', tip, head_sha, timeout: left.call)
    raise Unreadable, "the merge base #{merge_base} is not an ancestor of the base tip" unless git.call(dir, 'merge-base', '--is-ancestor', merge_base, tip, timeout: left.call).last

    diff = [ *net[:only_https], *%w[diff --name-only --no-ext-diff --ignore-submodules=none -z] ]
    names = checked(git, dir, *diff, '--no-renames', merge_base, head_sha, '--', strip: false, timeout: left.call, auth: net[:auth])
    files = names.split("\0").reject(&:empty?).uniq.sort
    raise Unreadable, "#{head_sha} changes #{files.size} files; at most #{MAX_FILES} can be signed" if files.size > MAX_FILES

    entries = checked(git, dir, *diff, merge_base, head_sha, '--', strip: false, timeout: left.call, auth: net[:auth]).split("\0").reject(&:empty?).size
    Change.new(files, entries, patch ? fingerprint(git, dir, merge_base, head_sha, left, net) : nil)
  end

  # [fetch url, host, owner, name]: https://<host>/<owner>/<repo> from the PR URL
  # alone, never a configured remote. `remote_url` is the test seam.
  def canonical_remote(url, remote_url)
    host, owner, name, = require_pr_url(url)
    raise Unreadable, "#{url} names an unusable repository" unless HOST.match?(host) && SEGMENT.match?(owner) && SEGMENT.match?(name)

    [ remote_url || "https://#{host}/#{owner}/#{name}", host, owner, name ]
  end

  # A fresh 0700 directory under the cf state directory, owned by this user and
  # checked before use, holding an empty bare repository. The caller removes it.
  def create_scratch_repo(state_dir, git, budget)
    root = state_dir || File.join(CfState.root, 'merge-guard')
    FileUtils.mkdir_p(root, mode: 0o700)
    verify_private_dir(root, 0o022)
    dir = Dir.mktmpdir('scratch-', root)
    verify_private_dir(dir, 0o077)
    checked(git, dir, 'init', '--quiet', '--bare', '--template=', timeout: budget.left)
    dir
  rescue StandardError
    FileUtils.rm_rf(dir) if dir
    raise
  end

  # A real directory (not a symlink) owned by this user whose mode has none of
  # the `forbidden` bits.
  def verify_private_dir(path, forbidden)
    stat = File.lstat(path)
    return if stat.directory? && stat.uid == Process.euid && (stat.mode & forbidden).zero?

    raise Unreadable, "#{path} is not a private directory owned by this user"
  end

  # The `-c http.<url>.extraheader` the fetch authenticates with, passed through
  # the environment (GIT_CONFIG_COUNT) so the token is never in argv or a log;
  # nil when gh has no token, which still reads a public repository.
  def fetch_auth(host, gh, budget)
    budget.left
    token = gh.call('auth', 'token', '--hostname', host.sub(/:\d+\z/, '')).strip
    return nil if token.empty?

    { "http.https://#{host}/.extraheader" => "Authorization: Basic #{[ "x-access-token:#{token}" ].pack('m0')}" }
  rescue TimedOut
    raise
  rescue Unreadable
    nil
  end

  def api_base_tip(gh, host, owner, name, base, budget)
    budget.left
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
    out, _err, ok = capture(env, [ 'git', *GIT_OPTIONS, '-C', dir.to_s, *args ], timeout)
    [ out, ok ]
  rescue SystemCallError => e
    raise Unreadable, "git is unavailable (#{e.message})"
  end

  # Runs argv and returns [stdout, stderr, success]; kills it and raises
  # Unreadable after `timeout` seconds. `clean` drops the whole inherited
  # environment in favour of `env`.
  def capture(env, argv, timeout, clean: true, chdir: nil)
    options = { pgroup: true }
    options[:unsetenv_others] = true if clean
    options[:chdir] = chdir if chdir
    Open3.popen3(env, *argv, **options) do |stdin, stdout, stderr, thread|
      stdin.close
      out = Thread.new { stdout.read }
      err = Thread.new { stderr.read }
      unless thread.join(timeout)
        kill_group(thread.pid)
        thread.join
        [ out, err ].each { |reader| reader.join(READER_GRACE) || reader.kill }
        raise TimedOut, "#{File.basename(argv.first)} did not finish within the merge check's time budget"
      end
      [ out.value, err.value, thread.value.success? ]
    end
  end

  # The block's value, computed in a forked child that is killed with its whole
  # process group when `budget` runs out: unlike a Ruby timeout this also stops
  # a C parser. Raises Unreadable then, or when the child ends with no value.
  # The value must marshal; anything the block changes in memory is lost.
  def within(budget)
    reader, writer = IO.pipe(binmode: true)
    pid = fork do
      Process.setpgid(0, 0)
      reader.close
      writer.write(Marshal.dump(yield))
      writer.close
    ensure
      exit!(0)
    end
    writer.close
    value = Thread.new { reader.read }
    raise TimedOut, 'the check did not finish within its time budget' unless value.join(budget.left)
    raise Unreadable, 'the check ended without an answer' if value.value.empty?

    Marshal.load(value.value)
  ensure
    if pid
      kill_group(pid)
      Process.wait(pid)
    end
    value&.join(READER_GRACE)
    [ reader, writer ].compact.each(&:close)
  end

  # Kills the child's whole process group (it was started with pgroup: true), so
  # a grandchild such as git-remote-https cannot keep the output pipes open.
  def kill_group(pid)
    Process.kill('KILL', -pid)
  rescue SystemCallError
    begin
      Process.kill('KILL', pid)
    rescue SystemCallError
      nil
    end
  end

  def require_pr_url(url) = parse_url(url) || raise(Unreadable, "#{url} is not a pull request URL")

  def gh(*args, timeout: nil)
    out, err, ok = timeout ? capture(ENV.to_h, [ 'gh', *args ], timeout, clean: false) : Open3.capture3('gh', *args).then { |o, e, st| [ o, e, st.success? ] }
    raise Unreadable, "gh #{args.first(2).join(' ')} failed: #{err.strip[0, 200]}" unless ok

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
    parsed = MergeCommand.parse(command)
    ref = parsed.invocation && MergeCommand.positional(parsed.args)
    fields = %w[baseRefName headRefOid]
    fields.unshift('state') if state
    args = [ 'gh', 'pr', 'view' ]
    args << ref if ref
    args += [ '-R', parsed.repo ] if parsed.repo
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

  # The PR a merge command selects (a number, URL or branch), or nil.
  def merge_ref(command)
    invocation = MergeCommand.parse(command).invocation
    invocation && MergeCommand.positional(invocation.args)
  end
end
