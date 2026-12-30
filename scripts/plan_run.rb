#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'securerandom'
require 'shellwords'
require_relative 'cf_ruby_path'
require_relative 'cf_state'
require_relative 'ctx_paths'
require_relative 'plan_check'
require_relative 'plan_layout'
require_relative 'plan_paths'
require_relative 'plan_seal'
require_relative 'skill_compiler'

# The `cf plan` verbs: a read-only check of a saved plan against its record,
# the yes a person types in their own terminal, the two marks cf:plan makes
# (begin and land), and the mechanical half of --refresh. Plan files are only
# ever read as text here; nothing in them is run.
class PlanRun
  CODE_ALPHABET = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'
  CODE_LENGTH = 6
  CODE_SECONDS = 15 * 60
  OLD_DAYS = 14
  DRIVE_LINE = /^\/\/ ===== ENGINE/
  LAUNCHER_MARKER = '# change-fabric managed launcher'
  SHOWN = 80
  SHOWN_LINE = 200
  # A file above this is compared by size and time in a refresh, not by bytes.
  HASHED_BYTES = 10 * 1024 * 1024
  # The PlanCheck lines that report nothing wrong.
  PASSING = /: (?:present\z|no |\d+\/\d+ characters OK|story valid|type attribute|tagged |deferred \(|response present|resource gate present)| present\z|pending, not drawn/
  # What cf:brainstorm writes, and so all a folder may hold when a plan begins.
  BRAINSTORM = %r{\A(?:brainstorm(?:-[a-z0-9-]+)?\.md|(?:[a-z0-9-]+-)?roast(?:-[a-z0-9-]+)?/(?:brainstorm/)?[^/]+\.(?:md|json|jsonl))\z}

  # A verdict that stops a verb: exit 1 with a reason from the plan's table.
  class Stop < StandardError
    attr_reader :reason, :fix, :lines

    def initialize(reason, message, fix:, lines: nil)
      @reason = reason
      @fix = fix
      @lines = lines
      super(message)
    end
  end

  Plan = Data.define(:area, :slug, :dir, :files, :snapshot, :record, :notices)

  def self.clean(text, max = SHOWN)
    text.to_s.dup.force_encoding(Encoding::UTF_8).scrub.gsub(/[\p{Cc}\p{Cf}]/, '')[0, max]
  end

  attr_reader :store

  def initialize(store: nil, clock: -> { Time.now.utc }, code: nil, suffix: nil)
    @clock = clock
    @store = store || PlanSeal.new(clock: clock)
    @suffix = suffix || -> { SecureRandom.hex(4) }
    @code = code || -> { Array.new(CODE_LENGTH) { CODE_ALPHABET[SecureRandom.random_number(CODE_ALPHABET.size)] }.join }
  end

  def check(area, slug, host:, session:)
    plan = load_plan(area, slug, host:, session:)
    age = age_days(plan.dir)
    result = { ref: "#{area}/#{slug}", digest: plan.snapshot.digest, files: plan.files.keys.sort,
               age_days: age, notices: notices(age) + plan.notices }
    approval = plan.record&.fetch('approval')
    return [ 0, { ok: true, **result, approved: approval.slice('how', 'at') } ] if approved?(plan)

    changed = changed_since(plan)
    [ 3, { ok: false, reason: 'asks', status: changed.empty? ? 'asks' : 'changed', **result,
           changed: changed.map { |rel| self.class.clean(rel) },
           approve: approve_command(area, slug, host:, session:) } ]
  ensure
    store.discard(plan.snapshot.path) if plan
  end

  # The terminal yes. The caller has already established that a person is at
  # the keyboard; this shows the snapshot, asks for the code and seals exactly
  # what it showed.
  def approve(area, slug, host:, session:, input:, out:)
    plan = load_plan(area, slug, host:, session:)
    if approved?(plan)
      out.puts "Already approved: #{area}/#{slug} has not changed since its yes."
      return 0
    end

    code = @code.call
    issued = @clock.call
    out.puts screen(plan)
    out.print "\nType #{code} to approve this exact plan, or press Return to stop: "
    out.flush
    confirm(input.gets.to_s.strip, code, issued)
    unless current_digest(plan.dir) == plan.snapshot.digest
      raise Stop.new('moved', 'the plan folder changed while you were reading, so nothing was recorded',
                     fix: approve_command(area, slug, host:, session:))
    end

    record_yes(plan, host:, session:)
    out.puts "\nApproved #{area}/#{slug} as #{plan.snapshot.digest[0, 12]}."
    0
  ensure
    store.discard(plan.snapshot.path) if plan
  end

  # Notes that this session starts a new plan in an empty folder. It is the only
  # thing that later lets a landing approve, and it approves nothing itself.
  def begin_plan(area, slug, host:, session:)
    unless session
      raise Stop.new('no_session', 'there is no session to note this under', fix: 'pass --host and --session')
    end

    dir = PlanPaths.plan_dir(area, slug)
    found!(dir)
    store.with_lock do
      record = read_record(area, slug, host:, session:)
      mine = record&.dig('started', 'session') == session
      if record && !mine
        raise Stop.new('has_record', "#{area}/#{slug} already has a record",
                       fix: 'go on planning; the first --run will ask once')
      end

      extra = not_brainstorm(dir)
      unless extra.empty?
        store.write_record(area, slug, started: nil) if mine
        raise Stop.new('has_files', 'the folder already holds plan files', lines: extra,
                                    fix: 'go on planning; the first --run will ask once')
      end
      next [ 0, { ok: true, already: true } ] if mine

      store.write_record(area, slug, approval: nil, landing: nil, started: { session:, at: store.now })
      [ 0, { ok: true } ]
    end
  end

  # Seals the folder. It approves only a plan this session began and that never
  # landed or was approved, with no judge marker and nobody away.
  def land(area, slug, host:, session:)
    plan = snapshot_plan(area, slug)
    approved, why = store.with_lock { record_landing(plan, host:, session:) }
    run, out_dir = start_run(plan, session:, started_by: 'landing')
    files = plan.files.sort.map { |rel, bytes| { path: rel, bytes: bytes.bytesize } }
    args = { planPath: tilde(File.join(store.folder(plan.snapshot.digest), 'plan.md')),
             outDir: tilde(out_dir), liveDirs: [ tilde(plan.dir) ], pulseSession: session }.compact
    [ 0, { ok: true, digest: plan.snapshot.digest, files:, approved:, why:, run:, args: }.compact ]
  ensure
    store.discard(plan.snapshot.path) if plan
  end

  # Backs up workflow.js and notes what the rewrite has to leave alone. An
  # unfinished refresh keeps the script it started from, so a second begin
  # cannot take a half-rewritten file as the original. That file may also hold
  # the person's own edits, so it gets a backup of its own (`current_backup`).
  def refresh_begin(area, slug, host:, session:)
    present!(session, host)
    dir, files = refresh_files(area, slug)
    read_record(area, slug, host:, session:)
    planning_files!(dir, files)
    scripts, others = outside(dir, files)
    problems = refresh_problems(area, slug, dir, files)
    return [ 0, { ok: true, needed: false } ] if problems.empty? && scripts.empty?

    current = back_up(area, slug, files.fetch('workflow.js'))
    state, changed = resume_refresh(area, slug, dir, files) || [ new_refresh(area, slug, dir, files), nil ]
    [ 0, { ok: true, needed: true, problems:,
           candidates: (scripts + others).map { |file| { path: self.class.clean(file.path), script: file.script } },
           titles: state['titles'].map { |title| self.class.clean(title, SHOWN_LINE) },
           workflow: tilde(File.join(dir, 'workflow.js')),
           backup: tilde(backup_path(area, slug, state['workflow'])),
           current_backup: (tilde(backup_path(area, slug, current)) unless current == state['workflow']),
           changed: changed&.map { |rel| self.class.clean(rel) } }.compact ]
  end

  # Copies files the run reads into inputs/, keeping the relative path. The
  # originals stay. Every name is tested before anything is written.
  def refresh_copy(area, slug, paths, host:, session:)
    present!(session, host)
    state = refresh_state!(area, slug)
    dir = PlanPaths.plan_dir(area, slug)
    found!(dir)
    copies = paths.uniq.map { |rel| copyable(dir, rel) }
    copies.each { |rel, to, bytes, mode| put_input(dir, rel, to, bytes, mode) }
    state['copied'] = state['copied'].merge(copies.to_h { |rel, to, _, _| [ rel, to ] })
    save_refresh(area, slug, state)
    [ 0, { ok: true, copied: copies.map { |rel, to, bytes, _| { from: rel, to:, bytes: bytes.bytesize } },
           inputs: state['copied'] } ]
  end

  # Holds the rewrite to what a refresh may change, then shows it. It records
  # no approval; it only takes away the two marks that could start the plan.
  def refresh_finish(area, slug, host:, session:, out:)
    state = refresh_state!(area, slug)
    dir = PlanPaths.plan_dir(area, slug)
    found!(dir)
    backup = backup_path(area, slug, state['workflow'])
    restore = "cp #{shell_path(backup)} #{shell_path(File.join(dir, 'workflow.js'))}"
    unless File.file?(backup) && Digest::SHA256.file(backup).hexdigest == state['workflow']
      raise Stop.new('backup_changed', 'the backup is missing or no longer holds the old workflow.js',
                     fix: "look in #{tilde(File.dirname(backup))}")
    end

    checked = true
    added = only_allowed_changes!(state, folder_listing(dir))
    plan = snapshot_plan(area, slug)
    same_planning_files!(state, PlanLayout.shas(plan.files))
    same_titles!(state['titles'], PlanLayout.phase_titles(plan.files.fetch('workflow.js')))
    store.with_lock do
      store.write_record(area, slug, landing: nil, started: nil) if read_record(area, slug, host:, session:)
    end
    out.puts diff(backup, File.join(plan.snapshot.path, 'workflow.js'), labels: %w[before after])
    out.puts copied_lines(dir, state['copied'], added)
    out.puts "\nTo undo: #{restore}"
    out.puts "To approve, in a separate terminal: #{approve_command(area, slug, host:, session:)}"
    FileUtils.rm_f(refresh_path(area, slug))
    0
  rescue Stop => e
    # Every refusal past the backup check says how to go back.
    raise if !checked || e.reason == 'backup_changed'

    raise Stop.new(e.reason, e.message, fix: "#{e.fix}; to undo: #{restore}", lines: e.lines)
  ensure
    store.discard(plan.snapshot.path) if plan
  end

  def approve_command(area, slug, host:, session:)
    flags = session ? [ '--host', host, '--session', session ] : []
    words = [ 'approve', "#{area}/#{slug}", *flags ].map { |word| Shellwords.escape(word) }.join(' ')
    return "cf plan #{words}" if managed_launcher?

    "#{Shellwords.escape(ruby_path)} ~/.claude/cf/bin/plan_run.rb #{words}"
  end

  private

  def present!(session, host)
    return unless session && !active?(host, session)

    raise Stop.new('away', 'that session is away, so no plan is refreshed', fix: 'run /cf:active there first')
  end

  # The listed files, after the refusals a refresh cannot get past.
  def refresh_files(area, slug)
    dir = PlanPaths.plan_dir(area, slug)
    found!(dir)
    files = PlanLayout.read(dir)
    drive!(files)
    [ dir, files ]
  rescue PlanLayout::Refused => e
    raise refusal(e)
  end

  # plan.md and goal.md stay byte for byte, so what fails in them ends here.
  def planning_files!(dir, files)
    snapshot = store.snapshot(files)
    result = PlanCheck.run(*%w[goal.md plan.md].map { |name| File.join(snapshot.path, name) })
    lines = shown_lines(result, snapshot, dir)
    unless result.ok?
      raise Stop.new('incomplete', 'the plan text does not pass plan_check, and a refresh never edits it',
                     fix: 'fix what the lines name, then refresh', lines:)
    end
    return if files.key?('workflow.js')

    raise Stop.new('incomplete', 'there is no workflow.js to refresh', fix: 'plan it again with /cf:plan')
  rescue ArgumentError, EncodingError
    incomplete!([ 'a plan file is not valid UTF-8 text' ])
  ensure
    store.discard(snapshot.path) if snapshot
  end

  def shown_lines(result, snapshot, dir)
    result.lines.reject { |line| line.match?(PASSING) }
          .map { |line| self.class.clean(line.gsub(snapshot.path, tilde(dir)), SHOWN_LINE) }
  end

  def outside(dir, files)
    workflow = files.fetch('workflow.js')
    texts = [ workflow, files.fetch('plan.md') ]
    PlanLayout.outside_files(dir, texts, PlanLayout.inputs_map(workflow) || {}).partition(&:script)
  end

  # Everything wrong with workflow.js at once, for the agent that rewrites it.
  def refresh_problems(area, slug, dir, files)
    snapshot = store.snapshot(files)
    paths = %w[goal.md plan.md workflow.js].map { |name| File.join(snapshot.path, name) }
    result = PlanCheck.run(*paths)
    contract = PlanLayout.workflow_problems(files.fetch('workflow.js'), refs: own_refs(area, slug), files: files.keys)
    (result.ok? ? [] : shown_lines(result, snapshot, dir)) + contract
  rescue ArgumentError, EncodingError
    [ 'workflow.js is not valid UTF-8 text' ]
  ensure
    store.discard(snapshot.path) if snapshot
  end

  def run_folder(area, slug) = File.join(CtxPaths.expected_home, '.claude', 'cf', 'plan-runs', area, slug)

  def refresh_path(area, slug) = File.join(run_folder(area, slug), 'refresh.json')

  def backup_path(area, slug, sha) = File.join(run_folder(area, slug), 'backups', "workflow-#{sha[0, 12]}.js")

  def refresh_state(area, slug)
    state = JSON.parse(File.read(refresh_path(area, slug), encoding: Encoding::UTF_8))
    state if state.is_a?(Hash) && state['workflow'].to_s.match?(PlanSeal::HEX) &&
             state.values_at('files', 'copied').all?(Hash) && state['titles'].is_a?(Array)
  rescue Errno::ENOENT, JSON::ParserError, EncodingError
    nil
  end

  def refresh_state!(area, slug)
    refresh_state(area, slug) ||
      raise(Stop.new('no_refresh', 'no refresh of this plan is under way',
                     fix: "cf plan refresh-begin #{area}/#{slug}"))
  end

  # The unfinished refresh and what else changed since it began, or nil when
  # plan.md or goal.md has been edited. The folder is listed again, since days
  # may have passed; files new under inputs/ stay out, so finish still names them.
  def resume_refresh(area, slug, dir, files)
    state = refresh_state(area, slug)
    return unless state && File.file?(backup_path(area, slug, state['workflow']))

    before = state['files']
    now = PlanLayout.shas(files)
    return unless %w[plan.md goal.md].all? { |name| before[name] == now[name] }

    listing = folder_listing(dir).reject { |rel, _| rel.start_with?('inputs/') && !before.key?(rel) }
    changed = (before.keys | listing.keys).reject { |rel| before[rel] == listing[rel] } - [ 'workflow.js' ]
    state['files'] = listing
    save_refresh(area, slug, state)
    [ state, changed.sort ]
  end

  def new_refresh(area, slug, dir, files)
    workflow = files.fetch('workflow.js')
    state = { 'workflow' => Digest::SHA256.hexdigest(workflow), 'titles' => PlanLayout.phase_titles(workflow),
              'files' => folder_listing(dir), 'copied' => {} }
    save_refresh(area, slug, state)
    state
  end

  # Returns the digest the backup is named by. It never replaces a file.
  def back_up(area, slug, bytes)
    sha = Digest::SHA256.hexdigest(bytes)
    path = backup_path(area, slug, sha)
    FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
    File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.binmode.write(bytes) }
    sha
  rescue Errno::EEXIST
    return sha if File.lstat(path).file? && File.binread(path) == bytes.b

    raise Stop.new('backup_taken', "#{tilde(path)} already holds something else", fix: 'move it aside')
  end

  def save_refresh(area, slug, state)
    path = refresh_path(area, slug)
    FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
    temp = "#{path}.#{SecureRandom.hex(8)}.tmp"
    File.open(temp, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(JSON.generate(state)) }
    File.rename(temp, path)
  end

  # { relative path => what it holds } for the whole folder. Dot names are
  # never part of a plan.
  def folder_listing(dir)
    listing = {}
    pending = [ ''.b ]
    until pending.empty?
      prefix = pending.pop
      Dir.children(File.join(dir.b, prefix), encoding: Encoding::BINARY).each do |name|
        next if name.start_with?('.')

        rel = "#{prefix}#{name}"
        path = File.join(dir.b, rel)
        stat = File.lstat(path)
        next pending << "#{rel}/" if stat.directory?

        listing[PlanLayout.utf8(rel)] = holds(path, stat)
      end
    end
    listing
  end

  def holds(path, stat)
    return "link #{PlanLayout.utf8(File.readlink(path))}" if stat.symlink?
    return 'special' unless stat.file?
    return "#{stat.size} bytes, #{stat.mtime.to_r}" if stat.size > HASHED_BYTES

    Digest::SHA256.file(path).hexdigest
  end

  def same_planning_files!(state, now)
    changed = %w[plan.md goal.md].reject { |name| state['files'][name] == now[name] }
    return if changed.empty?

    raise Stop.new('plan_changed', "#{changed.join(' and ')} changed, and a refresh never edits it",
                   fix: "put #{changed.join(' and ')} back", lines: changed)
  end

  # Returns the files added under inputs/.
  def only_allowed_changes!(state, now)
    before = state['files']
    same_planning_files!(state, now)
    added = (now.keys - before.keys).select { |rel| rel.start_with?('inputs/') && !now[rel].match?(/\A(?:link |special\z)/) }
    other = (before.keys | now.keys).reject { |rel| before[rel] == now[rel] } - added - [ 'workflow.js' ]
    return added.sort if other.empty?

    raise Stop.new('folder_changed', 'something other than workflow.js and new files under inputs/ changed',
                   fix: 'put these files back', lines: other.sort.map { |rel| self.class.clean(rel) })
  end

  # A refresh may add the two gate phases around the plan's own, nothing else.
  def same_titles!(old, new)
    own = new.dup
    own.shift if own.first == 'Resource floors' && old.first != 'Resource floors'
    own.pop if own.last == 'Verify' && old.last != 'Verify'
    return if own == old

    shown = ->(titles) { titles.map { |title| self.class.clean(title) }.join(' | ') }
    raise Stop.new('titles_changed', 'the phase titles are not the ones the old workflow.js had',
                   fix: 'keep every title and its order',
                   lines: [ "before: #{shown.call(old)}", "after: #{shown.call(new)}" ])
  end

  def copyable(dir, rel)
    shown = self.class.clean(rel, SHOWN_LINE)
    refuse = ->(why) { raise Stop.new('bad_path', "#{shown} #{why}", fix: 'name a regular file inside the plan') }
    to = "inputs/#{rel}"
    # Testing the new name covers `..`, dot names, an absolute path and the length.
    refuse.call('is not a plain relative path inside the plan folder') unless PlanLayout.safe?(to)
    refuse.call('is already part of the plan') if PlanLayout.listed?(rel)

    path = File.join(dir, rel)
    refuse.call('is reached through a link or is a link') if linked?(dir, rel)
    refuse.call('is not a regular file') unless File.file?(path)
    refuse.call('is too big for a plan') if File.size(path) > PlanLayout::MAX_BYTES
    bytes = File.open(path, File::RDONLY | File::NOFOLLOW) { |file| file.binmode.read }
    taken!(dir, to, bytes)
    [ rel, to, bytes, File.stat(path).mode & 0o777 ]
  end

  def linked?(dir, rel)
    parts = rel.split('/')
    (1..parts.size).any? { |count| File.symlink?(File.join(dir, *parts.first(count))) }
  end

  # True when `to` already holds these bytes. Anything else there is refused.
  def taken!(dir, to, bytes)
    path = File.join(dir, to)
    return false unless linked?(dir, to) || File.exist?(path)
    return true if !linked?(dir, to) && File.file?(path) && File.binread(path) == bytes

    raise Stop.new('name_taken', "#{to} already holds something else", fix: 'move it aside; nothing is overwritten')
  end

  def put_input(dir, rel, to, bytes, mode)
    return if taken!(dir, to, bytes)

    path = File.join(dir, to)
    FileUtils.mkdir_p(File.dirname(path))
    File.open(path, File::WRONLY | File::CREAT | File::EXCL, mode | 0o600) { |file| file.binmode.write(bytes) }
  rescue Errno::EEXIST, Errno::ENOTDIR
    raise Stop.new('name_taken', "#{to} cannot be written for #{rel}", fix: 'move it aside; nothing is overwritten')
  end

  def copied_lines(dir, copied, added)
    from = copied.invert
    return [ '', 'No files were copied into inputs/.' ] if added.empty?

    [ '', 'New under inputs/:' ] + added.map do |to|
      source = from[to] ? "copied from #{from[to]}" : 'not copied by refresh-copy; read it before the yes'
      "  #{self.class.clean(to, SHOWN_LINE)}  #{File.size(File.join(dir, to))} bytes, #{source}"
    end
  end

  def shell_path(path)
    short = tilde(path)
    short.start_with?('~/') ? "~/#{Shellwords.escape(short.delete_prefix('~/'))}" : Shellwords.escape(short)
  end

  def managed_launcher?
    path = File.join(CtxPaths.expected_home, '.local', 'bin', 'cf')
    File.file?(path) && File.binread(path).include?(LAUNCHER_MARKER)
  end

  # A printed hint, written nowhere, so a Ruby with no stable link still works.
  def ruby_path
    CfRubyPath.current
  rescue CfRubyPath::UnstableInterpreter
    RbConfig.ruby
  end

  # Reads the folder once, then tests the snapshot of those bytes: every test
  # but the record's. The caller discards the snapshot.
  def snapshot_plan(area, slug)
    dir = PlanPaths.plan_dir(area, slug)
    found!(dir)
    files = PlanLayout.read(dir)
    drive!(files)
    snapshot = store.snapshot(files)
    complete!(area, slug, dir, snapshot, files)
    notices = sealable!(area, slug, dir, files)
    done = true
    Plan.new(area:, slug:, dir:, files:, snapshot:, record: nil, notices:)
  rescue PlanLayout::Refused => e
    raise refusal(e)
  rescue SystemCallError => e
    raise Stop.new('incomplete', self.class.clean(e.message, SHOWN_LINE), fix: "make #{dir} readable")
  ensure
    store.discard(snapshot.path) if snapshot && !done
  end

  def load_plan(area, slug, host:, session:)
    plan = snapshot_plan(area, slug)
    loaded = plan.with(record: read_record(area, slug, host:, session:))
  ensure
    store.discard(plan.snapshot.path) if plan && !loaded
  end

  # The contract a sealed run depends on, then the scripts left outside the
  # seal. Returns the notices that do not block.
  def sealable!(area, slug, dir, files)
    workflow = files.fetch('workflow.js')
    problems = PlanLayout.workflow_problems(workflow, refs: own_refs(area, slug), files: files.keys)
    needs_refresh!(area, slug, problems) unless problems.empty?

    texts = [ workflow, files.fetch('plan.md') ]
    scripts, others = PlanLayout.outside_files(dir, texts, PlanLayout.inputs_map(workflow)).partition(&:script)
    unless scripts.empty?
      raise Stop.new('unsealed_script', 'the plan uses scripts that are outside its file list',
                     fix: refresh_command(area, slug), lines: scripts.map { |file| self.class.clean(file.path) })
    end

    others.map { |file| "#{self.class.clean(file.path)} is named by the plan and is not part of it" } +
      other_plans(area, slug, texts)
  end

  # A damaged record is refused later; here it only means no second name.
  def own_refs(area, slug)
    exported = store.record(area, slug)&.dig('origin', 'ref')
    [ "#{area}/#{slug}", exported ].grep(String).reject(&:empty?)
  rescue PlanLayout::Refused
    [ "#{area}/#{slug}" ]
  end

  def other_plans(area, slug, texts)
    roots = [ PlanPaths.root, tilde(PlanPaths.root), '~/.claude/cf/plans' ].uniq
    pattern = %r{(?:#{Regexp.union(roots).source})/([a-z0-9-]+/[a-z0-9-]+)}
    named = texts.flat_map { |text| PlanLayout.utf8(text).scan(pattern).flatten }.uniq
    (named - [ "#{area}/#{slug}" ]).map { |ref| "the plan names another plan's folder (#{ref}), which is not sealed" }
  end

  def refresh_command(area, slug) = "/cf:plan --refresh #{area}/#{slug}"

  def needs_refresh!(area, slug, lines)
    raise Stop.new('needs_refresh', 'workflow.js cannot run from a sealed copy',
                   fix: refresh_command(area, slug), lines:)
  end

  # Step 2 to 4 of a landing, inside the store lock.
  def record_landing(plan, host:, session:)
    record = read_record(plan.area, plan.slug, host:, session:)
    if record&.dig('origin', 'kind') == 'import'
      raise Stop.new('imported', 'This plan was imported.',
                     fix: "approve it with: #{approve_command(plan.area, plan.slug, host:, session:)}")
    end

    store.seal(plan.snapshot)
    why = unapproved_reason(plan, record, host:, session:)
    fields = { started: nil, landing: session && { digest: plan.snapshot.digest, session: } }
    fields[:approval] = approval_of(plan, how: 'landed', host:, session:) unless why
    data = store.write_record(plan.area, plan.slug, **fields)
    approved = approved?(plan.with(record: data))
    [ approved, (why unless approved) ]
  rescue PlanLayout::Refused => e
    raise refusal(e)
  end

  def unapproved_reason(plan, record, host:, session:)
    return 'no_session' unless session
    return 'not_begun' unless record&.dig('started', 'session') == session
    return 'judged' if PlanLayout.judged?(plan.files.fetch('plan.md'))

    'away' unless active?(host, session)
  end

  # A state that cannot be read counts as away.
  def active?(host, session)
    CfState.new(host:, project: Dir.pwd, session_id: session).read['availability'] != 'away'
  rescue JSON::ParserError, SystemCallError
    false
  end

  # A new output folder for one run, with what was launched beside it.
  def start_run(plan, session:, started_by:)
    runs = File.join(CtxPaths.expected_home, '.claude', 'cf', 'plan-runs', plan.area, plan.slug, 'runs')
    FileUtils.mkdir_p(runs, mode: 0o700)
    at = @clock.call.utc
    begin
      run = "#{at.strftime('%Y%m%dT%H%M%SZ')}-#{plan.snapshot.digest[0, 8]}-#{@suffix.call}"
      Dir.mkdir(File.join(runs, run), 0o700)
    rescue Errno::EEXIST
      retry
    end
    body = { digest: plan.snapshot.digest, session:, at: at.iso8601, started_by: }
    File.open(File.join(runs, "#{run}.json"), File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
      file.write("#{JSON.generate(body)}\n")
    end
    [ run, File.join(runs, run) ]
  end

  # Everything in the folder that cf:brainstorm did not write. Dot names are
  # skipped; a link or a special file counts.
  def not_brainstorm(dir)
    extra = []
    pending = [ ''.b ]
    until pending.empty?
      prefix = pending.pop
      Dir.children(File.join(dir.b, prefix), encoding: Encoding::BINARY).each do |name|
        next if name.start_with?('.')

        rel = "#{prefix}#{name}"
        stat = File.lstat(File.join(dir.b, rel))
        next pending << "#{rel}/" if stat.directory?

        shown = PlanLayout.utf8(rel)
        extra << self.class.clean(shown) unless stat.file? && BRAINSTORM.match?(shown)
      end
    end
    extra.sort
  end

  def found!(dir)
    [ File.dirname(dir), dir ].each do |folder|
      next unless File.symlink?(folder)

      raise Stop.new('link', "#{tilde(folder)} is a link", fix: "replace #{tilde(folder)} with a real folder")
    end
    return if File.directory?(dir)

    raise Stop.new('missing', "there is no plan folder at #{tilde(dir)}",
                   fix: "look in #{tilde(PlanPaths.root)}")
  end

  def drive!(files)
    return unless files['workflow.js']&.match?(DRIVE_LINE)

    raise Stop.new('drive_plan', 'this plan was written by cf:drive thorough',
                   fix: 'use the handoff cf:drive thorough printed')
  end

  # The one place that tells "needs a refresh" from "incomplete": a plan whose
  # only failure is the resource gate is fixed by a refresh.
  def complete!(area, slug, dir, snapshot, files)
    paths = %w[goal.md plan.md workflow.js].map { |name| File.join(snapshot.path, name) }
    result = PlanCheck.run(*paths)
    return if result.ok?

    lines = result.lines.map { |line| self.class.clean(line.gsub(snapshot.path, tilde(dir)), SHOWN_LINE) }
    incomplete!(lines) unless PlanCheck.run(*paths, gate: false).ok?

    contract = PlanLayout.workflow_problems(files.fetch('workflow.js'), refs: own_refs(area, slug), files: files.keys)
    needs_refresh!(area, slug, lines.grep(/resource gate/) + contract)
  rescue ArgumentError, EncodingError
    incomplete!([ 'a plan file is not valid UTF-8 text' ])
  end

  def incomplete!(lines)
    raise Stop.new('incomplete', 'the plan does not pass plan_check', fix: 'fix what the lines name', lines:)
  end

  def read_record(area, slug, host:, session:)
    store.record(area, slug)
  rescue PlanLayout::Refused => e
    raise Stop.new(e.reason, e.message,
                   fix: "a person moves #{tilde(e.path)} aside, then runs: " \
                        "#{approve_command(area, slug, host:, session:)}")
  end

  def refusal(error)
    shown = self.class.clean(error.path, SHOWN_LINE)
    fix = { 'link' => "replace #{shown} with a real file or folder",
            'too_big' => 'move run output out of the folder',
            'name' => 'rename or remove it', 'special' => 'rename or remove it' }
          .fetch(error.reason) { "move #{shown} aside" }
    Stop.new(error.reason, self.class.clean(error.message, SHOWN_LINE), fix:)
  end

  def approved?(plan)
    approval = plan.record&.fetch('approval')
    !approval.nil? && approval['digest'] == plan.snapshot.digest && approval['layout'] == PlanLayout::LAYOUT
  end

  # The text the person, or else the landing, last stood behind.
  def earlier(record)
    record && (record['approval'] || record['landing'])
  end

  def earlier_files(record)
    return record['approval']['files'] if record['approval']

    sealed = store.verify(record['landing']['digest'])
    Dir.glob('**/*', base: sealed).select { |rel| File.file?(File.join(sealed, rel)) }
       .to_h { |rel| [ rel, Digest::SHA256.file(File.join(sealed, rel)).hexdigest ] }
  rescue PlanLayout::Refused
    nil
  end

  def changed_since(plan)
    before = earlier(plan.record) && earlier_files(plan.record)
    return [] unless before

    now = PlanLayout.shas(plan.files)
    (before.keys | now.keys).reject { |rel| before[rel] == now[rel] }.sort
  end

  def age_days(dir)
    ((@clock.call - File.mtime(File.join(dir, 'plan.md'))) / 86_400).floor
  end

  def notices(age)
    age >= OLD_DAYS ? [ "plan.md last changed #{age} days ago; check that it still fits the code" ] : []
  end

  def screen(plan)
    total = plan.files.values.sum(&:bytesize)
    titles = PlanLayout.phase_titles(plan.files.fetch('workflow.js'))
    lines = [ "Plan       #{plan.area}/#{plan.slug}",
              "Came from  #{came_from(plan.record)}",
              "Folder     #{self.class.clean(tilde(plan.dir), SHOWN_LINE)}",
              "Files      #{plan.files.size} files, #{size(total)}" ]
    lines.concat(file_lines(plan.files))
    lines << 'Phases     read as text; nothing has been run'
    lines.concat((titles.empty? ? [ '(none found)' ] : titles).map { |title| "             #{self.class.clean(title)}" })
    lines.concat(change_lines(plan))
    lines.push('', 'To read any file in full, open the folder above.', '',
               'A saved plan is trusted code. It can read your files, use your credentials and',
               'reach the network with your permissions. A yes trusts these exact files. Any',
               'later change asks again.')
    lines
  end

  def file_lines(files)
    width = files.keys.map(&:size).max
    files.sort.map do |rel, bytes|
      "             #{self.class.clean(rel).ljust(width)}  #{size(bytes.bytesize).rjust(6)}  " \
        "#{Digest::SHA256.hexdigest(bytes)[0, 8]}"
    end
  end

  def size(bytes) = "#{(bytes / 1024.0).ceil} KB"

  def came_from(record)
    return 'no record on this Mac' unless record

    approval = record['approval']
    return 'made here, never approved' unless approval

    date = self.class.clean(approval['at'][0, 10])
    return "changed since you approved it on #{date}" unless approval['how'] == 'landed'

    "changed since it was landed here on #{date}, which was not a yes from you"
  end

  # Only when an earlier sealed copy exists and still verifies.
  def change_lines(plan)
    last = earlier(plan.record)
    return [] unless last

    sealed = store.verify(last['digest'])
    changed = changed_since(plan)
    return [] if changed.empty?

    [ "Changed    #{changed.map { |rel| self.class.clean(rel) }.join(', ')} (diff below)",
      *diff(sealed, plan.snapshot.path) ]
  rescue PlanLayout::Refused
    []
  end

  def diff(before, after, labels: %w[approved now])
    text, = Open3.capture2('git', 'diff', '--no-index', '--no-ext-diff', '--no-textconv', '--no-color',
                           '--', before, after)
    text = text.dup.force_encoding(Encoding::UTF_8).scrub
    text = text.gsub(before.delete_prefix('/'), labels.first).gsub(after.delete_prefix('/'), labels.last)
    text.lines(chomp: true).map { |line| line.gsub(/[\p{Cf}[\p{Cc}&&[^\t]]]/, '') }
  rescue SystemCallError
    [ '(git is not available, so no diff is shown)' ]
  end

  def confirm(typed, code, issued)
    again = 'run the approve command again'
    raise Stop.new('stopped', 'nothing was recorded', fix: again) if typed.empty?
    raise Stop.new('bad_code', 'that is not the code, so nothing was recorded', fix: again) unless typed == code
    return if @clock.call - issued <= CODE_SECONDS

    raise Stop.new('expired', 'the code is older than 15 minutes, so nothing was recorded', fix: again)
  end

  def current_digest(dir)
    PlanLayout.digest(PlanLayout.shas(PlanLayout.read(dir)))
  rescue PlanLayout::Refused, SystemCallError
    nil
  end

  def record_yes(plan, host:, session:)
    store.with_lock do
      read_record(plan.area, plan.slug, host:, session:)
      store.seal(plan.snapshot)
      store.write_record(plan.area, plan.slug, landing: nil, started: nil,
                                               approval: approval_of(plan, how: 'terminal', host:, session:))
    end
  rescue PlanLayout::Refused => e
    raise refusal(e)
  end

  def approval_of(plan, how:, host:, session:)
    { layout: PlanLayout::LAYOUT, digest: plan.snapshot.digest, files: PlanLayout.shas(plan.files),
      how:, at: store.now, host:, session: }
  end

  def tilde(path) = PlanPaths.tildeize(path)

  # Arguments, exit codes and printing: 0 done, 1 refused, 2 wrong usage,
  # 3 needs a yes.
  module CLI
    VERBS = %w[check approve begin land refresh-begin refresh-copy refresh-finish].freeze
    FLAGS = %w[--host --session].freeze

    class Usage < StandardError; end

    def self.run(argv, out: $stdout, err: $stderr, stdin: $stdin, env: ENV, parents: nil, **deps)
      verb, area, slug, paths, flags = parse(argv.dup)
      runner = PlanRun.new(**deps)
      return approve(runner, area, slug, flags, out:, stdin:, env:, parents:) if verb == 'approve'

      report(runner, verb, area, slug, paths, flags, out:, env:)
    rescue Usage => e
      out.puts(JSON.generate('error' => e.message))
      err.puts("usage: cf plan #{VERBS.join('|')} <area>/<slug> [--host HOST --session ID]; " \
               'refresh-copy also takes the paths to copy')
      2
    end

    def self.parse(args)
      verb = args.shift
      raise Usage, 'unknown_verb' unless VERBS.include?(verb)

      flags = {}
      names = []
      until args.empty?
        token = args.shift
        next names << token unless token.start_with?('-')

        raise Usage, 'unknown_flag' unless FLAGS.include?(token)

        value = args.shift
        raise Usage, 'value_required' if value.to_s.empty?

        flags[token.delete_prefix('--')] = value
      end
      raise Usage, 'bad_host' if flags['host'] && !SkillCompiler::HOSTS.include?(flags['host'])

      paths = verb == 'refresh-copy' ? names.drop(1) : []
      raise Usage, 'path_required' if verb == 'refresh-copy' && !names.empty? && paths.empty?

      [ verb, *ref(verb == 'refresh-copy' ? names.take(1) : names), paths, flags ]
    end

    def self.ref(names)
      raise Usage, 'ref_required' unless names.size == 1

      parts = names.first.split('/', -1)
      plain = parts.size == 2 && parts.all? { |name| !name.empty? && PlanPaths.slugify(name) == name }
      raise Usage, 'bad_ref' unless plain

      parts
    end

    # The verbs that answer with one JSON object.
    def self.report(runner, verb, area, slug, paths, flags, out:, env:)
      from_env = env['CLAUDE_CODE_SESSION_ID'].to_s
      from_env = nil if from_env.empty?
      session = flags['session'] || from_env
      host = flags['host'] || (from_env && 'claude')
      raise Usage, 'host_required' if session && !host

      return runner.refresh_finish(area, slug, host:, session:, out:) if verb == 'refresh-finish'

      method = verb == 'begin' ? :begin_plan : verb.tr('-', '_').to_sym
      args = verb == 'refresh-copy' ? [ area, slug, paths ] : [ area, slug ]
      code, body = runner.public_send(method, *args, host:, session:)
      out.puts(JSON.generate(body))
      code
    rescue Stop => e
      out.puts(JSON.generate({ ok: false, reason: e.reason, message: e.message, fix: e.fix, lines: e.lines }.compact))
      1
    end

    # A person only. The check is the one approval_console.rb already makes.
    def self.approve(runner, area, slug, flags, out:, stdin:, env:, parents:)
      require_relative 'approval_console'
      refused = ApprovalConsoleCli.human_only_refusal(stdin, env, parents || ApprovalConsoleCli.method(:parent_names))
      if refused
        raise Stop.new('not_human', refused,
                       fix: 'open a separate terminal window; a `!` command inside Claude Code will not work')
      end

      host, session = flags.values_at('host', 'session')
      raise Usage, 'host_required' if session && !host

      away!(host, session) if session
      runner.approve(area, slug, host:, session:, input: stdin, out:)
    rescue Stop => e
      out.puts "Refused (#{e.reason}): #{e.message}."
      e.lines&.each { |line| out.puts "  #{line}" }
      out.puts "Fix: #{e.fix}"
      1
    end

    def self.away!(host, session)
      availability = CfState.new(host:, project: Dir.pwd, session_id: session).read['availability']
      return unless availability == 'away'

      raise Stop.new('away', 'that session is away, so no yes is recorded', fix: 'run /cf:active there first')
    rescue JSON::ParserError, SystemCallError
      raise Stop.new('away', "that session's state cannot be read", fix: 'run /cf:active there first')
    end
  end
end

exit PlanRun::CLI.run(ARGV) if __FILE__ == $PROGRAM_NAME
