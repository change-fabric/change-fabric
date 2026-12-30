#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'securerandom'
require 'shellwords'
require 'time'
require 'timeout'
require_relative 'cf_ruby_path'
require_relative 'cf_state'
require_relative 'ctx_paths'
require_relative 'path_canon'
require_relative 'plan_bundle'
require_relative 'plan_check'
require_relative 'plan_layout'
require_relative 'plan_paths'
require_relative 'plan_phase_trailer'
require_relative 'plan_seal'
require_relative 'skill_compiler'

# The `cf plan` verbs: a read-only check of a saved plan against its record,
# the yes a person types in their own terminal, the two marks cf:plan makes
# (begin and land), the mechanical half of --refresh, the launch of a run from
# its sealed copy (stage, finish, list), the question that asks for a yes in
# the chat (challenge), whose answer plan_yes_record.rb records, and the export
# of a plan to one file and its import, with plan_bundle.rb holding the file
# format. Plan files are only ever read as text here; nothing in them is run.
class PlanRun
  CODE_ALPHABET = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'
  CODE_LENGTH = 6
  CODE_SECONDS = 15 * 60
  OLD_DAYS = 14
  YES_LABEL = 'Run this exact plan'
  NO_LABEL = 'Do not run'
  SESSION_ID = /\A[A-Za-z0-9_-]+\z/
  DRIVE_LINE = /^\/\/ ===== ENGINE/
  LAUNCHER_MARKER = '# change-fabric managed launcher'
  SHOWN = 80
  SHOWN_LINE = 200
  # How many lines of a plan's own text one answer repeats.
  SHOWN_LINES = 20
  # A file above this is compared by size and time in a refresh, not by bytes.
  HASHED_BYTES = 10 * 1024 * 1024
  # The PlanCheck lines that report nothing wrong.
  PASSING = /: (?:present\z|no |\d+\/\d+ characters OK|story valid|type attribute|tagged |deferred \(|response present|resource gate present)| present\z|pending, not drawn/
  # The run id start_run makes: time, digest prefix and a random suffix.
  RUN_ID = /\A\d{8}T\d{6}Z-\h{8}-\h{8}\z/
  STARTERS = %w[run landing].freeze
  # The modes under which the session that landed a plan may start it unasked.
  LANDED_MODES = %w[admin-bypass yolo].freeze
  # What `list` calls each refusal of `check`; any other one is incomplete.
  LISTED_AS = { 'needs_refresh' => 'needs refresh', 'unsealed_script' => 'needs refresh',
                'record_damaged' => 'damaged record' }.freeze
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

  # The live folder no longer gives the digest a landed launch names.
  class Moved < StandardError
    attr_reader :files

    def initialize(files)
      @files = files
      super('the plan folder changed')
    end
  end

  def self.clean(text, max = SHOWN)
    text.to_s.dup.force_encoding(Encoding::UTF_8).scrub.gsub(/[\p{Cc}\p{Cf}]/, '')[0, max]
  end

  # Where this session's unanswered plan question waits, or nil for an id that
  # is not safe as a folder name.
  def self.pending_yes_path(session)
    return unless SESSION_ID.match?(session.to_s)

    File.join(CtxPaths.expected_home, '.claude', 'cf', 'sessions', session.to_s, 'pending-plan-yes.json')
  end

  # The one question whose answer can record a yes, for this plan and version.
  def self.yes_question(ref, digest, code)
    { questions: [ {
      header: 'Plan run',
      question: "Run the saved plan #{ref}, version #{digest[0, 12]}, code #{code}? " \
                'It can read your files, use your credentials and reach the network.',
      multiSelect: false,
      options: [
        { label: NO_LABEL, description: 'Nothing starts and nothing is recorded.' },
        { label: YES_LABEL, description: 'Trust these exact files. Any later change asks again.' }
      ]
    } ] }
  end

  attr_reader :store

  def initialize(store: nil, clock: -> { Time.now.utc }, code: nil, suffix: nil, bundle_max: PlanLayout::MAX_BYTES,
                 contents_max: PlanLayout::MAX_BYTES, check_seconds: 30)
    @check_seconds = check_seconds
    @bundle_max = bundle_max
    @contents_max = contents_max
    @clock = clock
    @store = store || PlanSeal.new(clock: clock)
    @suffix = suffix || -> { SecureRandom.hex(4) }
    @code = code || -> { Array.new(CODE_LENGTH) { CODE_ALPHABET[SecureRandom.random_number(CODE_ALPHABET.size)] }.join }
  end

  def check(area, slug, host:, session:)
    plan = load_plan(area, slug, host:, session:)
    verdict(plan, host:, session:)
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

  # Prepares the one question whose answer can record a yes from the chat. It
  # records nothing itself.
  def challenge(area, slug, host:, session:)
    askable!(area, slug, host, session)
    plan = load_plan(area, slug, host:, session:)
    code, body = verdict(plan, host:, session:)
    return [ code, body ] if code.zero?

    ask(plan, session)
  ensure
    store.discard(plan.snapshot.path) if plan
  end

  def save_pending_yes(session, pending) = save_json(self.class.pending_yes_path(session), pending)

  # The yes plan_yes_record.rb saw picked. The folder is read once, and the
  # bytes that match the asked digest are the bytes sealed. `dir` is the folder
  # the question was about: a hook may not see the shell's CF_PLANS_ROOT.
  # `origin` is the one the question showed.
  def record_asked(area, slug, digest, dir:, origin:, host:, session:, tool_use_id:)
    return false unless active?(host, session)

    files = PlanLayout.read(dir)
    return false unless PlanLayout.digest(PlanLayout.shas(files)) == digest

    snapshot = store.snapshot(files)
    plan = Plan.new(area:, slug:, dir:, files:, snapshot:, record: origin && { 'origin' => origin }, notices: [])
    record_yes(plan, how: 'asked', host:, session:, tool_use_id:)
    true
  ensure
    store.discard(snapshot.path) if snapshot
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
    files = plan.files.sort.map { |rel, bytes| { path: rel, bytes: bytes.bytesize } }
    [ 0, { ok: true, digest: plan.snapshot.digest, files:, approved:, why: }.compact ]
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

  # Prepares one launch of an approved plan: verifies its seal, writes the
  # sealed workflow.js under `out` and gives the run its own output folder. It
  # records no approval and never lands.
  def stage(area, slug, out:, host:, session:, only: [], resume: nil)
    launchable!(area, slug, host, session)
    staging = staging_root!(out)
    return resume_run(area, slug, resume, only, staging, host:, session:) if resume

    not_away!(host, session)
    stage_fresh(area, slug, only, staging, host:, session:)
  end

  # Step 11 only: launches the seal this session landed. It never writes the
  # record and never makes a seal.
  def stage_landed(area, slug, digest, out:, host:, session:)
    launchable!(area, slug, host, session)
    landed_mode!(area, slug, host, session)
    staging = staging_root!(out)
    landed!(area, slug, digest, host:, session:)
    plan = snapshot_plan(area, slug) do |files|
      raise Moved, files unless PlanLayout.digest(PlanLayout.shas(files)) == digest
    end
    sealed = verified!(digest)
    notices = notices(age_days(plan.dir)) + plan.notices + moved_notices(plan.dir, sealed) +
              unfinished_notices(area, slug)
    launch(area, slug, digest, sealed, staging, session:, started_by: 'landing', notices:)
  rescue Moved => e
    moved_since_landing(area, slug, digest, e.files, host:, session:)
  ensure
    store.discard(plan.snapshot.path) if plan
  end

  # The after-run check: what differs in the live folder from the listing taken
  # at the launch, and which pull requests lack their Plan-Phase line. `prs` are
  # [phase number, URL] pairs the phases reported; `repos` are folders to search
  # for the ones nobody reported. It only reads pull requests.
  def finish(area, slug, run, prs: [], repos: [])
    note = run_note!(area, slug, run)
    verified!(note['digest'])
    dir = PlanPaths.plan_dir(area, slug)
    now = File.directory?(dir) && !File.symlink?(dir) ? live_listing(dir) : {}
    changes = live_changes(note['live'], now)
    save_json(run_file(area, slug, run), note.merge('finished' => store.now))
    warnings = changes.flat_map do |how, paths|
      paths.map { |rel| "#{rel} was #{how}: changed while the run was going" }
    end
    body = { ok: true, ref: "#{area}/#{slug}", run:, digest: note['digest'], live_changes: changes, warnings: }
    unless prs.empty? && repos.empty?
      check = PhaseLines.new("#{area}/#{slug}")
      body[:phase_lines] = check.run(prs, repos, since: note['at'])
      warnings.concat(check.warnings)
    end
    [ 0, body ]
  end

  # The area's plans, newest plan.md first.
  def list(area, host:, session:)
    dir = PlanPaths.plans_dir(area)
    slugs = File.directory?(dir) ? Dir.children(dir, encoding: Encoding::UTF_8) : []
    slugs.select! do |slug|
      slug.valid_encoding? && PlanPaths.slugify(slug) == slug && File.file?(File.join(dir, slug, 'plan.md'))
    end
    plans = slugs.map { |slug| [ File.mtime(File.join(dir, slug, 'plan.md')), slug ] }.sort.reverse
    plans.map do |time, slug|
      { ref: "#{area}/#{slug}", date: time.utc.strftime('%Y-%m-%d'), status: status_of(area, slug, host:, session:) }
    end
  end

  # Writes the plan to one file for another machine. A link or an absolute home
  # path stops it; private details are listed and never do. A plan that needs a
  # refresh or a yes is exported with a notice. It records nothing.
  def export(area, slug, host:, session:, out:, target: nil, from: '')
    dir = PlanPaths.plan_dir(area, slug)
    found!(dir)
    files, stale = exportable(area, slug, dir)
    digest = PlanLayout.digest(PlanLayout.shas(files))
    path = target ? chosen_file(target) : desktop_file(area, slug, digest)
    texts = PlanBundle.texts(files)
    notes = export_notices(area, slug, dir, files, digest, stale:, host:, session:)
    details, unchecked, terms = private_details(texts, names: [ *files.keys, area, slug, home_form(dir), from ])
    text = PlanBundle.document(area:, slug:, dir: home_form(dir), from:, exported_at: @clock.call.utc.iso8601,
                               plan_mtime: modified(dir), files:)
    PlanBundle.fits!(text, max: @bundle_max)
    PlanBundle.write(path, text)
    out.puts exported_lines(files, notes + unchecked, details, files.keys - texts.keys, path, text.bytesize, terms)
    0
  rescue PlanBundle::Refused => e
    raise Stop.new(e.reason, self.class.clean(e.message, SHOWN_LINE), fix: e.fix, lines: e.lines)
  end

  # Unpacks a received file into a new plan folder, with no approval. It starts
  # no process, and on any refusal nothing is left behind.
  def import(file, as: nil)
    made = []
    temp = nil
    bundle = PlanBundle.read(file, as:, max: @bundle_max, max_contents: @contents_max)
    area = bundle.area
    slug = bundle.slug
    dir = PlanPaths.plan_dir(area, slug)
    destination!(file, area, slug)
    make_folders(PlanPaths.root, made)
    # The root may be a link, which a plan folder's parent may not be.
    temp = Dir.mktmpdir('.cf-import-', File.realpath(PlanPaths.root))
    unpack(bundle, temp)
    origin = origin_of(bundle)
    notices, stale = importable(area, slug, dir, temp, origin)
    move_in(file, bundle, temp, origin, made)
    [ 0, imported(bundle, dir, origin, notices, stale) ]
  rescue PlanBundle::Refused => e
    raise Stop.new(e.reason, self.class.clean(e.message, SHOWN_LINE), fix: e.fix)
  rescue SystemCallError => e
    raise Stop.new('write_failed', "the plan could not be written (#{e.class.name})", fix: 'check the plans folder')
  ensure
    FileUtils.remove_entry(temp) if temp && File.directory?(temp)
    made.reverse_each { |folder| Dir.rmdir(folder) if File.directory?(folder) && Dir.empty?(folder) }
  end

  def approve_command(area, slug, host:, session:)
    flags = session ? [ '--host', host, '--session', session ] : []
    cf_command('approve', "#{area}/#{slug}", *flags)
  end

  private

  def cf_command(*words)
    line = words.map { |word| Shellwords.escape(word) }.join(' ')
    return "cf plan #{line}" if managed_launcher?

    "#{Shellwords.escape(ruby_path)} ~/.claude/cf/bin/plan_run.rb #{line}"
  end

  # The name must be free, and reached through no link below the plans root.
  def destination!(file, area, slug)
    parent = PlanPaths.plans_dir(area)
    if File.symlink?(parent) || (File.exist?(parent) && !File.directory?(parent))
      raise Stop.new('unsafe_destination', "#{tilde(parent)} is not a real folder",
                     fix: "replace #{tilde(parent)} with a real folder")
    end

    name_taken!(file, area, slug) if present?(PlanPaths.plan_dir(area, slug))
    store.record(area, slug)
  rescue PlanLayout::Refused => e
    raise Stop.new(e.reason, e.message, fix: "a person moves #{tilde(e.path)} aside, then imports again")
  end

  def present?(path) = File.exist?(path) || File.symlink?(path)

  # Never picks a name on its own: it prints the command for the next free one.
  def name_taken!(file, area, slug)
    stem = slug[0, PlanBundle::MAX_NAME - 4].sub(/-+\z/, '')
    free = (2..999).lazy.map { |n| "#{stem}-#{n}" }.find { |name| !present?(PlanPaths.plan_dir(area, name)) }
    # A name with hidden characters is not printed as part of a command.
    shown = self.class.clean(file, file.size) == file ? file : 'FILE'
    command = cf_command('import', shown, '--as', "#{area}/#{free || 'NAME'}")
    raise Stop.new('name_taken', "#{area}/#{slug} already exists here, and is not replaced", fix: command)
  end

  # Creates the missing folders down to `path`, noting each one it made.
  def make_folders(path, made)
    return if File.directory?(path)

    make_folders(File.dirname(path), made)
    Dir.mkdir(path)
    made << path
  end

  # One time for every file, so the list sorts by it and no PNG looks older
  # than its SVG.
  def unpack(bundle, temp)
    time = Time.at([ bundle.plan_mtime, @clock.call.to_i ].min)
    bundle.files.each do |rel, bytes|
      path = File.join(temp, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.binmode.write(bytes) }
      File.utime(time, time, path)
    end
  end

  # What the record keeps of where a plan came from. `from`, `ref` and `dir`
  # are the sender's claims; a folder that cannot be carried over is left out.
  def origin_of(bundle)
    { 'kind' => 'import', 'from' => bundle.from[0, SHOWN_LINE], 'ref' => bundle.ref,
      'dir' => (bundle.dir if PlanBundle.old_dir?(bundle.dir)),
      'file_sha256' => bundle.sha256, 'at' => store.now }
  end

  # `check`'s tests but the record's, on the unpacked folder. Returns the
  # notices and whether a refresh is due, which alone does not refuse.
  def importable(area, slug, dir, temp, origin)
    plan = snapshot_plan(area, slug, source: temp, origin:)
    [ plan.notices, false ]
  rescue Stop => e
    raise unless e.reason == 'needs_refresh'

    texts = %w[workflow.js plan.md].map { |name| File.binread(File.join(temp, name)) }
    [ other_plans(area, slug, texts, carried: carried_dir(origin, dir)), true ]
  ensure
    store.discard(plan.snapshot.path) if plan
  end

  # The record first, then the folder: an unpacked plan is never without the
  # record that says it was imported.
  def move_in(file, bundle, temp, origin, made)
    area = bundle.area
    slug = bundle.slug
    dir = PlanPaths.plan_dir(area, slug)
    store.with_lock do
      destination!(file, area, slug)
      previous = store.record_bytes(area, slug)
      begin
        store.import_record(area, slug, origin)
        make_folders(File.dirname(dir), made)
        begin
          Dir.mkdir(dir)
        rescue Errno::EEXIST
          name_taken!(file, area, slug)
        end
        made << dir
        File.rename(temp, dir)
      ensure
        # Whether the folder moved, even when an interrupt came right after it.
        store.restore_record(area, slug, previous) if File.directory?(temp)
      end
    end
  end

  def imported(bundle, dir, origin, notices, stale)
    ref = "#{bundle.area}/#{bundle.slug}"
    carried = carried_dir(origin, dir)
    notices = notices.dup
    unless PlanBundle.old_dir?(bundle.dir)
      notices << 'the folder it was exported from could not be carried over'
    end
    notices << "the plan's text may still mention its old name" if carried || bundle.ref != ref
    { ok: true, ref:, digest: PlanLayout.digest(PlanLayout.shas(bundle.files)), files: bundle.files.size,
      old_folder: carried, needs_refresh: stale, notices:,
      next: stale ? refresh_command(bundle.area, bundle.slug) : "/cf:plan --run #{ref}" }.compact
  end

  def recorded_origin(area, slug)
    store.record(area, slug)&.fetch('origin')
  rescue PlanLayout::Refused
    nil
  end

  # The folder an imported plan was exported from, when it is another one than
  # it has here. Never cut: it goes into every phase prompt.
  def carried_dir(origin, dir)
    return unless origin && origin['kind'] == 'import'

    old = origin['dir']
    old if PlanBundle.old_dir?(old) && old != tilde(dir)
  end

  def askable!(area, slug, host, session)
    unless host == 'claude'
      raise Stop.new('host', 'the question can only be asked in Claude Code',
                     fix: "approve it with: #{approve_command(area, slug, host:, session:)}")
    end
    unless self.class.pending_yes_path(session)
      raise Stop.new('no_session', 'there is no session to ask in', fix: 'ask from Claude Code')
    end
    return if active?(host, session)

    raise Stop.new('away', 'this session is away, so nothing is asked', fix: 'run /cf:active first')
  end

  def ask(plan, session)
    ref = "#{plan.area}/#{plan.slug}"
    digest = plan.snapshot.digest
    code = @code.call
    question = self.class.yes_question(ref, digest, code)
    save_pending_yes(session, { ref:, digest:, code:, session:, dir: plan.dir, origin: plan.record&.fetch('origin'),
                                expires_at: (@clock.call + CODE_SECONDS).utc.iso8601, question: })
    [ 0, { ok: true, ref:, digest:, question:, summary: screen(plan, with_diff: false) } ]
  end

  # What `check` answers for a loaded plan.
  def verdict(plan, host:, session:)
    age = age_days(plan.dir)
    result = { ref: "#{plan.area}/#{plan.slug}", digest: plan.snapshot.digest, files: plan.files.keys.sort,
               age_days: age, notices: notices(age) + plan.notices }
    approval = plan.record&.fetch('approval')
    return [ 0, { ok: true, **result, approved: approval.slice('how', 'at') } ] if approved?(plan)

    changed = changed_since(plan)
    [ 3, { ok: false, reason: 'asks', status: changed.empty? ? 'asks' : 'changed', **result,
           changed: changed.map { |rel| self.class.clean(rel) },
           approve: approve_command(plan.area, plan.slug, host:, session:) } ]
  end

  def status_of(area, slug, host:, session:)
    code, body = check(area, slug, host:, session:)
    code.zero? ? 'ready' : body[:status]
  rescue Stop => e
    LISTED_AS.fetch(e.reason, 'incomplete')
  end

  def launchable!(area, slug, host, session)
    unless host == 'claude'
      raise Stop.new('host', 'a run can only be started from Claude Code',
                     fix: "type /cf:plan --run #{area}/#{slug} in Claude Code")
    end
    return if session

    raise Stop.new('no_session', 'there is no session to start the run under', fix: 'start it from Claude Code')
  end

  def not_away!(host, session)
    return if active?(host, session)

    raise Stop.new('away', 'this session is away, so no run is started', fix: 'run /cf:active first')
  end

  # An unknown or unreadable mode counts as merge-ready, and so refuses.
  def landed_mode!(area, slug, host, session)
    mode = begin
      CfState.new(host:, project: Dir.pwd, session_id: session).read['mode']
    rescue JSON::ParserError, SystemCallError
      nil
    end
    return if LANDED_MODES.include?(mode)

    raise Stop.new('merge_mode', 'only admin-bypass or yolo starts a plan its session landed without a yes',
                   fix: "/cf:plan --run #{area}/#{slug}")
  end

  def landed!(area, slug, digest, host:, session:)
    record = read_record(area, slug, host:, session:)
    not_imported!(area, slug, record, host:, session:)
    return if record&.fetch('landing') == { 'digest' => digest, 'session' => session }

    not_landed!(area, slug)
  end

  # A landing never stands in for a yes to an imported plan.
  def not_imported!(area, slug, record, host:, session:)
    return unless record&.dig('origin', 'kind') == 'import'

    raise Stop.new('imported', 'This plan was imported.',
                   fix: "approve it with: #{approve_command(area, slug, host:, session:)}")
  end

  def not_landed!(area, slug)
    raise Stop.new('not_landed', 'this session did not land that text', fix: "/cf:plan --run #{area}/#{slug}")
  end

  def moved_since_landing(area, slug, digest, files, host:, session:)
    before = sealed_files(digest) || {}
    now = PlanLayout.shas(files)
    changed = before.empty? ? [] : (before.keys | now.keys).reject { |rel| before[rel] == now[rel] }.sort
    [ 3, { ok: false, reason: 'asks', status: 'changed', ref: "#{area}/#{slug}", digest: PlanLayout.digest(now),
           changed: changed.map { |rel| self.class.clean(rel) },
           approve: approve_command(area, slug, host:, session:) } ]
  end

  def stage_fresh(area, slug, only, staging, host:, session:)
    plan = load_plan(area, slug, host:, session:)
    code, body = verdict(plan, host:, session:)
    return [ code, body ] unless code.zero?

    only!(plan.files.fetch('workflow.js'), only)
    digest = plan.snapshot.digest
    sealed = seal_approved(plan, host:, session:)
    notices = body[:notices] + moved_notices(plan.dir, sealed) + unfinished_notices(area, slug)
    launch(area, slug, digest, sealed, staging, only:, session:, started_by: 'run', notices:,
                                                origin: plan.record['origin'])
  ensure
    store.discard(plan.snapshot.path) if plan
  end

  # A missing seal is made again from the bytes just read, which the record
  # still approves; a damaged one is refused.
  def seal_approved(plan, host:, session:)
    store.with_lock do
      record = read_record(plan.area, plan.slug, host:, session:)
      unless approved?(plan.with(record:))
        raise Stop.new('moved', 'the approval changed while the run was being staged', fix: 'stage it again')
      end
      same_origin!(plan, record)

      store.seal(plan.snapshot)
    end
  rescue PlanLayout::Refused => e
    raise refusal(e)
  end

  # A run that already started continues on the text it started with.
  def resume_run(area, slug, run, only, staging, host:, session:)
    note = run_note!(area, slug, run)
    digest = note['digest']
    record = read_record(area, slug, host:, session:)
    if approved_once?(record, digest)
      not_away!(host, session)
    elsif note['started_by'] == 'landing'
      not_imported!(area, slug, record, host:, session:)
      not_landed!(area, slug) unless note['session'] == session
      landed_mode!(area, slug, host, session)
    else
      raise Stop.new('not_approved', 'the text that run started with is not approved',
                     fix: "/cf:plan --run #{area}/#{slug}")
    end
    out_dir = File.join(runs_folder(area, slug), run)
    unless File.directory?(out_dir) && !File.symlink?(out_dir)
      raise Stop.new('run_gone', "the output folder of run #{run} is gone", fix: 'start a new run without --resume')
    end

    sealed = verified!(digest)
    only!(File.binread(File.join(sealed, 'workflow.js')), only)
    launch(area, slug, digest, sealed, staging, only:, session:, run:, origin: record && record['origin'],
                                                notices: resume_notices(area, slug, digest, sealed))
  end

  def approved_once?(record, digest)
    return false unless record

    record.dig('approval', 'digest') == digest || record['history'].any? { |entry| entry['digest'] == digest }
  end

  def resume_notices(area, slug, digest, sealed)
    dir = PlanPaths.plan_dir(area, slug)
    plan = File.join(dir, 'plan.md')
    found = File.file?(plan) ? notices(age_days(dir)) + moved_notices(dir, sealed) : []
    return found if current_digest(dir) == digest

    found + [ 'the plan folder has changed since this run started; the run continues on the text it started with' ]
  end

  # Refuses before anything is written when the named phases cannot be trusted.
  def only!(workflow, only)
    return if only.empty?

    unless PlanLayout.only_supported?(workflow)
      raise Stop.new('only_unsupported', 'this workflow.js cannot be trusted to run only the named phases',
                     fix: 'a full run, without --only, still works')
    end

    titles = PlanLayout.phase_titles(workflow).map { |title| unquoted(title) }
    unknown = only - titles
    return if unknown.empty?

    raise Stop.new('unknown_phase', "there is no phase titled #{unknown.map { |title| self.class.clean(title) }.join(', ')}",
                   fix: 'name a title exactly as listed', lines: titles.map { |title| self.class.clean(title, SHOWN_LINE) })
  end

  def unquoted(title)
    JSON.parse(%("#{title}"))
  rescue JSON::ParserError
    title
  end

  # The seal must be there and re-hash to its name. It is never made here.
  def verified!(digest)
    store.verify(digest)
  rescue PlanLayout::Refused => e
    raise refusal(e)
  end

  def staging_root!(out)
    root = File.expand_path(out.to_s)
    raise bad_out('does not exist') unless File.directory?(root)

    outside_claude!(root)
    root
  end

  # The Workflow tool refuses a scriptPath under ~/.claude.
  def outside_claude!(path)
    return unless PathCanon.within?(path, File.join(CtxPaths.expected_home, '.claude'))

    raise bad_out('is inside ~/.claude')
  end

  def bad_out(why) = Stop.new('bad_out', "the --out folder #{why}", fix: 'give the session scratchpad folder')

  def write_script(staging, digest, bytes)
    folder = File.join(staging, 'cf-plan-run', digest[0, 12])
    FileUtils.mkdir_p(folder, mode: 0o700)
    outside_claude!(folder)
    path = File.join(folder, 'workflow.js')
    FileUtils.rm_f(path)
    File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o400) { |file| file.binmode.write(bytes) }
    path
  rescue SystemCallError => e
    raise bad_out("cannot be written: #{self.class.clean(e.message, SHOWN_LINE)}")
  end

  # Stages the script and, unless `run` is being resumed, starts a run. A
  # resumed run keeps its folder and its first listing.
  def launch(area, slug, digest, sealed, staging, session:, notices:, only: [], started_by: nil, run: nil,
             origin: nil)
    script = write_script(staging, digest, File.binread(File.join(sealed, 'workflow.js')))
    dir = PlanPaths.plan_dir(area, slug)
    run ||= start_run(area, slug, digest, session:, started_by:, live: live_listing(dir))
    args = { planPath: tilde(File.join(sealed, 'plan.md')), outDir: tilde(File.join(runs_folder(area, slug), run)),
             liveDirs: [ tilde(dir), carried_dir(origin, dir) ].compact, pulseSession: session,
             planRef: "#{area}/#{slug}" }
    unless only.empty?
      args[:only] = only
      args[:verify] = true if only.include?('Verify')
    end
    [ 0, { ok: true, ref: "#{area}/#{slug}", digest:, run:, scriptPath: script, args:, notices: } ]
  end

  # Originals that no longer match the copy a run reads in their place.
  def moved_notices(dir, sealed)
    map = PlanLayout.inputs_map(File.binread(File.join(sealed, 'workflow.js'))) || {}
    map.filter_map do |from, to|
      original = File.join(dir, from)
      next unless PlanLayout.safe?(from) && !linked?(dir, from) && File.file?(original)
      next if FileUtils.compare_file(original, File.join(sealed, to))

      "#{self.class.clean(from)} differs from its copy at #{self.class.clean(to)}; the sealed copy is used"
    end
  end

  # The newest run nobody finished that left files behind, since a new run
  # starts with an empty folder. One that wrote nothing has nothing to continue:
  # it may only have been staged, never launched.
  def unfinished_notices(area, slug)
    folder = runs_folder(area, slug)
    runs = Dir.glob('*.json', base: folder).map { |name| name.delete_suffix('.json') }
    run = runs.sort.reverse.find do |name|
      (note = run_note(area, slug, name)) && !note['finished'] && Dir.glob('*', base: File.join(folder, name)).any?
    end
    return [] unless run

    [ "run #{run} has no `cf plan finish`; to continue it instead of starting over, stage with --resume #{run}" ]
  end

  def runs_folder(area, slug) = File.join(run_folder(area, slug), 'runs')

  def run_file(area, slug, run) = File.join(runs_folder(area, slug), "#{run}.json")

  # What was launched as `run`, or nil when this plan has no such run.
  def run_note(area, slug, run)
    return unless RUN_ID.match?(run.to_s)

    note = JSON.parse(File.read(run_file(area, slug, run), encoding: Encoding::UTF_8))
    note if note.is_a?(Hash) && note['digest'].to_s.match?(PlanSeal::HEX) &&
            STARTERS.include?(note['started_by']) && note['live'].is_a?(Hash)
  rescue SystemCallError, JSON::ParserError, EncodingError
    nil
  end

  def run_note!(area, slug, run)
    run_note(area, slug, run) ||
      raise(Stop.new('no_run', "#{area}/#{slug} has no run #{self.class.clean(run)}",
                     fix: "start one with /cf:plan --run #{area}/#{slug}"))
  end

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

  def save_refresh(area, slug, state) = save_json(refresh_path(area, slug), state)

  def save_json(path, data)
    FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
    temp = "#{path}.#{SecureRandom.hex(8)}.tmp"
    File.open(temp, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(JSON.generate(data)) }
    File.rename(temp, path)
  end

  # { relative path => what it holds } for the whole folder. Dot names are
  # never part of a plan.
  def folder_listing(dir)
    walk_folder(dir).to_h { |rel, path, stat| [ rel, holds(path, stat) ] }
  end

  # { relative path => size, time and, up to HASHED_BYTES, hash }, for finish.
  def live_listing(dir)
    walk_folder(dir).to_h { |rel, path, stat| [ rel, listed_entry(path, stat) ] }
  end

  def listed_entry(path, stat)
    return { 'link' => PlanLayout.utf8(File.readlink(path)) } if stat.symlink?
    return { 'special' => true } unless stat.file?

    entry = { 'size' => stat.size, 'mtime' => stat.mtime.to_r.to_s }
    entry['sha256'] = Digest::SHA256.file(path).hexdigest if stat.size <= HASHED_BYTES
    entry
  rescue SystemCallError
    entry || { 'special' => true }
  end

  # A new time alone is not a change when both sides have a hash.
  def live_changes(before, now)
    seen = ->(entry) { entry.key?('sha256') ? entry.except('mtime') : entry }
    changed = (before.keys & now.keys).reject { |rel| seen.call(before[rel]) == seen.call(now[rel]) }
    { added: now.keys - before.keys, changed:, removed: before.keys - now.keys }
      .transform_values { |paths| paths.sort.map { |rel| self.class.clean(rel, SHOWN_LINE) } }
  end

  # [ relative path, full path, lstat ] for every entry that is not a folder.
  def walk_folder(dir)
    found = []
    pending = [ ''.b ]
    until pending.empty?
      prefix = pending.pop
      Dir.children(File.join(dir.b, prefix), encoding: Encoding::BINARY).each do |name|
        next if name.start_with?('.')

        rel = "#{prefix}#{name}"
        path = File.join(dir.b, rel)
        stat = File.lstat(path)
        next pending << "#{rel}/" if stat.directory?

        found << [ PlanLayout.utf8(rel), path, stat ]
      end
    end
    found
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

  # [ listed files, whether plan_check found a refresh is due ] for a plan that
  # may be exported: `check`'s refusals, except that such a plan passes. Home
  # paths come first: plan_check also refuses this machine's, without the line.
  def exportable(area, slug, dir)
    PlanBundle.no_links!(dir)
    files = PlanLayout.read(dir)
    drive!(files)
    home_paths!(PlanBundle.texts(files))
    snapshot = store.snapshot(files)
    begin
      complete!(area, slug, dir, snapshot, files)
    rescue Stop => e
      raise unquoted_stop(e) unless e.reason == 'needs_refresh'

      stale = true
    end
    [ files, stale ]
  rescue PlanLayout::Refused => e
    raise refusal(e)
  rescue SystemCallError => e
    raise Stop.new('incomplete', self.class.clean(e.message, SHOWN_LINE), fix: "make #{dir} readable")
  ensure
    store.discard(snapshot.path) if snapshot
  end

  # The JSON parser's message quotes the file, which may hold a secret.
  def unquoted_stop(stop)
    lines = stop.lines&.map { |line| line.sub(/(does NOT parse) \(.*/, '\\1') }
    Stop.new(stop.reason, stop.message, fix: stop.fix, lines:)
  end

  def home_paths!(texts)
    places = PlanBundle.home_paths(texts, home: CtxPaths.expected_home)
    return if places.empty?

    raise Stop.new('home_path', 'an absolute home path would not work on another machine, so nothing was written',
                   fix: 'write each as ~/... and export again; the contents of PNGs cannot be scanned',
                   lines: places.map { |place| self.class.clean(place, SHOWN_LINE) })
  end

  # [ details, notices, how many terms were checked ]. A term list that cannot
  # be read or compared is said, not fatal.
  def private_details(texts, names:)
    terms = SensitiveTerms.load
    named = SensitiveTerms.matched(names, terms).any?
    [ PlanBundle.private_details(texts, terms:),
      named ? [ "a file name, the plan's own name or --from holds a sensitive term" ] : [], terms.size ]
  rescue SystemCallError, EncodingError, ArgumentError
    [ PlanBundle.private_details(texts, terms: []),
      [ 'the sensitive terms list could not be read, so no term was checked' ], 0 ]
  end

  def modified(dir)
    File.mtime(File.join(dir, 'plan.md')).to_i
  rescue SystemCallError
    raise Stop.new('missing', 'plan.md went away while it was being exported', fix: 'export it again')
  end

  # Not inside a saved plan: a file there would change that plan.
  def chosen_file(target)
    path = File.expand_path(target)
    return path unless PathCanon.within?(path, PlanPaths.root)

    raise Stop.new('bad_out', 'the --out file is inside the saved plans', fix: 'pass --out FILE somewhere else')
  rescue ArgumentError
    raise Stop.new('bad_out', 'the --out path cannot be read', fix: 'pass --out FILE')
  end

  def export_notices(area, slug, dir, files, digest, stale:, host:, session:)
    workflow = files.fetch('workflow.js')
    texts = [ workflow, files.fetch('plan.md') ]
    notes = []
    problems = PlanLayout.workflow_problems(workflow, refs: own_refs(area, slug), files: files.keys)
    notes << "workflow.js needs #{refresh_command(area, slug)} before it can run" if stale || !problems.empty?
    outside = PlanLayout.outside_files(dir, texts, PlanLayout.inputs_map(workflow) || {})
    outside.each do |file|
      name = self.class.clean(file.path)
      unless file.script
        notes << "#{name} is named by the plan and is not packed"
        next
      end

      notes << "the plan uses the script #{name}, which is not packed; " \
               'the other machine cannot refresh in a file it never received'
    end
    notes.concat(other_plans(area, slug, texts))
    notes << 'these files have no yes on this Mac' unless approved_here?(area, slug, digest, host:, session:)
    notes
  end

  def approved_here?(area, slug, digest, host:, session:)
    approval = read_record(area, slug, host:, session:)&.fetch('approval')
    !approval.nil? && approval['digest'] == digest && approval['layout'] == PlanLayout::LAYOUT
  rescue Stop
    false
  end

  # The folder as ~/..., or nothing when the plan is not under the home folder.
  def home_form(dir)
    short = tilde(dir)
    short.start_with?('~/') ? short : ''
  end

  def desktop_file(area, slug, digest)
    desktop = File.join(CtxPaths.expected_home, 'Desktop')
    unless File.directory?(desktop)
      raise Stop.new('no_desktop', 'there is no Desktop folder to write to', fix: 'pass --out FILE')
    end

    File.join(desktop, "#{area}-#{slug}-#{digest[0, 8]}.cfplan.json")
  end

  def exported_lines(files, notes, details, unscanned, path, bytes, terms)
    lines = [ "Packed     #{files.size} files, #{size(files.values.sum(&:bytesize))}" ]
    lines.concat(files.sort.map { |rel, body| "             #{self.class.clean(rel, SHOWN_LINE)}  #{size(body.bytesize)}" })
    warnings = notes.map { |note| "  #{note}" }
    warnings.concat(details.map { |rel, line, kind| "  #{self.class.clean(rel, SHOWN_LINE)}:#{line}  #{kind}" })
    unless unscanned.empty?
      names = unscanned.sort.map { |rel| self.class.clean(rel, SHOWN_LINE) }.join(', ')
      warnings << "  not scanned, since they are not text (the contents of PNGs cannot be scanned): #{names}"
    end
    lines.push('Warnings', *warnings) unless warnings.empty?
    lines << "Scanned    for common secret formats and #{terms} sensitive terms, the shared list and the one for " \
             "#{self.class.clean(tilde(SensitiveTerms.project_root), SHOWN_LINE)}. A scan misses things: read the files too."
    lines.push("Written    #{self.class.clean(path, 1024)} (#{size(bytes)})",
               'Anyone with this file can read the whole plan.')
  end

  # Reads the folder once, then tests the snapshot of those bytes: every test
  # but the record's. The caller discards the snapshot. An import tests a
  # folder that is not in place yet (`source`), with the origin it will record.
  def snapshot_plan(area, slug, source: nil, origin: recorded_origin(area, slug))
    dir = PlanPaths.plan_dir(area, slug)
    source ||= dir
    found!(source)
    files = PlanLayout.read(source)
    yield files if block_given?
    drive!(files)
    snapshot = store.snapshot(files)
    complete!(area, slug, dir, snapshot, files, refs: own_refs(area, slug, origin))
    notices = sealable!(area, slug, source, files, origin:)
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
  def sealable!(area, slug, dir, files, origin:)
    workflow = files.fetch('workflow.js')
    problems = PlanLayout.workflow_problems(workflow, refs: own_refs(area, slug, origin), files: files.keys)
    needs_refresh!(area, slug, problems) unless problems.empty?

    texts = [ workflow, files.fetch('plan.md') ]
    scripts, others = PlanLayout.outside_files(dir, texts, PlanLayout.inputs_map(workflow)).partition(&:script)
    unless scripts.empty?
      raise Stop.new('unsealed_script', 'the plan uses scripts that are outside its file list',
                     fix: refresh_command(area, slug), lines: scripts.map { |file| self.class.clean(file.path) })
    end

    others.map { |file| "#{self.class.clean(file.path)} is named by the plan and is not part of it" } +
      other_plans(area, slug, texts, carried: carried_dir(origin, PlanPaths.plan_dir(area, slug)))
  end

  # The plan's name here and, for an import, the one it was exported under. A
  # damaged record is refused later; here it only means no second name.
  def own_refs(area, slug, origin = recorded_origin(area, slug))
    [ "#{area}/#{slug}", origin && origin['ref'] ].grep(String).reject(&:empty?).uniq
  end

  # `carried` is a folder the run already maps to the sealed copy.
  def other_plans(area, slug, texts, carried: nil)
    roots = [ PlanPaths.root, tilde(PlanPaths.root), '~/.claude/cf/plans' ].uniq
    pattern = %r{(?:#{Regexp.union(roots).source})/([a-z0-9-]+/[a-z0-9-]+)}
    named = texts.flat_map { |text| PlanLayout.utf8(text).scan(pattern).flatten }.uniq
    named -= [ "#{area}/#{slug}" ]
    named.reject! { |ref| roots.any? { |root| "#{root}/#{ref}" == carried } }
    few(named.map { |ref| "the plan names another plan's folder (#{self.class.clean(ref)}), which is not sealed" })
  end

  def few(lines)
    more = lines.size - SHOWN_LINES
    more.positive? ? [ *lines.first(SHOWN_LINES), "and #{more} more" ] : lines
  end

  def refresh_command(area, slug) = "/cf:plan --refresh #{area}/#{slug}"

  def needs_refresh!(area, slug, lines)
    raise Stop.new('needs_refresh', 'workflow.js cannot run from a sealed copy',
                   fix: refresh_command(area, slug), lines: few(lines))
  end

  # Step 2 to 4 of a landing, inside the store lock.
  def record_landing(plan, host:, session:)
    record = read_record(plan.area, plan.slug, host:, session:)
    not_imported!(plan.area, plan.slug, record, host:, session:)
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
  def start_run(area, slug, digest, session:, started_by:, live:)
    runs = runs_folder(area, slug)
    FileUtils.mkdir_p(runs, mode: 0o700)
    at = @clock.call.utc
    begin
      run = "#{at.strftime('%Y%m%dT%H%M%SZ')}-#{digest[0, 8]}-#{@suffix.call}"
      Dir.mkdir(File.join(runs, run), 0o700)
    rescue Errno::EEXIST
      retry
    end
    body = { digest:, session:, at: at.iso8601, started_by:, live: }
    File.open(run_file(area, slug, run), File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
      file.write("#{JSON.generate(body)}\n")
    end
    run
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
  def complete!(area, slug, dir, snapshot, files, refs: own_refs(area, slug))
    paths = %w[goal.md plan.md workflow.js].map { |name| File.join(snapshot.path, name) }
    result, ungated = Timeout.timeout(@check_seconds) do
      first = PlanCheck.run(*paths)
      [ first, first.ok? || PlanCheck.run(*paths, gate: false).ok? ]
    end
    return if result.ok?

    lines = result.lines.map { |line| self.class.clean(line.gsub(snapshot.path, tilde(dir)), SHOWN_LINE) }
    incomplete!(lines) unless ungated

    contract = PlanLayout.workflow_problems(files.fetch('workflow.js'), refs:, files: files.keys)
    needs_refresh!(area, slug, lines.grep(/resource gate/) + contract)
  rescue ArgumentError, EncodingError
    incomplete!([ 'a plan file is not valid UTF-8 text' ])
  rescue SystemStackError
    incomplete!([ 'workflow.js is nested too deep to check' ])
  rescue Timeout::Error
    incomplete!([ "the plan took longer than #{@check_seconds} seconds to check" ])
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

    sealed_files(record['landing']['digest'])
  end

  # { relative path => hash } of a seal that still verifies, else nil.
  def sealed_files(digest)
    sealed = store.verify(digest)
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

  def screen(plan, with_diff: true)
    total = plan.files.values.sum(&:bytesize)
    titles = PlanLayout.phase_titles(plan.files.fetch('workflow.js'))
    carried = carried_dir(plan.record&.fetch('origin'), plan.dir)
    lines = [ "Plan       #{plan.area}/#{plan.slug}",
              "Came from  #{came_from(plan.record)}",
              "Folder     #{self.class.clean(tilde(plan.dir), SHOWN_LINE)}",
              ("Old folder \"#{carried}\"" if carried),
              "Files      #{plan.files.size} files, #{size(total)}" ].compact
    lines.concat(file_lines(plan.files))
    lines << 'Phases     read as text; nothing has been run'
    lines.concat((titles.empty? ? [ '(none found)' ] : titles).map { |title| "             #{self.class.clean(title)}" })
    lines.concat(change_lines(plan, with_diff:))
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

    origin = record['origin']
    return local_history(record) unless origin['kind'] == 'import'

    claim = self.class.clean(origin['from']).tr('"', "'")
    text = "imported on #{self.class.clean(origin['at'].to_s[0, 10])}. " \
           "The file says it came from \"#{claim}\". That is a claim, not proof."
    record['approval'] ? "#{text} It #{local_history(record)}." : text
  end

  def local_history(record)
    approval = record['approval']
    return 'made here, never approved' unless approval

    date = self.class.clean(approval['at'][0, 10])
    return "changed since you approved it on #{date}" unless approval['how'] == 'landed'

    "changed since it was landed here on #{date}, which was not a yes from you"
  end

  # Only when an earlier sealed copy exists and still verifies.
  def change_lines(plan, with_diff:)
    last = earlier(plan.record)
    return [] unless last

    sealed = store.verify(last['digest'])
    changed = changed_since(plan)
    return [] if changed.empty?

    line = "Changed    #{changed.map { |rel| self.class.clean(rel) }.join(', ')}"
    with_diff ? [ "#{line} (diff below)", *diff(sealed, plan.snapshot.path) ] : [ line ]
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

  def record_yes(plan, host:, session:, how: 'terminal', **seen)
    store.with_lock do
      same_origin!(plan, read_record(plan.area, plan.slug, host:, session:))
      store.seal(plan.snapshot)
      store.write_record(plan.area, plan.slug, landing: nil, started: nil,
                                               approval: approval_of(plan, how:, host:, session:).merge(seen))
    end
  rescue PlanLayout::Refused => e
    raise refusal(e)
  end

  # Where a plan came from is on the screen but not in the digest, and an import
  # adds a folder from it to every prompt. So a yes, or a start, holds only for
  # the origin it was shown with.
  def same_origin!(plan, record)
    before, now = [ plan.record, record ].map { |one| one ? one['origin'] : { 'kind' => 'local' } }
    return if before == now

    raise Stop.new('moved', 'the plan was replaced by another import, so nothing was recorded', fix: 'start again')
  end

  def approval_of(plan, how:, host:, session:)
    { layout: PlanLayout::LAYOUT, digest: plan.snapshot.digest, files: PlanLayout.shas(plan.files),
      how:, at: store.now, host:, session: }
  end

  def tilde(path) = PlanPaths.tildeize(path)

  # Which of a run's pull requests carry the right Plan-Phase line. It reads
  # them with gh and never edits one.
  class PhaseLines
    FIELDS = 'number,url,title,body'
    PAGE = 100
    # GH_REPO would send a search to another repository than the folder's.
    ENVIRONMENT = { 'GH_PROMPT_DISABLED' => '1', 'GH_REPO' => nil }.freeze

    attr_reader :warnings

    # `seconds` is the time limit of one gh call.
    def initialize(ref, seconds: 30)
      @ref = ref
      @seconds = seconds
      @wrong = []
      @unreported = []
      @unchecked = []
      @warnings = []
    end

    def run(prs, repos, since:)
      named = prs.group_by { |_, url| url.downcase }.values.flat_map do |pairs|
        reported(pairs.map(&:first), pairs.first.last)
      end.map(&:downcase)
      repos.each { |repo| search(repo, since, named) }
      { wrong: @wrong, unreported: @unreported, unchecked: @unchecked }
    end

    private

    # The URLs this pull request goes by, so a search does not repeat it.
    def reported(phases, url)
      pr = gh('pr', 'view', url, '--json', FIELDS)
      unless pr.is_a?(Hash)
        unchecked(url, "could not check the Plan-Phase line of #{url}")
        return [ url ]
      end

      compare(phases, url, PlanPhaseTrailer.parse(pr['body']), pr['title'])
      [ url, pr['url'].to_s ]
    end

    # A pull request has one line, so one that landed several phases may name
    # any of them.
    def compare(phases, url, found, title)
      wanted = phases.map { |phase| "#{@ref}#Phase #{phase}" }
      return if wanted.include?(found)

      found &&= PlanRun.clean(found, SHOWN_LINE)
      line = PlanPhaseTrailer.line(wanted.first)
      @wrong << { pr: url, title: PlanRun.clean(title), found:, line: }
      has = found ? "carries #{found}" : 'has no valid Plan-Phase line'
      @warnings << "#{url} #{has}; its description must end with: #{line}"
    end

    def search(repo, since, named)
      shown = PlanRun.clean(repo, SHOWN_LINE)
      start = Time.iso8601(since.to_s)
      rows = gh('pr', 'list', '--author', '@me', '--state', 'all', '--limit', PAGE.to_s,
                '--json', "#{FIELDS},createdAt", dir: File.expand_path(repo))
      return unchecked(shown, "could not check all pull requests in #{shown}") unless rows.is_a?(Array)

      rows.each do |pr|
        next if Time.iso8601(pr['createdAt']) < start || named.include?(pr['url'].downcase)

        named << pr['url'].downcase
        unreported(pr)
      end
      unchecked(shown, "could not check all pull requests in #{shown}: only the newest #{PAGE}") if rows.size >= PAGE
    rescue ArgumentError, TypeError, NoMethodError
      unchecked(shown, "could not check all pull requests in #{shown}")
    end

    # Its phase is not known, so no exact line is offered.
    def unreported(pr)
      found = PlanPhaseTrailer.parse(pr['body'])
      mark =
        if found.nil? then 'no valid Plan-Phase line'
        elsif found.split('#').first == @ref then "this plan's ref, number not checked"
        else "another plan's ref"
        end
      url = PlanRun.clean(pr['url'], SHOWN_LINE)
      @unreported << { pr: url, title: PlanRun.clean(pr['title']), phase: 'unknown', mark: }
      @warnings << "#{url} (#{mark}, phase unknown) was opened while the run was going; may not belong to it"
    end

    def unchecked(what, warning)
      @unchecked << what
      @warnings << warning
    end

    # The parsed answer, or nil when gh is missing, fails, takes too long or
    # prints something else.
    def gh(*argv, dir: Dir.pwd)
      require_relative 'change_pr_facts'
      out, _, ok = ChangePrFacts.capture(ENVIRONMENT, [ 'gh', *argv ], @seconds, clean: false, chdir: dir)
      JSON.parse(out.force_encoding(Encoding::UTF_8).scrub) if ok
    rescue SystemCallError, JSON::ParserError, ChangePrFacts::TimedOut
      nil
    end
  end

  # Arguments, exit codes and printing: 0 done, 1 refused, 2 wrong usage,
  # 3 needs a yes.
  module CLI
    VERBS = %w[check approve challenge begin land refresh-begin refresh-copy refresh-finish stage finish export import
               list].freeze
    FLAGS = %w[--host --session].freeze
    VERB_FLAGS = { 'stage' => %w[--out --only --resume --landed], 'finish' => %w[--run --pr --repo],
                   'list' => %w[--area --json],
                   'export' => %w[--out --from], 'import' => %w[--as] }.freeze
    SWITCHES = %w[--json].freeze
    REPEATABLE = %w[only pr repo].freeze
    PR_PAIR = %r{\A([1-9][0-9]*)=(https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[1-9][0-9]*)\z}

    class Usage < StandardError; end

    def self.run(argv, out: $stdout, err: $stderr, stdin: $stdin, env: ENV, parents: nil, **deps)
      verb, area, slug, paths, flags = parse(argv.dup)
      runner = PlanRun.new(**deps)
      return approve(runner, area, slug, flags, out:, stdin:, env:, parents:) if verb == 'approve'

      report(runner, verb, area, slug, paths, flags, out:, env:)
    rescue Usage => e
      out.puts(JSON.generate('error' => e.message))
      err.puts("usage: cf plan #{VERBS[0..-2].join('|')} <area>/<slug> [--host HOST --session ID]; " \
               'refresh-copy also takes the paths to copy; stage takes --out DIR with --only TITLE, ' \
               '--resume RUN or --landed DIGEST; finish takes --run RUN with --pr N=URL and --repo PATH; ' \
               'export takes --out FILE and --from TEXT; import takes a file and --as <area>/<slug>; ' \
               'cf plan list [--area A] [--json]')
      2
    end

    def self.parse(args)
      verb = args.shift
      raise Usage, 'unknown_verb' unless VERBS.include?(verb)

      names, flags = words(verb, args)
      raise Usage, 'bad_host' if flags['host'] && !SkillCompiler::HOSTS.include?(flags['host'])

      verb_usage!(verb, flags)
      if verb == 'list'
        raise Usage, 'unknown_argument' unless names.empty?

        return [ verb, nil, nil, [], flags ]
      end
      if verb == 'import'
        raise Usage, 'file_required' unless names.size == 1

        return [ verb, nil, nil, names, flags ]
      end
      paths = verb == 'refresh-copy' ? names.drop(1) : []
      raise Usage, 'path_required' if verb == 'refresh-copy' && !names.empty? && paths.empty?

      [ verb, *ref(verb == 'refresh-copy' ? names.take(1) : names), paths, flags ]
    end

    # The plain words and the flags; a REPEATABLE one may be given more than once.
    def self.words(verb, args)
      allowed = FLAGS + VERB_FLAGS.fetch(verb, [])
      flags = {}
      names = []
      until args.empty?
        token = args.shift
        next names << token unless token.start_with?('-')

        raise Usage, 'unknown_flag' unless allowed.include?(token)

        key = token.delete_prefix('--')
        next flags[key] = true if SWITCHES.include?(token)

        value = args.shift
        raise Usage, 'value_required' if value.to_s.empty?

        REPEATABLE.include?(key) ? (flags[key] ||= []) << value : flags[key] = value
      end
      [ names, flags ]
    end

    def self.verb_usage!(verb, flags)
      raise Usage, 'run_required' if verb == 'finish' && !flags['run']
      raise Usage, 'bad_pr' unless flags.fetch('pr', []).all? { |pair| PR_PAIR.match?(pair) }
      return unless verb == 'stage'
      raise Usage, 'out_required' unless flags['out']
      return unless flags['landed']
      raise Usage, 'landed_takes_no_resume_or_only' if flags['resume'] || flags['only']
      raise Usage, 'bad_digest' unless flags['landed'].match?(PlanSeal::HEX)
    end

    def self.ref(names)
      raise Usage, 'ref_required' unless names.size == 1

      parts = names.first.split('/', -1)
      plain = parts.size == 2 && parts.all? { |name| !name.empty? && PlanPaths.slugify(name) == name }
      raise Usage, 'bad_ref' unless plain

      parts
    end

    # The verbs that answer with one JSON object, and list.
    def self.report(runner, verb, area, slug, paths, flags, out:, env:)
      from_env = env['CLAUDE_CODE_SESSION_ID'].to_s
      from_env = nil if from_env.empty?
      session = flags['session'] || from_env
      host = flags['host'] || (from_env && 'claude')
      raise Usage, 'host_required' if session && !host

      return runner.refresh_finish(area, slug, host:, session:, out:) if verb == 'refresh-finish'
      return list(runner, flags, out:, host:, session:) if verb == 'list'
      if verb == 'export'
        return runner.export(area, slug, host:, session:, out:, target: flags['out'], from: flags.fetch('from', ''))
      end

      code, body = dispatch(runner, verb, area, slug, paths, flags, host:, session:)
      out.puts(JSON.generate(body))
      code
    rescue Stop => e
      out.puts(JSON.generate({ ok: false, reason: e.reason, message: e.message, fix: e.fix, lines: e.lines }.compact))
      1
    end

    def self.dispatch(runner, verb, area, slug, paths, flags, host:, session:)
      case verb
      when 'begin' then runner.begin_plan(area, slug, host:, session:)
      when 'import' then runner.import(paths.first, as: flags['as'])
      when 'refresh-copy' then runner.refresh_copy(area, slug, paths, host:, session:)
      when 'finish'
        prs = flags.fetch('pr', []).map { |pair| PR_PAIR.match(pair).captures }
        runner.finish(area, slug, flags['run'], prs:, repos: flags.fetch('repo', []))
      when 'stage'
        out, landed = flags.values_at('out', 'landed')
        next_run = { only: flags.fetch('only', []), resume: flags['resume'] }
        return runner.stage_landed(area, slug, landed, out:, host:, session:) if landed

        runner.stage(area, slug, out:, host:, session:, **next_run)
      else runner.public_send(verb.tr('-', '_').to_sym, area, slug, host:, session:)
      end
    end

    def self.list(runner, flags, out:, host:, session:)
      area = flags['area'] || PlanPaths.infer_area(cwd: Dir.pwd)
      raise Usage, 'area_required' if area.nil?
      raise Usage, 'bad_area' if area.empty? || PlanPaths.slugify(area) != area

      plans = runner.list(area, host:, session:)
      if flags['json']
        out.puts(JSON.generate(ok: true, area:, plans:))
      elsif plans.empty?
        out.puts "No saved plans in #{area}."
      else
        plans.each { |plan| out.puts "#{PlanRun.clean(plan[:ref])}  #{plan[:date]}  #{plan[:status]}" }
      end
      0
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
