#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'guarded_command'

# Reads a Bash command for the one thing the merge guard must know: is this a
# `gh pr merge`, which repository and PR does it target, and what is its own
# argv. Anything that merges but cannot be read with certainty is reported as
# such so the guard denies it; nothing that might merge is waved through.
#
# kinds:
#   :none         not a merge
#   :merge        one plain merge invocation (invocation is set)
#   :compound     a merge chained with other commands, or inside a subshell or a
#                 substitution: what runs between the check and the merge is not
#                 what was checked
#   :unparseable  looks like a merge (gh, pr and merge in one command) but its
#                 argv cannot be read, for example behind `bash -c` or `eval`
#   :api_merge    `gh api` to a pull request's merge endpoint, or a GraphQL merge
#   :alias_merge  `gh alias set` whose expansion contains `pr merge`
module MergeCommand
  Invocation = Struct.new(:repo, :args, keyword_init: true)
  Result = Struct.new(:kind, :invocation, keyword_init: true) do
    def repo = invocation&.repo
    def args = invocation&.args || []
  end

  REPO_FLAGS = %w[-R --repo].freeze
  PLAIN_CD = /\A[^$`\\*?()<>|&;\s]+\z/
  SHELLS = %w[sh bash zsh dash ksh eval].freeze
  API_MERGE = %r{(\A|/)repos/[^/\s]+/[^/\s]+/pulls/\d+/merge\z}
  GRAPHQL_MERGE = /mergePullRequest|enablePullRequestAutoMerge/

  module_function

  def parse(command)
    text = command.to_s
    return Result.new(kind: :none) unless text.match?(/\bgh\b/)

    toks = GuardedCommand.raw_tokens(text)
    segments = GuardedCommand.segments(toks)
    found = segments.filter_map { |segment| invocation(segment) }
    kind = classify(text, toks, segments, found)
    Result.new(kind: kind, invocation: %i[merge compound].include?(kind) ? found.first : nil)
  end

  def classify(text, toks, segments, found)
    return :alias_merge if segments.any? { |segment| alias_merge?(segment) }
    return :api_merge if segments.any? { |segment| api_merge?(segment) }
    return compound_or_merge(text, toks, segments, found) unless found.empty?

    hidden_merge(text, toks, segments)
  end

  def compound_or_merge(text, toks, segments, found)
    return :compound if found.size > 1 || substitution?(text)

    chain = toks.select { |token| GuardedCommand::SEPARATORS.include?(token) }
    return :merge if chain.empty?

    cd_prefix?(segments, chain) ? :merge : :compound
  end

  # No plain invocation was found: a merge hidden behind a wrapper, a subshell
  # or an argv this reader cannot follow is :unparseable, anything else is not
  # a merge.
  def hidden_merge(text, toks, segments)
    return :unparseable if wrapped_merge?(toks) || substitution?(text) && text.match?(/\bmerge\b/)
    return :unparseable if segments.any? { |segment| gh_with_pr_and_merge?(segment) }

    :none
  end

  # The invocation of `gh [flags] pr [flags] merge [args]` in one shell segment,
  # or nil.
  def invocation(segment)
    index = segment.index { |token| File.basename(token) == 'gh' } or return nil
    env_repo = segment[0...index].filter_map { |token| token[/\AGH_REPO=(.*)\z/, 1] }.last
    j = index + 1
    seen_pr = false
    repo = nil
    while j < segment.size
      token = segment[j]
      flag_repo, step = repo_flag(segment, j)
      if step
        repo = flag_repo
        j += step
      elsif token.start_with?('-') then j += 1
      elsif !seen_pr && token == 'pr' then seen_pr = true
                                           j += 1
      elsif seen_pr && token == 'merge'
        args = segment[(j + 1)..]
        return Invocation.new(repo: args_repo(args) || repo || env_repo, args: args)
      else
        return nil
      end
    end
    nil
  end

  # [value, tokens consumed] when segment[j] is a repo flag, else [nil, nil].
  def repo_flag(segment, index)
    token = segment[index]
    return [ segment[index + 1], 2 ] if REPO_FLAGS.include?(token)
    return [ token.split('=', 2).last, 1 ] if token.start_with?('--repo=')
    return [ token[2..], 1 ] if token.start_with?('-R') && token.size > 2 && !token.start_with?('--')

    [ nil, nil ]
  end

  def args_repo(args)
    repo = nil
    index = 0
    while index < args.size
      value, step = repo_flag(args, index)
      repo = value if step
      index += step || 1
    end
    repo
  end

  # `--match-head-commit` and the other value flags never name the PR.
  VALUE_FLAGS = %w[--match-head-commit --body -b --body-file -F --subject -t --author-email -A -R --repo].freeze

  # The PR a merge's argv selects (a number, URL or branch), or nil.
  def positional(args)
    previous = nil
    args.each do |token|
      return token unless token.start_with?('-') || VALUE_FLAGS.include?(previous)

      previous = token
    end
    nil
  end

  def gh_with_pr_and_merge?(segment)
    index = segment.index { |token| File.basename(token) == 'gh' } or return false
    rest = segment[(index + 1)..]
    rest.include?('pr') && rest.include?('merge') && !rest.first(3).include?('edit')
  end

  # A shell string argument (`bash -c '...'`, `eval '...'`) that holds a merge.
  def wrapped_merge?(toks)
    toks.each_with_index.any? do |token, index|
      previous = toks[index - 1] if index.positive?
      shell_arg = previous == '-c' || previous == 'eval' || SHELLS.include?(File.basename(previous.to_s))
      shell_arg && token.match?(/\bgh\b.*\bpr\b.*\bmerge\b/m)
    end
  end

  # `$(`, a backtick, `<(` or `>(` outside single quotes, or an unquoted
  # subshell parenthesis.
  def substitution?(text)
    quote = nil
    index = 0
    while index < text.length
      char = text[index]
      if quote == "'" then quote = nil if char == "'"
      elsif char == '\\' then index += 1
      elsif char == '`' then return true
      elsif quote == '"'
        return true if char == '$' && text[index + 1] == '('

        quote = nil if char == '"'
      elsif char == "'" || char == '"' then quote = char
      elsif char == '(' || char == ')' then return true
      end
      index += 1
    end
    false
  end

  # Only `cd <plain dir> && ... && gh pr merge ...` may chain: the guard resolves
  # the checkout from it. Every segment before the merge must be such a `cd`.
  def cd_prefix?(segments, chain)
    return false unless chain.all? { |token| token == '&&' }

    segments[0...-1].all? { |segment| segment.size == 2 && segment.first == 'cd' && segment.last.match?(PLAIN_CD) } &&
      !invocation(segments.last).nil?
  end

  def api_merge?(segment)
    index = segment.index { |token| File.basename(token) == 'gh' } or return false
    rest = segment[(index + 1)..]
    sub = rest.find { |token| !token.start_with?('-') }
    sub == 'api' && rest.any? { |token| token.match?(API_MERGE) || token.match?(GRAPHQL_MERGE) }
  end

  def alias_merge?(segment)
    index = segment.index { |token| File.basename(token) == 'gh' } or return false
    rest = segment[(index + 1)..]
    sub = rest.reject { |token| token.start_with?('-') }.first(2)
    return false unless sub.first == 'alias' && %w[set import].include?(sub[1])

    rest.any? { |token| token.match?(/\bpr\s+merge\b/) || token.match?(/\bgh\s+pr\b.*\bmerge\b/) }
  end
end
