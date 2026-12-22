#!/usr/bin/env ruby
# frozen_string_literal: true

require 'open3'
require_relative 'change_policy'
require_relative 'guarded_command'

# Answers one question: which [tag, sha] pairs would a given Bash command
# publish? Pure resolution, no policy - `change_tag_guard.rb` is the only
# caller that turns a resolved pair into a gate decision. Every resolution
# failure (no repo, unresolvable ref, git not available) returns [], which
# fails the guard open rather than denying on a fact it could not establish.
# The exceptions, which raise, are a wildcard refspec it cannot expand and a push
# of a tag the same command creates.
class ChangeTagRefs
  class Unexpandable < StandardError; end

  # `git push` options whose value is the next token.
  VALUE_OPTIONS = %w[-o --push-option --repo --receive-pack --exec].freeze
  # The same for `gh release create` and `git tag`, short flags bundled or not.
  GH_VALUE_OPTION = /\A(--(notes|notes-file|notes-start-tag|target|title|repo|discussion-category)|-[dp]*[nFtR])\z/
  TAG_VALUE_OPTION = /\A(--(message|file|local-user|cleanup|trailer)|-[asfe]*[mFu])\z/
  # `git tag` options that list, verify or delete instead of creating.
  TAG_READ_OPTION = /\A(-[ldvi]|-n\d*|--(list|delete|verify|contains|no-contains|merged|no-merged|points-at|sort|format|column|ignore-case)(=.*)?)\z/

  # A `gh release create` publishes at most one tag; a `git push` may publish
  # several (`--tags`, several refspecs). One command may hold both.
  def self.for_command(command, root)
    pairs = GuardedCommand.push?(command) ? from_push(command, root) : []
    pairs += from_gh_release(command, root) if GuardedCommand.release_create?(command)
    pairs.uniq
  end

  # Every tag each `git push` in the command would publish or move: explicit
  # refspecs (`staging/v1.4.0`, `refs/tags/x`, `tag v1.4.0`, `src:dst`),
  # wildcard refspecs, `--tags`, `--mirror`, `--follow-tags`, and what git
  # config adds to them (remote.<name>.push and .mirror, push.followTags).
  def self.from_push(command, root)
    globals = config_globals(command)
    created = created_tags(command)
    GuardedCommand.push_args(command).flat_map { |args| push_pairs(args, globals, created, root) }.uniq
  rescue Unexpandable
    raise
  rescue StandardError
    []
  end

  def self.push_pairs(args, globals, created, root)
    config = push_config(globals, root)
    positionals, repo = positionals(args)
    remote = positionals.first || repo || ChangePolicy::Source.default_push_remote(root)
    specs = refspecs(positionals)
    pushed = refspecs(positionals.drop(1))
    if pushed.empty?
      pushed = config["remote.#{remote}.push"]
      specs += pushed
    end
    mirror = flag?(args, '--mirror') || on?(config["remote.#{remote}.mirror"])
    specs << 'refs/*' if mirror
    specs << 'refs/tags/*' if flag?(args, '--tags')
    forced = mirror || args.any? { |arg| GuardedCommand.force_arg?(arg) || arg.start_with?('--force') }

    follow = flag?(args, '--follow-tags') || (on?(config['push.followtags']) && !args.include?('--no-follow-tags'))
    refuse_created(created, pushed, args, mirror || follow || flag?(args, '--tags'), root) if created.any?

    wild, plain = specs.partition { |spec| spec.include?('*') }
    pairs = explicit_pairs(plain, root) + wildcard_pairs(wild, forced, remote, root)
    if follow
      all = mirror || flag?(args, '--all') || flag?(args, '--branches') || config['push.default'].last == 'matching'
      pairs += follow_tag_pairs(tips(pushed, all, root), remote, root)
    end
    pairs
  end
  private_class_method :push_pairs

  # Raises when the push may publish a tag this same command creates: its commit
  # does not exist to be checked until the command runs. `every` is a push that
  # picks its own tags. A source that resolves to nothing may be that tag.
  def self.refuse_created(created, specs, args, every, root)
    return if (args & %w[-d --delete]).any?
    return unless every || specs.any? { |spec| may_name_created?(created, spec, root) }

    raise Unexpandable, 'the same command creates a tag, so the commit it publishes cannot be checked. ' \
                        'Create the tag in a separate command first, then push it'
  end
  private_class_method :refuse_created

  def self.may_name_created?(created, spec, root)
    src, dst = spec.delete_prefix('+').split(':', 2)
    dst ||= src
    return false if src.to_s.empty? || dst.start_with?('refs/heads/')
    return dst.match?(%r{\A(refs/|\$|\*)}) if spec.include?('*')

    (tag_names(src) & created).any? || (resolve_any(src, root) || resolve_commit(src, root)).nil?
  end
  private_class_method :may_name_created?

  # The name each `git tag` in the command would create, as written.
  def self.created_tags(command)
    GuardedCommand.segments(GuardedCommand.tokens(command)).filter_map do |segment|
      at = segment.each_cons(2).find_index(%w[git tag]) or next
      args = segment.drop(at + 2)
      next if args.each_with_index.any? { |arg, i| arg.match?(TAG_READ_OPTION) && !(i.positive? && args[i - 1].match?(TAG_VALUE_OPTION)) }

      positionals(args, TAG_VALUE_OPTION.method(:match?)).first.first
    end
  end
  private_class_method :created_tags

  # git accepts any unambiguous prefix of a long option (`--tag`, `--mirr`).
  def self.flag?(args, name) = args.any? { |arg| arg.size > 2 && arg.start_with?('--') && name.start_with?(arg) }
  private_class_method :flag?

  # The last value of a git boolean decides; a key with no value is true.
  def self.on?(values) = !values.empty? && !%w[false no off 0].include?(values.last.downcase) && values.last != ''
  private_class_method :on?

  # [the remote and refspecs, --repo's value], options and redirections dropped.
  # `takes_value` says which options have theirs in the next token.
  def self.positionals(args, takes_value = VALUE_OPTIONS.method(:include?))
    rest = args.dup
    found = []
    repo = nil
    until rest.empty?
      token = rest.shift
      if (redirect = token.match(/\A\d*(?:>>|>\||>|<)(.*)\z/m))
        rest.shift if redirect[1].empty?
      elsif takes_value.call(token)
        value = rest.shift
        repo = value if token == '--repo'
      elsif token.start_with?('--repo=')
        repo = token.delete_prefix('--repo=')
      elsif !token.start_with?('-')
        found << token
      end
    end
    [ found, repo ]
  end
  private_class_method :positionals

  # `tag <name>` is git's shorthand for refs/tags/<name>.
  def self.refspecs(positionals)
    rest = positionals.dup
    specs = []
    until rest.empty?
      token = rest.shift
      specs << (token == 'tag' && rest.any? ? "refs/tags/#{rest.shift}" : token)
    end
    specs
  end
  private_class_method :refspecs

  # The `-c` and `--config-env` options given to git in the command.
  def self.config_globals(command)
    GuardedCommand.raw_tokens(command).each_cons(2).flat_map do |option, value|
      next [ option, value ] if %w[-c --config-env].include?(option)

      value.start_with?('--config-env=') ? [ value ] : []
    end
  end
  private_class_method :config_globals

  # { key => values } of the push settings; [] for a key that is not set.
  def self.push_config(globals, root)
    query = [ 'config', '--get-regexp', '^(push\\.(followtags|default)|remote\\..*\\.(push|mirror))$' ]
    out = (run_git(root, *globals, *query) if globals.any?) || run_git(root, *query)
    out.to_s.each_line(chomp: true).with_object(Hash.new { [] }) do |line, config|
      key, value = line.split(' ', 2)
      config[key] += [ value || 'true' ]
    end
  end
  private_class_method :push_config

  # `gh release create <tag> [--target <sha|branch>]`: the tag usually does
  # not exist locally yet (gh creates it at publish time), so resolution falls
  # back to `--target`, then HEAD - both of which are exactly what `gh
  # release create` itself would tag.
  def self.from_gh_release(command, root)
    toks = GuardedCommand.tokens(command)
    idx = toks.each_cons(3).find_index { |window| GuardedCommand::RELEASE_CREATE.include?(window) }
    return [] unless idx

    rest = toks[(idx + 3)..]
    tag = positionals(rest, GH_VALUE_OPTION.method(:match?)).first.first
    return [] unless tag

    target = flag_value(rest, '--target')
    sha = resolve_commit(tag, root) || resolve_any(target.to_s.empty? ? 'HEAD' : target, root)
    sha ? [ [ strip_tag_prefix(tag), sha ] ] : []
  rescue StandardError
    []
  end

  # Each refspec without a wildcard, and the remote name, is tried as a tag;
  # ones that do not resolve as a real tag (the remote name, most of the time)
  # are silently skipped rather than denying anything.
  def self.explicit_pairs(specs, root)
    specs.flat_map do |spec|
      spec = spec.delete_prefix('+')
      if spec.include?(':')
        src, dst = spec.split(':', 2)
        tag_names(dst).filter_map { |name| refspec_pair(src, name, root) }
      else
        tag_names(spec).filter_map { |name| pair_for(name, root) }
      end
    end
  end
  private_class_method :explicit_pairs

  # The tags a refspec side can name: git also reads `tags/x` as refs/tags/x.
  def self.tag_names(ref)
    name = strip_tag_prefix(ref)
    ref.start_with?('tags/') ? [ name, ref.delete_prefix('tags/') ] : [ name ]
  end
  private_class_method :tag_names

  # `src:dst`: the published tag name is `dst` (stripped of `refs/tags/`), but
  # the commit is whatever `src` (a local branch, tag, or commit-ish) resolves
  # to, since `dst` will not exist on the remote until this push lands it.
  def self.refspec_pair(src, name, root)
    return nil if name.empty?

    sha = resolve_any(src.empty? ? name : src, root)
    sha ? [ name, sha ] : nil
  end
  private_class_method :refspec_pair

  # The tags wildcard refspecs publish. git leaves a tag the remote already has
  # alone unless the push is forced; a forced one moves it, so then only a tag
  # with the same object there is skipped.
  def self.wildcard_pairs(specs, forced, remote, root)
    found = specs.flat_map do |spec|
      force = forced || spec.start_with?('+')
      expand(spec, root).map { |name, ref, oid| [ name, ref, oid, force ] }
    end
    return [] if found.empty?

    theirs = remote_tags(remote, root)
    found.filter_map do |name, ref, oid, force|
      next if theirs.key?(name) && (!force || theirs[name] == oid)

      sha = resolve_any(ref, root)
      sha && [ name, sha ]
    end
  end
  private_class_method :wildcard_pairs

  # [tag name, local ref, object] for each local ref a wildcard refspec sends to
  # a tag. A ref pattern with shell syntax in it raises: the shell decides what it
  # is. Any other word (prose in a heredoc) is not a destination git accepts.
  def self.expand(spec, root)
    src, dst = spec.delete_prefix('+').split(':', 2)
    dst ||= src
    return [] if spec.start_with?('^') || dst.start_with?('refs/heads/')
    if dst.match?(%r{\A(refs/|\$)}) && spec.match?(/[$`{}?\[\]]/)
      raise Unexpandable, "the refspec '#{spec}' cannot be expanded. Name each tag: `git push <remote> <tag>`"
    end

    matching(src, root).filter_map do |ref, oid, middle|
      target = dst.sub('*') { middle }
      [ strip_tag_prefix(target), ref, oid ] if target.start_with?('refs/tags/')
    end
  end
  private_class_method :expand

  # [ref, object, the text `*` stood for] for each local ref matching `pattern`.
  def self.matching(pattern, root)
    head, tail = pattern.split('*', 2)
    return [] unless tail

    local_refs(root).filter_map do |ref, (oid, _type)|
      next unless ref.size >= head.size + tail.size && ref.start_with?(head) && ref.end_with?(tail)

      [ ref, oid, ref[head.size...(ref.size - tail.size)] ]
    end
  end
  private_class_method :matching

  # { full ref name => [object, type] } of the checkout.
  def self.local_refs(root)
    out = run_git(root, 'for-each-ref', '--format=%(objectname) %(objecttype) %(refname)') or
      raise Unexpandable, 'the local refs could not be listed'
    out.each_line(chomp: true).to_h do |line|
      oid, type, ref = line.split(' ', 3)
      [ ref, [ oid, type ] ]
    end
  end
  private_class_method :local_refs

  def self.pair_for(name, root)
    sha = resolve_commit(name, root)
    sha ? [ strip_tag_prefix(name), sha ] : nil
  end
  private_class_method :pair_for

  # The local sides of a push: its refspecs' sources, else HEAD, plus every
  # branch when `all`.
  def self.tips(specs, all, root)
    sources = specs.map { |spec| spec.delete_prefix('+').split(':', 2).first.to_s }
    sources = [ 'HEAD' ] if sources.empty?
    sources << 'refs/heads/*' if all || sources.delete('')
    sources.flat_map { |src| src.include?('*') ? matching(src, root).map(&:first) : [ src ] }.uniq
  end
  private_class_method :tips

  # --follow-tags: annotated tags missing on the remote and reachable from what
  # is pushed or from anything the remote already has. git never moves one that
  # is there, forced or not.
  def self.follow_tag_pairs(tips, remote, root)
    annotated = local_refs(root).select { |ref, (_oid, type)| type == 'tag' && ref.start_with?('refs/tags/') }.keys
    return [] if annotated.empty?

    theirs = remote_refs(remote, root)
    pairs = (annotated - theirs.keys).filter_map { |ref| pair_for(ref, root) }
    return [] if pairs.empty?

    beyond = unreachable(pairs.map(&:last), tips.filter_map { |tip| resolve_any(tip, root) } + theirs.values, root)
    pairs.reject { |_name, sha| beyond.include?(sha) }
  end
  private_class_method :follow_tag_pairs

  # Those of `commits`, and their ancestors, that no tip reaches; a tip this
  # checkout does not have is ignored. [] when git cannot say, so all are checked.
  def self.unreachable(commits, tips, root)
    input = (commits + tips.map { |tip| "^#{tip}" }).uniq.join("\n")
    out, status = Open3.capture2({ 'GIT_NO_LAZY_FETCH' => '1' }, 'git', '-C', root, 'rev-list', '--ignore-missing', '--stdin', stdin_data: "#{input}\n")
    status.success? ? out.lines(chomp: true).to_set : []
  end
  private_class_method :unreachable

  def self.remote_tags(remote, root) = remote_refs(remote, root, '--tags').transform_keys { |ref| strip_tag_prefix(ref) }
  private_class_method :remote_tags

  # { ref => object } on the repository the remote pushes to; {} when it cannot
  # be read, so every candidate is checked.
  def self.remote_refs(remote, root, *only)
    remote = run_git(root, 'remote', 'get-url', '--push', remote).to_s.strip if ChangePolicy::Source.split_push?(root, remote)
    run_git(root, 'ls-remote', *only, remote).to_s.each_line(chomp: true).with_object({}) do |line, refs|
      oid, ref = line.split("\t", 2)
      refs[ref] = oid if ref && !ref.end_with?('^{}')
    end
  end
  private_class_method :remote_refs

  # `git rev-parse <name>^{commit}`, qualified under refs/tags/ unless already
  # given as a full ref, so a same-named branch is never mistaken for a tag.
  # nil on any failure (no such tag, no such repo) so callers fail open.
  def self.resolve_commit(name, root)
    name = name.to_s
    return nil if name.empty?

    ref = name.start_with?('refs/tags/') ? name : "refs/tags/#{name}"
    resolve_any(ref, root)
  end
  private_class_method :resolve_commit

  # Resolves any commit-ish (a branch, a tag, HEAD, a SHA) to the commit it
  # points at, with no refs/tags/ qualification - used for a refspec's source
  # side and `gh release create --target`, neither of which is necessarily a
  # tag itself.
  def self.resolve_any(ref, root)
    ref = ref.to_s
    return nil if ref.empty?

    out, status = Open3.capture2e('git', '-C', root, 'rev-parse', '--verify', "#{ref}^{commit}")
    status.success? ? out.strip : nil
  rescue StandardError
    nil
  end
  private_class_method :resolve_any

  def self.strip_tag_prefix(ref) = ref.start_with?('refs/tags/') ? ref.delete_prefix('refs/tags/') : ref
  private_class_method :strip_tag_prefix

  def self.flag_value(tokens, flag)
    idx = tokens.index(flag)
    idx ? tokens[idx + 1] : tokens.find { |token| token.start_with?("#{flag}=") }&.delete_prefix("#{flag}=")
  end
  private_class_method :flag_value

  def self.run_git(root, *args)
    out, status = Open3.capture2e('git', '-C', root, *args)
    status.success? ? out : nil
  rescue StandardError
    nil
  end
  private_class_method :run_git
end
