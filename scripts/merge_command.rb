#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'guarded_command'
require_relative 'shell_heredoc'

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
  PLAIN_CD = /\A[^$`\\*?()<>|&;\n]+\z/
  SHELLS = %w[sh bash zsh dash ksh eval].freeze
  API_MERGE = %r{(\A|/)repos/[^/\s]+/[^/\s]+/pulls/\d+/merge([/?#]|\z)}
  # A GraphQL query the guard cannot see: read from a file.
  OPAQUE_QUERY = /\A(query=@|--input(=|\z))/
  GRAPHQL_MERGE = /mergePullRequest|enablePullRequestAutoMerge/

  module_function

  # An opener line whose heredoc body may run: a shell, an interpreter, or a
  # wrapper that runs one, any pipe, a process substitution, or a reader that
  # stores the body where the shell can run it later (`read`, `mapfile`,
  # `$(cat <<`). Wider than the prod guard's list on purpose; a body on any
  # other line is data unless it is unquoted and holds `$(` or a backtick.
  HEREDOC_RUNNER = %r{(?:\A|[\s/;&|(`"'])(?:bash|sh|zsh|dash|ksh|fish|ruby|python[23]?|node|deno|bun|perl|php|pwsh|lua|tclsh|expect|
                      osascript|g?awk|xargs|env|exec|sudo|source|eval|read|mapfile|readarray)\b|(?:\A|[\s;&|(])\.\s|\||[<>]\(|
                      \$\(\s*cat\b}x

  # The first word of a segment that runs text it is fed as commands: a merge
  # piped into one (`echo ... | bash`) cannot be read as a plain merge.
  INTERPRETERS = %w[sh bash zsh dash ksh fish eval exec source . ruby python python2 python3 node deno bun perl php pwsh
                    lua tclsh expect osascript awk gawk xargs env sudo].freeze

  # A heredoc body is dropped when it is data (written to a file, printed,
  # passed as a message), so a merge it only mentions is not a merge. A body a
  # shell or interpreter would run is judged on its own: any merge words in it
  # make the whole command unreadable, never a plain merge.
  #
  # A dropped body holding the merge words is data only when the command
  # without its bodies is one segment with nothing after it, and that segment's
  # command is on a short data-only allowlist (DATA_SINK). A list of commands
  # that run stdin cannot be complete (ssh, su, psql, vim -es, ...), so anything
  # else is read as if the bodies were not split out, and never as :none.
  def parse(command)
    text, executed, dropped = ShellHeredoc.split(command.to_s, runner: HEREDOC_RUNNER, substitutions_only: true)
    return Result.new(kind: :unparseable) if executed.any? { |body| merge_words?(body) || parse(body).kind != :none }
    return unsplit(command.to_s) if dropped.any? { |body| merge_words?(body) } && !(lone_segment?(text) && data_sink?(text))

    parse_text(text)
  end

  # The whole command read with its heredoc bodies in place; a merge this
  # reader cannot place is still not a pass.
  def unsplit(command)
    result = parse_text(command)
    result.kind == :none ? Result.new(kind: :unparseable) : result
  end

  # One shell segment on one line: no separator, no substitution, no second
  # line after the heredoc opener.
  def lone_segment?(text)
    rest = text.strip
    return false if rest.include?("\n") || rest.match?(/\$\(|`/)

    GuardedCommand.segments(GuardedCommand.raw_tokens(rest)).size == 1
  end

  # The lone segment's command, with no VAR=value prefix, only stores
  # or passes its stdin as text:
  #   cat, tee                                (to stdout or a file)
  #   git commit -F - / --file=-              (git with no global option)
  #   gh pr|issue create|comment|edit --body-file -
  # A wrapper (env, sudo, command, nohup, time) or any path other than the bare
  # name or the resolved git/gh path is not on the list. cat or tee writing the
  # body to a file is data here: a later run of that file is its own command
  # and is judged when it happens.
  def data_sink?(text)
    words = GuardedCommand.raw_tokens(text.strip)
    # A VAR=value prefix can change what the command is or loads (PATH,
    # DYLD_INSERT_LIBRARIES, GIT_EXEC_PATH), so it is not a data command.
    return false if words.first.to_s.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/) || words.any? { |token| token.match?(/[<>]\(/) }

    case command_name(words.first)
    when 'cat', 'tee' then true
    when 'git' then words[1] == 'commit' && stdin_flag?(words.drop(2), %w[-F --file])
    when 'gh' then %w[pr issue].include?(words[1]) && %w[create comment edit].include?(words[2]) && stdin_flag?(words.drop(3), %w[--body-file])
    else false
    end
  end

  # git or gh as the bare name or the path PATH resolves it to; nil otherwise.
  def command_name(word)
    return word if %w[cat tee git gh].include?(word)

    name = File.basename(word.to_s)
    return unless %w[git gh].include?(name) && word.start_with?('/')

    resolved = ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).map { |dir| File.join(dir, name) }.find { |path| File.executable?(path) }
    name if resolved && File.expand_path(word) == resolved
  end

  # `FLAG -` or `FLAG=-` among the arguments: the message is read from stdin.
  def stdin_flag?(args, flags)
    args.each_cons(2).any? { |flag, value| flags.include?(flag) && value == '-' } || args.any? { |arg| flags.any? { |flag| arg == "#{flag}=-" } }
  end

  def parse_text(text)
    toks = GuardedCommand.raw_tokens(text)
    return Result.new(kind: :none) unless toks.any? { |token| token.match?(/\bgh\b/) } || dynamic_command?(text, toks)

    segments = GuardedCommand.segments(toks)
    found = segments.filter_map { |segment| invocation(segment) }
    kind = classify(text, toks, segments, found)
    Result.new(kind: kind, invocation: %i[merge compound].include?(kind) ? found.first : nil)
  end

  def classify(text, toks, segments, found)
    return :alias_merge if segments.any? { |segment| alias_merge?(segment) }
    return :api_merge if segments.any? { |segment| api_merge?(segment) }
    return :api_opaque if segments.any? { |segment| opaque_api?(segment) }
    return compound_or_merge(text, toks, segments, found) unless found.empty?

    hidden_merge(text, toks, segments)
  end

  def compound_or_merge(text, toks, segments, found)
    return :compound if found.size > 1 || chaining_syntax?(text)

    chain = toks.select { |token| GuardedCommand::SEPARATORS.include?(token) }
    return :merge if chain.empty?

    cd_prefix?(segments, chain) ? :merge : :compound
  end

  # No plain invocation was found: a merge hidden behind a wrapper, a subshell
  # or an argv this reader cannot follow is :unparseable, anything else is not
  # a merge.
  def hidden_merge(text, toks, segments)
    return :unparseable if wrapped_merge?(toks) || chaining_syntax?(text) && merge_segment?(segments)
    return :unparseable if segments.any? { |segment| gh_with_pr_and_merge?(segment) }
    return :unparseable if dynamic_command?(text, toks) || segments.any? { |segment| dynamic_gh_word?(segment) } && merge_words?(text)
    return :unparseable if merge_words?(text) && segments.any? { |segment| interpreter?(segment) }
    return :unparseable if segments.any? { |segment| spelled_subcommand?(segment) }

    :none
  end

  # The subcommand after `gh [flags] pr [flags]` holds `$`, a backtick or a glob
  # character, so the shell builds it at run time (`me$(echo rge)`, `${m}erge`,
  # `m*ge`) and it may be `merge`. Only that one word is read: a substitution in
  # an argument (`gh pr view "$PR"`, a `--body "$(cat ...)"`) is not.
  def spelled_subcommand?(segment)
    words = segment.map { |token| token.delete('()') }
    index = words.index { |word| File.basename(word) == 'gh' } or return false
    index += 1
    seen_pr = false
    while index < words.size
      _, step = repo_flag(words, index)
      if step then index += step
      elsif words[index].start_with?('-') then index += 1
      elsif !seen_pr && words[index] == 'pr'
        seen_pr = true
        index += 1
      else break
      end
    end
    seen_pr && words[index].to_s.match?(/[$`*?\[]/)
  end

  # Behind a subshell, substitution or redirection, a segment whose own words
  # include `pr` and `merge`. A substitution's text is split into words, since
  # the shell runs it; a plain argument stays whole, so a quoted mention (a grep
  # pattern, a message) or a word inside a name (a branch like fix/merge-x) is
  # not a merge.
  def merge_segment?(segments)
    segments.any? do |segment|
      words = segment.flat_map do |token|
        token.match?(/\$\(|`/) ? token.split(/[^\w.-]+/) : [ token.gsub(/\A[$(<>{]+|[)}]+\z/, '') ]
      end
      words.include?('pr') && words.include?('merge')
    end
  end

  # The segment's command word (past VAR=value assignments), or the first word
  # of a subshell, substitution or process substitution in it (`tee >(bash)`),
  # runs what it is fed.
  def interpreter?(segment)
    word = segment.find { |token| !token.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/) }
    opened = segment.select { |token| token.match?(/\A(?:[<>$]?\(|`)/) }
    [ word, *opened ].compact.any? { |token| INTERPRETERS.include?(File.basename(token.gsub(/[()<>$`]/, ''))) }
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
    return [ segment[index + 1], 2 ] if bundle_value_letter(token) == 'R'

    [ nil, nil ]
  end

  def args_repo(args)
    repo = nil
    index = 0
    while index < args.size
      value, step = repo_flag(args, index)
      repo = value if step
      # A value flag consumes the next token, so message text is never a repo flag.
      step ||= value_flag_step(args[index])
      index += step
    end
    repo
  end

  # `--match-head-commit` and the other value flags never name the PR.
  VALUE_FLAGS = %w[--match-head-commit --body -b --body-file -F --subject -t --author-email -A -R --repo].freeze

  SHORT_VALUE_FLAGS = %w[b F t A R].freeze

  # The letter of a short-flag bundle (-sb) whose value is the NEXT token: the
  # first value-taking letter, only when nothing follows it in the bundle.
  def bundle_value_letter(token)
    return nil unless token.match?(/\A-[A-Za-z]{2,}\z/)

    letters = token[1..].chars
    first = letters.index { |letter| SHORT_VALUE_FLAGS.include?(letter) }
    first && first == letters.size - 1 ? letters[first] : nil
  end

  # Tokens a flag occupies: 2 when it takes the next token as its value.
  def value_flag_step(token) = VALUE_FLAGS.include?(token) || bundle_value_letter(token) ? 2 : 1

  # The PR a merge's argv selects (a number, URL or branch), or nil.
  def positional(args)
    index = 0
    while index < args.size
      token = args[index]
      return token unless token.start_with?('-')

      index += value_flag_step(token)
    end
    nil
  end

  # The tokens after `gh` in a segment, or nil when it has no `gh`.
  def gh_rest(segment)
    index = segment.index { |token| File.basename(token) == 'gh' }
    index && segment[(index + 1)..]
  end

  def gh_with_pr_and_merge?(segment)
    rest = gh_rest(segment) or return false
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

  # `$(`, a backtick, an unquoted subshell parenthesis, or an unquoted redirection
  # (`<` or `>`, so `2>&1` too): anything that is not the merge and its argv.
  def chaining_syntax?(text)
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
      elsif '()<>'.include?(char) then return true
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
    rest = gh_rest(segment) or return false
    sub = rest.find { |token| !token.start_with?('-') }
    sub == 'api' && rest.any? { |token| token.match?(API_MERGE) || token.match?(GRAPHQL_MERGE) }
  end

  # `gh api graphql` with its query read from a file (`-f query=@file`,
  # `-F query=@file`, `--input file`): the guard cannot see what it merges.
  def opaque_api?(segment)
    rest = gh_rest(segment) or return false
    rest.find { |token| !token.start_with?('-') } == 'api' && rest.include?('graphql') && rest.any? { |token| token.match?(OPAQUE_QUERY) }
  end

  def alias_merge?(segment)
    rest = gh_rest(segment) or return false
    sub = rest.reject { |token| token.start_with?('-') }.first(2)
    return false unless sub.first == 'alias' && %w[set import].include?(sub[1])

    rest.any? { |token| token.match?(/\bpr\s+merge\b/) || token.match?(/\bgh\s+pr\b.*\bmerge\b/) }
  end

  def merge_words?(text) = text.match?(/\bpr\b/) && text.match?(/\bmerge\b/)

  # A command word built at run time (`$x pr merge`, `$GH pr merge`, a backtick):
  # the first word of a segment, past any VAR=value assignments, holds `$` or a
  # backtick while the command also says `pr` and `merge`.
  def dynamic_command?(text, toks)
    return false unless merge_words?(text)

    GuardedCommand.segments(toks).any? do |segment|
      word = segment.find { |token| !token.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/) }
      word&.match?(/[$`]/)
    end
  end

  # After `gh` and `pr`, a subcommand spelled with `$` or a backtick
  # (`gh pr $'merge' 5`) within the first three words.
  def dynamic_gh_word?(segment)
    rest = gh_rest(segment) or return false
    rest.first(3).any? { |token| token.match?(/[$`]/) }
  end
end
