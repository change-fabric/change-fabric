# frozen_string_literal: true

require 'open3'
require_relative 'ctx_paths'

# The user-local, never-committed lists of sensitive terms (one per line, '#'
# comments and blanks ignored). Shared by the client-name guard hook, cf:roast
# and the other outbound-text scanners. Two scopes, both outside any project:
#
#   ~/.claude/cf/sensitive_terms.txt          global, applies everywhere
#   ~/.claude/cf/sensitive_terms.d/<key>.txt  one project's list, <key> being
#                                             the project's absolute path with
#                                             slashes turned to dashes (the
#                                             same key .ctx uses)
#
# A project's effective list is the global list plus its own file, so a client
# name is only enforced in the project that asked for it. CF_SENSITIVE_TERMS_FILE
# replaces both with that one file. Either file may be absent (nothing to
# match); any other read error raises.
module SensitiveTerms
  module_function

  def global_path = File.join(Dir.home, '.claude', 'cf', 'sensitive_terms.txt')

  def project_dir = File.join(Dir.home, '.claude', 'cf', 'sensitive_terms.d')

  # The global list, or the CF_SENSITIVE_TERMS_FILE override.
  def path = ENV['CF_SENSITIVE_TERMS_FILE'] || global_path

  # The project a scan belongs to: an explicit directory, else the git
  # toplevel of cwd, else cwd. A linked git worktree resolves to the main
  # checkout, so a branch worktree shares its repo's list.
  def project_root(project = nil, cwd: Dir.pwd)
    return real(project) if project

    git_root(cwd) || real(cwd)
  end

  def project_path(project = nil, cwd: Dir.pwd, dir: project_dir)
    File.join(dir, "#{CtxPaths.dashed(project_root(project, cwd: cwd))}.txt")
  end

  # With a terms_path, exactly that file. Otherwise the override file alone
  # when CF_SENSITIVE_TERMS_FILE is set, else global plus the project's file.
  def load(terms_path = nil, project: nil, cwd: Dir.pwd)
    return read(terms_path) if terms_path
    return read(ENV['CF_SENSITIVE_TERMS_FILE']) if ENV['CF_SENSITIVE_TERMS_FILE']

    (read(global_path) + read(project_path(project, cwd: cwd))).uniq
  end

  def read(file)
    File.readlines(file).map(&:strip).reject { |line| line.empty? || line.start_with?('#') }
  rescue Errno::ENOENT, Errno::ENOTDIR
    []
  end

  def git_root(cwd)
    out, status = Open3.capture2('git', '-C', cwd.to_s, 'rev-parse', '--path-format=absolute', '--show-toplevel', '--git-common-dir',
                                 err: File::NULL)
    return nil unless status.success?

    top, common = out.lines.map(&:strip)
    return real(File.dirname(common)) if common && File.basename(common) == '.git'

    real(top)
  rescue SystemCallError
    nil
  end

  def real(dir)
    File.realpath(File.expand_path(dir.to_s))
  rescue SystemCallError
    File.expand_path(dir.to_s)
  end

  # The terms (case-insensitive) that occur in any of the given texts. A term
  # must start at a left word boundary (not preceded by a letter or digit), so
  # a term buried inside a hash or a longer word does not match, while a term
  # used as a hostname prefix (term-staging, termstaging.org) still does. A
  # literal escape (backslash n, r, or t, as in JSON or a shell string) also
  # counts as a boundary, so serialized text cannot hide a term at line start.
  def matched(texts, terms)
    joined = Array(texts).join("\n")
    terms.select { |term| joined.match?(/(?:(?<![A-Za-z0-9])|(?<=\\[nrt]))#{Regexp.escape(term)}/i) }
  end

  # Every String inside a nested Hash/Array, so structured input is scanned as
  # its decoded values rather than as escaped serialized text.
  def strings(value)
    case value
    when String then [ value ]
    when Array  then value.flat_map { |v| strings(v) }
    when Hash   then value.flat_map { |k, v| [ *strings(k), *strings(v) ] }
    else []
    end
  end
end
