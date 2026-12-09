#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'open3'
require_relative 'render_finding_comment'
require_relative 'render_round_review'

# Reads a pull request's review history from GitHub and derives what
# cf:resolve-threads, cf:drive and cf:code-review need to decide whether
# review feedback is recurring: the unresolved threads to act on, the threads
# already deferred to a plan, the earlier threads we fixed one instance at a
# time, how many rounds each reviewer has run, and whether the authenticated
# GitHub user (viewer.login) already ran a code-review round on this PR.
#
# GitHub is the source of truth for rounds, never a local ledger: session
# state dies with the session, and cf:drive calls resolve-threads several
# times in one run, so a locally kept count would overcount. A round is a
# distinct reviewed head commit, which is exactly what GitHub records.
#
# ThreadHistory.new(data).to_h is pure over the parsed GraphQL `data` hash;
# ThreadHistory::CLI does the one `gh api graphql` call.
class ThreadHistory
  ROUND_THRESHOLD = 2
  # After this many review submissions by reviewers other than the PR author
  # the review is frozen: only a verified P0 anywhere, or a finding on a line
  # this PR's diff changed, still blocks (cf:resolve-threads, cf:drive).
  FREEZE_ROUNDS = 3
  FIXED = /\AFixed in ([0-9a-f]{7,40})\b/
  DEFERRED = /\ADeferred to plan ([a-z0-9][a-z0-9-]*)\./
  FINDING_HEADER = /\A\*\*(#{RenderFindingComment::BADGES.values.join('|')}) P[123] - /
  FINDING_TITLE = /#{FINDING_HEADER}(.+?)\*\*\s*\z/
  CONSOLIDATED_HEADER = /\A#{Regexp.escape(RenderRoundReview::HEADER_PREFIX)}/
  TITLE_CAP = 120
  IMAGE_LINK = /!\[[^\]]*\]\([^)]*\)/
  SUB_TAG = %r{</?sub>}

  # Both top-level connections page by cursor. A connection already
  # exhausted is left out of later pages by its @include flag, so a long
  # thread list never refetches the reviews it already has.
  QUERY = <<~GRAPHQL
    query($owner: String!, $name: String!, $number: Int!,
          $reviewsAfter: String, $threadsAfter: String,
          $withReviews: Boolean = true, $withThreads: Boolean = true) {
      viewer { login }
      repository(owner: $owner, name: $name) {
        pullRequest(number: $number) {
          number
          author { login }
          headRefOid
          reviews(first: 100, after: $reviewsAfter) @include(if: $withReviews) {
            pageInfo { hasNextPage endCursor }
            nodes {
              id
              databaseId
              author { login }
              commit { oid }
              submittedAt
              body
              comments(first: 100) { pageInfo { hasNextPage } nodes { body path } }
            }
          }
          reviewThreads(first: 100, after: $threadsAfter) @include(if: $withThreads) {
            pageInfo { hasNextPage endCursor }
            nodes {
              id
              isResolved
              isOutdated
              path
              line
              originalLine
              comments(first: 100) {
                pageInfo { hasNextPage }
                nodes {
                  id
                  databaseId
                  author { login }
                  body
                  createdAt
                  pullRequestReview { id commit { oid } }
                }
              }
            }
          }
        }
      }
    }
  GRAPHQL

  # connection key => [cursor variable, include variable]
  CONNECTIONS = {
    'reviews' => %w[reviewsAfter withReviews],
    'reviewThreads' => %w[threadsAfter withThreads]
  }.freeze
  MAX_PAGES = 20

  # Appends one GraphQL page's connection nodes onto the pages gathered so
  # far; each connection keeps the latest page's pageInfo, so a connection
  # cut off by MAX_PAGES still reads hasNextPage and the result is truncated.
  def self.merge_page(acc, page)
    return page if acc.nil?

    pr = acc.dig('repository', 'pullRequest')
    page.dig('repository', 'pullRequest').slice(*CONNECTIONS.keys).each do |key, conn|
      pr[key]['nodes'] += conn['nodes'] || []
      pr[key]['pageInfo'] = conn['pageInfo']
    end
    acc
  end

  # The variables for the next page: the cursor of every connection with a
  # next page, and the include flag off for every exhausted one. nil when
  # every connection is exhausted.
  def self.next_page_vars(page)
    pr = page.dig('repository', 'pullRequest') || {}
    vars = CONNECTIONS.each_with_object({}) do |(key, (after, include)), out|
      info = pr.dig(key, 'pageInfo') || {}
      if info['hasNextPage'] == true && info['endCursor']
        out[after] = info['endCursor']
      else
        out[include] = false
      end
    end
    vars if CONNECTIONS.values.any? { |(_, include)| vars[include] != false }
  end

  # Any host, not just github.com, so a GitHub Enterprise URL resolves too.
  URL_REF = %r{\Ahttps?://([\w.-]+)/([\w.-]+)/([\w.-]+)/pull/(\d+)(?:[/?#].*)?\z}
  SLUG_REF = %r{\A([\w.-]+)/([\w.-]+)#(\d+)\z}
  NUMBER_REF = /\A#?(\d+)\z/

  # [host, owner, name, number] for a PR URL, `o/r#12`, `#12` or `12` (host
  # nil when the ref carries none, owner/name nil for the last two), or nil
  # when the ref is none of those.
  def self.parse_ref(str)
    ref = str.to_s.strip
    if (m = ref.match(URL_REF))
      [ m[1], m[2], m[3], m[4].to_i ]
    elsif (m = ref.match(SLUG_REF))
      [ nil, m[1], m[2], m[3].to_i ]
    elsif (m = ref.match(NUMBER_REF))
      [ nil, nil, nil, m[1].to_i ]
    end
  end

  def initialize(data)
    @viewer = data.dig('viewer', 'login')
    @pr = data.dig('repository', 'pullRequest') or raise 'pull request not found'
    @head = @pr['headRefOid']
    @reviews = @pr.dig('reviews', 'nodes') || []
    @threads = @pr.dig('reviewThreads', 'nodes') || []
  end

  # The whole identity of each GitHub entity this history emits. Every
  # review entry carries REVIEW_IDENTITY and every thread entry (open,
  # deferred or prior) carries THREAD_IDENTITY, built in one place each, so
  # no consumer improvises a key from whichever field happens to be present.
  # Node ids (`id`, `threadId`, `reviewId`) are GraphQL ids for GraphQL
  # matches and mutations; database ids (`databaseId`, `commentId`) are the
  # integers a REST route takes. `commentId` is the thread opener's.
  REVIEW_IDENTITY = %w[id databaseId reviewer commit submittedAt].freeze
  THREAD_IDENTITY = %w[threadId commentId path reviewer reviewId reviewedCommit openedAt].freeze

  def to_h
    {
      'viewer' => @viewer,
      'pr' => @pr['number'],
      'headSha' => @head,
      'truncated' => truncated?,
      'threads' => open_entries,
      'deferred' => deferred,
      'priorThreads' => prior_threads,
      'rounds' => rounds,
      'recurrence' => recurrence,
      'reviewRound' => review_round,
      'review_rounds' => review_rounds,
      'frozen' => review_rounds >= FREEZE_ROUNDS
    }
  end

  private

  # True when any connection, top-level or a review's or thread's comments,
  # still has a page this history never read. Consumers must not treat an
  # incomplete history as the whole story.
  def truncated?
    nested = @reviews.map { |r| r['comments'] } + @threads.map { |t| t['comments'] }
    ([ @pr['reviews'], @pr['reviewThreads'] ] + nested).any? { |conn| conn&.dig('pageInfo', 'hasNextPage') == true }
  end

  def comments(thread)
    thread.dig('comments', 'nodes') || []
  end

  def login(node)
    node&.dig('author', 'login')
  end

  def viewer?(node)
    !@viewer.nil? && login(node) == @viewer
  end

  # The slug of the viewer's latest `Deferred to plan <slug>.` reply, unless
  # the thread's own reviewer (its opener) commented after it. Matched by
  # author, never by position: another viewer note, a third party or a bot
  # replying after the deferral leaves the thread deferred.
  def deferred_slug(thread)
    cs = comments(thread)
    at = cs.rindex { |c| viewer?(c) && c['body'].to_s.match?(DEFERRED) } or return nil
    reviewer = login(cs.first)
    return nil if reviewer && reviewer != @viewer && cs.drop(at + 1).any? { |c| login(c) == reviewer }

    cs[at]['body'].to_s.match(DEFERRED)[1]
  end

  def unresolved
    @threads.reject { |t| t['isResolved'] }
  end

  def open_threads
    unresolved.reject { |t| deferred_slug(t) }
  end

  def open_entries
    @open_entries ||= open_threads.map { |t| thread_entry(t) }
  end

  # A thread's identity is its opening comment's: commentId is the opener's
  # databaseId because the REST replies endpoint
  # (pulls/<n>/comments/<commentId>/replies) accepts only a top-level review
  # comment, never a reply; reviewer, reviewId, reviewedCommit and openedAt
  # say who opened it, in which review, on which commit, and when.
  def thread_identity(thread)
    first = comments(thread).first
    review = first&.dig('pullRequestReview')
    {
      'threadId' => thread['id'],
      'commentId' => first&.dig('databaseId'),
      'path' => thread['path'],
      'reviewer' => login(first),
      'reviewId' => review&.dig('id'),
      'reviewedCommit' => review&.dig('commit', 'oid'),
      'openedAt' => first&.dig('createdAt')
    }
  end

  def review_identity(review)
    {
      'id' => review['id'],
      'databaseId' => review['databaseId'],
      'reviewer' => login(review),
      'commit' => review.dig('commit', 'oid'),
      'submittedAt' => review['submittedAt']
    }
  end

  def thread_entry(thread)
    thread_identity(thread).merge(
      'line' => thread['line'] || thread['originalLine'],
      'isOutdated' => thread['isOutdated'] == true,
      'title' => title(comments(thread).first),
      'comments' => comments(thread).map { |c| { 'author' => login(c), 'body' => c['body'] } }
    )
  end

  # The first non-empty line of the opening comment, with badge images,
  # <sub> tags and bold markers removed, so a Codex badge header reads as
  # its plain title.
  def title(comment)
    line = comment ? comment['body'].to_s.lines.map(&:strip).find { |l| !l.empty? }.to_s : ''
    line.gsub(IMAGE_LINK, '').gsub(SUB_TAG, '').gsub('**', '').gsub(/\s+/, ' ').strip[0, TITLE_CAP]
  end

  def deferred
    unresolved.filter_map do |t|
      slug = deferred_slug(t) or next
      thread_identity(t).merge('title' => title(comments(t).first), 'slug' => slug)
    end
  end

  def prior_threads
    @prior_threads ||= @threads.select { |t| t['isResolved'] }.filter_map do |t|
      fix = comments(t).select { |c| viewer?(c) }.filter_map { |c| c['body'].to_s.match(FIXED) }.last or next
      thread_identity(t).merge('title' => title(comments(t).first), 'fixSha' => fix[1])
    end
  end

  def rounds
    @rounds ||= @reviews.reject { |r| login(r).nil? || viewer?(r) }
                        .group_by { |r| login(r) }
                        .transform_values { |rs| rs.filter_map { |r| r.dig('commit', 'oid') }.uniq.size }
  end

  # Distinct review submissions (by node id) from anyone but the PR author.
  # A review with no author (a deleted account) is skipped. Unlike `rounds`,
  # which counts reviewed commits per reviewer, this counts every submission.
  def review_rounds
    author = login(@pr)
    @review_rounds ||= @reviews.reject { |r| login(r).nil? || login(r) == author }.map { |r| r['id'] }.uniq.size
  end

  # An open thread recurs when its reviewer has run ROUND_THRESHOLD rounds
  # and came back to a thread of theirs we already fixed. threadIds is the
  # key a consumer selects recurring threads by; paths and reviewers are
  # summaries, never a selector, since another reviewer's thread can share
  # a recurrent path.
  def recurrence
    hits = open_entries.select do |t|
      rounds.fetch(t['reviewer'], 0) >= ROUND_THRESHOLD && prior_threads.any? { |p| returned_to?(t, p) }
    end
    {
      'fired' => hits.any?,
      'threshold' => ROUND_THRESHOLD,
      'threadIds' => hits.map { |t| t['threadId'] },
      'paths' => hits.map { |t| t['path'] }.uniq.sort,
      'reviewers' => hits.map { |t| t['reviewer'] }.uniq.sort
    }
  end

  # Matched on the two threads' identities: same path, same reviewer, a
  # later reviewed commit, opened after the prior thread. A missing identity
  # field never matches.
  def returned_to?(open, prior)
    %w[path reviewer reviewedCommit openedAt].all? { |k| open[k] && prior[k] } &&
      open['path'] == prior['path'] && open['reviewer'] == prior['reviewer'] &&
      open['reviewedCommit'] != prior['reviewedCommit'] && open['openedAt'] > prior['openedAt']
  end

  def review_round
    prior = prior_reviews
    head_moved = prior.any? && @head != prior.last['commit']
    settled = prior_threads_settled?(prior)
    {
      'priorReviews' => prior,
      'headMoved' => head_moved,
      'priorThreadsSettled' => settled,
      'secondRound' => prior.any? && head_moved && settled,
      'consolidatedAtHead' => consolidated_at_head?
    }
  end

  # titles are the round's finding titles, read from the comments this
  # query already fetched, so a consumer needs no REST call for them.
  def prior_reviews
    @reviews.select { |r| viewer?(r) && review_comments(r).any? { |c| c['body'].to_s.match?(FINDING_HEADER) } }
            .map { |r| review_identity(r).merge('titles' => finding_titles(r)) }
  end

  def finding_titles(review)
    review_comments(review).filter_map do |c|
      c['body'].to_s.lines.first.to_s.strip.match(FINDING_TITLE)&.[](2)&.strip
    end
  end

  def review_comments(review)
    review.dig('comments', 'nodes') || []
  end

  def prior_threads_settled?(prior)
    return false if prior.empty?

    ids = prior.map { |r| r['id'] }
    @threads.select { |t| ids.include?(thread_identity(t)['reviewId']) }
            .all? { |t| t['isResolved'] || t['isOutdated'] }
  end

  def consolidated_at_head?
    @reviews.any? do |r|
      viewer?(r) && r['body'].to_s.match?(CONSOLIDATED_HEADER) && r.dig('commit', 'oid') == @head
    end
  end

  # The command-line entry point: resolves the PR ref, runs the one GraphQL
  # call through an injectable runner, and prints the history as pretty JSON.
  # A gh failure goes to stderr with exit 1; this is a CLI the skills call,
  # not a hook, so it does not fail silent.
  module CLI
    module_function

    # gh writes notices (an available update, say) to stderr even on success,
    # so stdout is kept apart for JSON.parse and stderr only explains a failure.
    GH = lambda do |*cmd|
      stdout, stderr, status = Open3.capture3(*cmd)
      [ status.success? ? stdout : stderr, status ]
    end

    def run(argv, out: $stdout, err: $stderr, runner: GH)
      host, owner, name, number = resolve(argv.first, runner)
      out.puts JSON.pretty_generate(ThreadHistory.new(fetch(runner, host, owner, name, number)).to_h)
      0
    rescue StandardError => e
      err.puts "thread_history: #{e.message.strip}"
      1
    end

    # Follows both connections' cursors until each is exhausted, up to
    # MAX_PAGES calls; past that the merged pageInfo keeps hasNextPage and
    # the history reports itself truncated.
    def fetch(runner, host, owner, name, number)
      merged = nil
      vars = {}
      MAX_PAGES.times do
        page = graphql(runner, host, owner, name, number, vars)
        merged = ThreadHistory.merge_page(merged, page)
        vars = ThreadHistory.next_page_vars(page) or break
      end
      merged
    end

    # --hostname is only passed for a non-github.com host; github.com (or an
    # unknown host, nil) is gh's own default and needs no flag.
    def graphql(runner, host, owner, name, number, vars)
      args = [ '-f', "owner=#{owner}", '-f', "name=#{name}", '-F', "number=#{number}" ]
      vars.each { |k, v| args += v.is_a?(String) ? [ '-f', "#{k}=#{v}" ] : [ '-F', "#{k}=#{v}" ] }
      args += [ '--hostname', host ] if host && host != 'github.com'
      output, status = runner.call('gh', 'api', 'graphql', *args, '-f', "query=#{QUERY}")
      raise output unless status.success?

      JSON.parse(output).fetch('data')
    end

    # [host, owner, name, number]. A bare number or `o/r#12` ref carries no
    # host, so the current repo's own host and nameWithOwner fill the gap via
    # one `gh repo view` call; `gh repo view` already targets whatever host
    # the local checkout is configured for, enterprise included.
    def resolve(ref, runner)
      ref = JSON.parse(gh(runner, 'pr', 'view', '--json', 'number,url')).fetch('url') if ref.nil? || ref.strip.empty?
      host, owner, name, number = ThreadHistory.parse_ref(ref) || raise("unrecognized PR ref: #{ref}")
      if owner.nil?
        repo = JSON.parse(gh(runner, 'repo', 'view', '--json', 'nameWithOwner,url'))
        owner, name = repo.fetch('nameWithOwner').split('/', 2)
        host ||= repo.fetch('url')[%r{\Ahttps?://([\w.-]+)/}, 1]
      end
      [ host, owner, name, number ]
    end

    def gh(runner, *args)
      output, status = runner.call('gh', *args)
      raise output unless status.success?

      output.strip
    end
  end
end

exit ThreadHistory::CLI.run(ARGV) if __FILE__ == $PROGRAM_NAME
