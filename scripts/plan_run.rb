#!/usr/bin/env ruby
# frozen_string_literal: true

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
# and the yes a person types in their own terminal. Plan files are only ever
# read as text here; nothing in them is run.
class PlanRun
  CODE_ALPHABET = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'
  CODE_LENGTH = 6
  CODE_SECONDS = 15 * 60
  OLD_DAYS = 14
  DRIVE_LINE = /^\/\/ ===== ENGINE/
  LAUNCHER_MARKER = '# change-fabric managed launcher'
  SHOWN = 80
  SHOWN_LINE = 200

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

  Plan = Data.define(:area, :slug, :dir, :files, :snapshot, :record)

  def self.clean(text, max = SHOWN)
    text.to_s.dup.force_encoding(Encoding::UTF_8).scrub.gsub(/[\p{Cc}\p{Cf}]/, '')[0, max]
  end

  attr_reader :store

  def initialize(store: nil, clock: -> { Time.now.utc }, code: nil)
    @clock = clock
    @store = store || PlanSeal.new(clock: clock)
    @code = code || -> { Array.new(CODE_LENGTH) { CODE_ALPHABET[SecureRandom.random_number(CODE_ALPHABET.size)] }.join }
  end

  def check(area, slug, host:, session:)
    plan = load_plan(area, slug, host:, session:)
    age = age_days(plan.dir)
    result = { ref: "#{area}/#{slug}", digest: plan.snapshot.digest, files: plan.files.keys.sort,
               age_days: age, notices: notices(age) }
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

  def approve_command(area, slug, host:, session:)
    flags = session ? [ '--host', host, '--session', session ] : []
    words = [ 'approve', "#{area}/#{slug}", *flags ].map { |word| Shellwords.escape(word) }.join(' ')
    return "cf plan #{words}" if managed_launcher?

    "#{Shellwords.escape(ruby_path)} ~/.claude/cf/bin/plan_run.rb #{words}"
  end

  private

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

  # Reads the folder once, then tests the snapshot of those bytes. The caller
  # discards the snapshot.
  def load_plan(area, slug, host:, session:)
    dir = PlanPaths.plan_dir(area, slug)
    found!(dir)
    files = PlanLayout.read(dir)
    drive!(files)
    snapshot = store.snapshot(files)
    complete!(dir, snapshot)
    record = read_record(area, slug, host:, session:)
    done = true
    Plan.new(area:, slug:, dir:, files:, snapshot:, record:)
  rescue PlanLayout::Refused => e
    raise refusal(e)
  rescue SystemCallError => e
    raise Stop.new('incomplete', self.class.clean(e.message, SHOWN_LINE), fix: "make #{dir} readable")
  ensure
    store.discard(snapshot.path) if snapshot && !done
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

  def complete!(dir, snapshot)
    paths = %w[goal.md plan.md workflow.js].map { |name| File.join(snapshot.path, name) }
    result = PlanCheck.run(*paths)
    return if result.ok?

    lines = result.lines.map { |line| self.class.clean(line.gsub(snapshot.path, tilde(dir)), SHOWN_LINE) }
    incomplete!(lines)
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

  def diff(before, after)
    text, = Open3.capture2('git', 'diff', '--no-index', '--no-ext-diff', '--no-textconv', '--no-color',
                           '--', before, after)
    text = text.dup.force_encoding(Encoding::UTF_8).scrub
    text = text.gsub(before.delete_prefix('/'), 'approved').gsub(after.delete_prefix('/'), 'now')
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
      store.write_record(plan.area, plan.slug, landing: nil, started: nil, approval: {
        layout: PlanLayout::LAYOUT, digest: plan.snapshot.digest, files: PlanLayout.shas(plan.files),
        how: 'terminal', at: store.now, host: host, session: session
      })
    end
  rescue PlanLayout::Refused => e
    raise refusal(e)
  end

  def tilde(path) = PlanPaths.tildeize(path)

  # Arguments, exit codes and printing: 0 done, 1 refused, 2 wrong usage,
  # 3 needs a yes.
  module CLI
    VERBS = %w[check approve].freeze
    FLAGS = %w[--host --session].freeze

    class Usage < StandardError; end

    def self.run(argv, out: $stdout, err: $stderr, stdin: $stdin, env: ENV, parents: nil, **deps)
      verb, area, slug, flags = parse(argv.dup)
      runner = PlanRun.new(**deps)
      return approve(runner, area, slug, flags, out:, stdin:, env:, parents:) if verb == 'approve'

      check(runner, area, slug, flags, out:, env:)
    rescue Usage => e
      out.puts(JSON.generate('error' => e.message))
      err.puts('usage: cf plan check|approve <area>/<slug> [--host HOST --session ID]')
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

      [ verb, *ref(names), flags ]
    end

    def self.ref(names)
      raise Usage, 'ref_required' unless names.size == 1

      parts = names.first.split('/', -1)
      plain = parts.size == 2 && parts.all? { |name| !name.empty? && PlanPaths.slugify(name) == name }
      raise Usage, 'bad_ref' unless plain

      parts
    end

    def self.check(runner, area, slug, flags, out:, env:)
      from_env = env['CLAUDE_CODE_SESSION_ID'].to_s
      from_env = nil if from_env.empty?
      session = flags['session'] || from_env
      host = flags['host'] || (from_env && 'claude')
      raise Usage, 'host_required' if session && !host

      code, body = runner.check(area, slug, host:, session:)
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
