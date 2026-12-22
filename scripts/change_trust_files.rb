# frozen_string_literal: true

require 'digest'
require 'open3'
require 'pathname'
require 'shellwords'
require_relative 'path_canon'

# The repo files a command lane entry runs, folded into its trust digest
# (0.23.0). Editing a script the entry invokes changes what executes on the
# host as surely as editing the `run` string, so it needs the same approval.
#
# Covered: every token of `run` that names a file in the repo (resolved from
# the entry's working directory), plus every file matching the entry's
# `trust_paths:` globs (resolved from the repo root). Each maps to the SHA-256
# of its content. A path that leaves the repo root, or a set over the cap,
# cannot be verified: the result carries an `error` and the step never counts
# as unchanged from the base branch.
module ChangeTrustFiles
  MAX_FILES = 200
  MAX_BYTES = 5 * 1024 * 1024
  GLOB_FLAGS = File::FNM_PATHNAME | File::FNM_EXTGLOB | File::FNM_DOTMATCH

  # The files of one tree: the working tree (tracked and untracked, ignored
  # files excluded) or a commit read with git, never checked out.
  class Source
    attr_reader :root, :git_root

    def self.working_tree(root) = new(root, nil)

    def self.at_ref(root, ref, snapshot_root) = new(root, ref, snapshot_root)

    def initialize(git_root, ref, root = git_root)
      @git_root = git_root
      @ref = ref
      @root = root
    end

    def paths = @paths ||= listing.keys.to_set

    def size(rel) = listing[rel]

    # { rel => content }, a file that cannot be read left out. A symlink reads as
    # its target path, as git stores it, so the working tree and a snapshot
    # hash it the same way.
    def read_all(rels)
      return rels.to_h { |rel| [ rel, tree_read(rel) ] } unless @ref

      listing
      oids = rels.to_h { |rel| [ rel, @oids[rel] ] }.compact
      bodies = ChangeTrustFiles.blobs(@git_root, oids.values)
      oids.transform_values { |oid| bodies[oid] }.compact
    end

    # The stored target of a symlink, nil for a regular file. Filled while
    # listing.
    def link_target(rel)
      listing
      @links_found[rel]
    end

    def links
      listing
      @links_found.keys
    end

    # Submodule paths: their files are in another repo, never listed here.
    def gitlinks
      listing
      @gitlinks_found
    end

    private

    def tree_read(rel)
      full = File.join(@git_root, rel)
      File.symlink?(full) ? File.readlink(full) : File.binread(full)
    end

    def listing
      @links_found ||= {}
      @gitlinks_found ||= []
      @listing ||= @ref ? ref_listing : tree_listing
    end

    def ref_listing
      @oids = {}
      out, status = Open3.capture2('git', '-C', @git_root, 'ls-tree', '-r', '-l', '-z', @ref)
      return {} unless status.success?

      links = []
      files = out.split("\0").each_with_object({}) do |line, sizes|
        meta, rel = line.split("\t", 2)
        mode, type, oid, size = meta.split
        @gitlinks_found << rel if type == 'commit'
        next unless type == 'blob'

        sizes[rel] = size.to_i
        @oids[rel] = oid
        links << rel if mode == '120000'
      end
      bodies = ChangeTrustFiles.blobs(@git_root, @oids.values_at(*links))
      links.each { |rel| @links_found[rel] = bodies[@oids[rel]].to_s }
      files
    end

    def tree_listing
      out, status = Open3.capture2('git', '-C', @git_root, 'ls-files', '-c', '-o', '--exclude-standard', '-z')
      return {} unless status.success?

      out.split("\0").each_with_object({}) do |rel, files|
        full = File.join(@git_root, rel)
        if File.symlink?(full)
          @links_found[rel] = File.readlink(full)
          files[rel] = @links_found[rel].bytesize
        elsif File.file?(full)
          files[rel] = File.size(full)
        elsif File.directory?(full)
          @gitlinks_found << rel.chomp('/')
        end
      end
    end
  end

  # A path whose symlinks lead outside the repo.
  class Escape < StandardError; end

  module_function

  # { name => content } for each of `names` ("<ref>:<path>" or an object id)
  # that is a blob, all read through one `git cat-file --batch`. A name with a
  # line ending in it would be read as another name, so it is left out. A block is
  # given each size before the content is read, and may raise. A git that never
  # answers (not a repository) finds nothing; one that stops midway raises.
  def blobs(git_root, names)
    names = names.uniq.grep_v(/[\r\n]/)
    return {} if names.empty?

    Open3.popen2('git', '-C', git_root, 'cat-file', '--batch', err: File::NULL) do |stdin, stdout, _thread|
      stdout.binmode
      names.each_with_object({}) do |name, found|
        header = batch_header(stdin, stdout, name)
        return {} if header.nil? && name == names.first
        raise IOError, 'git cat-file ended early' unless header

        type, size = header.match(/\A\h{40,64} (\w+) (\d+)\n\z/)&.captures
        next unless size

        yield size.to_i if block_given? && type == 'blob'
        body = stdout.read(size.to_i)
        raise IOError, 'git cat-file ended early' unless body&.bytesize == size.to_i

        stdout.read(1)
        found[name] = body if type == 'blob'
      end
    end
  end

  def batch_header(stdin, stdout, name)
    stdin.puts(name)
    stdout.gets
  rescue Errno::EPIPE
    nil
  end

  # { 'files' => { rel => sha256 }, 'error' => reason or nil } for one entry.
  # `cwd` is the entry's working directory, relative to the source root.
  def cover(entry, source, cwd: '')
    error = escape_error(Array(entry['trust_paths'])) || opaque_error(entry)
    return { 'files' => {}, 'error' => error } if error

    begin
      rels = (run_files(entry['run'].to_s, source, cwd) + glob_files(Array(entry['trust_paths']), source)).uniq
    rescue Escape => e
      return { 'files' => {}, 'error' => e.message }
    end
    rels, error = follow_links(rels, source)
    error ||= cap_error(rels, source)
    return { 'files' => {}, 'error' => error } if error

    bodies = source.read_all(rels)
    { 'files' => rels.to_h { |rel| [ rel, bodies[rel] ? Digest::SHA256.hexdigest(bodies[rel]) : 'unreadable' ] }, 'error' => nil }
  end

  # Adds the in-repo target of every covered symlink, so editing the file a
  # link points at is a change too. A target outside the repo cannot be
  # verified.
  def follow_links(rels, source)
    queue = rels.dup
    covered = rels.to_set
    until queue.empty?
      rel = queue.shift
      target = link_dest(rel, source)
      next unless target

      (resolve(target, source) - covered.to_a).each do |found|
        covered << found
        queue << found
      end
    end
    [ covered.to_a.sort, nil ]
  rescue Escape => e
    [ [], e.message ]
  end

  # The repo path the symlink at `rel` points to, nil when `rel` is not a
  # link. Raises Escape when the target is outside the repo.
  def link_dest(rel, source)
    text = source.link_target(rel)
    return nil unless text

    raise Escape, "symlink #{rel} points outside the repo; refused" if text.start_with?('/')

    joined = File.join(File.dirname(rel), text)
    refuse_dotdot_after_link(joined, source)
    normalize(joined) || raise(Escape, "symlink #{rel} points outside the repo; refused")
  end

  # Constructs that pick what runs only at run time. A static parse cannot
  # see through them, so an entry using one without declaring trust_paths
  # cannot be verified and runs only once approved.
  OPAQUE = {
    'variable expansion or command substitution' => /\$/,
    'backticks' => /`/,
    'tilde expansion' => /(\A|[\s;&|(=:])~/,
    'a PATH change' => /(\A|[\s;&|(])PATH=/,
    'eval' => /(\A|[\s;&|(])eval\s/,
    'a nested shell (sh -c)' => /(\A|[\s;&|(\/])(ba|z|da|k)?sh\s+(-\w+\s+)*-\w*c\b/,
    'a glob' => /[*?\[]/
  }.freeze

  def opaque_error(entry)
    return nil unless Array(entry['trust_paths']).empty?

    reason = OPAQUE.find { |_, pattern| entry['run'].to_s.match?(pattern) }&.first
    return nil unless reason

    "run uses #{reason}, which cannot be resolved statically; declare the files it runs in trust_paths"
  end

  # Every token is tried against the entry's working directory and every
  # directory the command `cd`s or `pushd`s into, so `cd scripts && bash
  # ci.sh` covers scripts/ci.sh. A directory change that is not a literal
  # path cannot be followed, so the entry cannot be verified.
  def run_files(run, source, cwd)
    words = tokens(run)
    bases = [ cwd ] + changed_dirs(words, cwd)
    words.flat_map do |token|
      refuse_absolute_into_repo(token, source)
      bases.flat_map do |base|
        path = base.empty? ? token : File.join(base, token)
        refuse_dotdot_after_link(path, source)
        rel = normalize(path)
        next [] unless rel

        refuse_under_gitlink(rel, source)
        rel.match?(/[*?\[]/) ? glob_files([ rel ], source) : resolve(rel, source)
      end
    end.uniq
  end

  # The shell applies `..` after following a symlinked directory, so
  # collapsing it first would name the wrong file. Such a path fails closed.
  def refuse_dotdot_after_link(path, source)
    parts = path.split('/')
    last = parts.rindex('..')
    return unless last

    parts.first(last).each_index do |index|
      prefix = normalize(parts.first(index + 1).join('/'))
      next unless prefix && source.link_target(prefix)

      raise Escape, "#{path} climbs out of symlinked directory #{prefix}, which cannot be followed; refused"
    end
  end

  # The repo's own absolute path changes from one checkout to the next, so a
  # run that names a file by it cannot be tied to a repo path.
  def refuse_absolute_into_repo(token, source)
    return unless token.start_with?('/') && PathCanon.within?(token, source.git_root)

    raise Escape, "run names #{token} by absolute path; use a repo-relative path"
  end

  def refuse_under_gitlink(rel, source)
    parts = rel.split('/')
    link = source.gitlinks.find { |gitlink| parts.first(gitlink.count('/') + 1).join('/') == gitlink }
    raise Escape, "#{rel} is inside submodule #{link}, whose files cannot be verified; refused" if link
  end

  # A glob any leading part of which matches a submodule path would cover
  # files git does not list here, so it cannot be verified.
  def refuse_glob_into_gitlink(glob, source)
    parts = glob.split('/')
    deep = parts.index('**')
    link = source.gitlinks.find do |gitlink|
      (1..parts.size).any? { |count| File.fnmatch?(parts.first(count).join('/'), gitlink, GLOB_FLAGS) } ||
        (deep && File.fnmatch?(File.join(*parts.first(deep), '**', '*'), "#{gitlink}/x", GLOB_FLAGS))
    end
    raise Escape, "trust_paths entry #{glob.inspect} reaches into submodule #{link}, whose files cannot be verified; refused" if link
  end

  # Each `cd` composes with every directory reached before it, so `cd a &&
  # cd b` yields a/b. Over-matching only adds coverage.
  def changed_dirs(words, cwd)
    words.each_cons(2).each_with_object([ cwd ]) do |(verb, dir), bases|
      next unless %w[cd pushd].include?(verb)

      dir = dir.split(/[;&|()<>]/).first.to_s
      raise Escape, "run changes directory to #{dir.inspect}, which cannot be followed; refused" if dir.match?(/[$`~*?]/)

      reached = bases.filter_map { |base| normalize(base.empty? ? dir : File.join(base, dir)) }
      raise Escape, "run changes directory to #{dir.inspect}, outside the repo; refused" if reached.empty?

      bases.concat(reached - bases)
    end.drop(1)
  end

  # The listed path `rel` names once symlinked directories in its prefix are
  # followed, plus those links, so retargeting one is a change too. [] when
  # it names no listed file.
  def resolve(rel, source, depth = 0)
    refuse_under_gitlink(rel, source)
    return [ rel ] if source.paths.include?(rel)
    raise Escape, "symlink loop resolving #{rel}; refused" if depth > 40

    parts = rel.split('/')
    (1...parts.size).each do |count|
      prefix = parts.first(count).join('/')
      target = link_dest(prefix, source)
      next unless target

      found = resolve(File.join(target, *parts.drop(count)), source, depth + 1)
      return found.empty? ? [] : [ prefix, *found ]
    end
    []
  end

  # Each shell word as quoted, and its pieces with operators and quotes
  # split away, so `"a b.sh"`, `bash x.sh; true` and `sh -c "bash x.sh"` all
  # yield the script. Over-matching a token only adds coverage.
  # A word holding a nested command (`sh -c 'bash "a b.sh"'`) is split again
  # with its own quoting, a few levels deep.
  def tokens(run, depth = 0)
    words = begin
      Shellwords.split(run.gsub("\\\n", ''))
    rescue ArgumentError
      [ run ]
    end
    words.flat_map do |word|
      nested = depth < 3 && word.match?(/\s/) ? tokens(word, depth + 1) : []
      [ word, *nested, *word.split(/[;&|<>()]+/), *word.split(/[\s;&|<>()`$='"]+/) ]
    end.reject(&:empty?)
  end

  # A glob whose leading directory is a symlink also matches under the
  # link's in-repo target, and covers the link, since git lists the link and
  # the target's files but never a path through the link.
  def glob_files(globs, source)
    expanded = through_links(globs.map { |glob| glob.gsub(%r{(\A|/)(\./)+}, "\\1") }, source)
    expanded.each { |glob, _| refuse_glob_into_gitlink(glob, source) }
    links = expanded.filter_map { |_, link| link }
    links + expanded.flat_map { |glob, _| source.paths.select { |rel| File.fnmatch?(glob, rel, GLOB_FLAGS) } }
  end

  # Each directory symlink a leading part of `glob` matches, wildcards
  # included, as [the glob rewritten under the link's target, the link].
  def link_rewrites(glob, source)
    parts = glob.split('/')
    (1...parts.size).flat_map do |count|
      pattern = parts.first(count).join('/')
      source.links.select { |link| File.fnmatch?(pattern, link, GLOB_FLAGS) }.map do |link|
        [ File.join(link_dest(link, source), *parts.drop(count)), link ]
      end
    end
  end

  def through_links(globs, source)
    queue = globs.map { |glob| [ glob, nil ] }
    seen = []
    until queue.empty?
      raise Escape, "trust_paths expand through over #{MAX_FILES} symlinks; refused" if seen.size > MAX_FILES

      glob, link = queue.shift
      next if seen.any? { |done, _| done == glob }

      seen << [ glob, link ]
      queue.concat(link_rewrites(glob, source))
    end
    seen
  end

  # A repo-relative path with `.` segments removed, or nil when it is
  # absolute or climbs out of the root.
  def normalize(path)
    return nil if path.empty? || path.start_with?('/') || path.start_with?('-')

    clean = Pathname.new(path).cleanpath.to_s
    clean == '..' || clean.start_with?('../') || clean == '.' ? nil : clean
  end

  def escape_error(globs)
    bad = globs.find { |glob| !glob.is_a?(String) || glob.start_with?('/') || glob.split(%r{[/{,}]}).include?('..') }
    bad.nil? ? nil : "trust_paths entry #{bad.inspect} escapes the repo root; refused"
  end

  def cap_error(rels, source)
    return "covers #{rels.size} files, over the #{MAX_FILES}-file cap; narrow trust_paths" if rels.size > MAX_FILES

    bytes = rels.sum { |rel| source.size(rel).to_i }
    bytes > MAX_BYTES ? "covers #{bytes} bytes, over the #{MAX_BYTES}-byte cap; narrow trust_paths" : nil
  end

  # The covered files whose content differs between two coverings, a file
  # present on one side only included.
  def changed(head, base)
    head ||= {}
    base ||= {}
    (head.keys | base.keys).reject { |rel| head[rel] == base[rel] }.sort
  end
end
