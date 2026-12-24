# frozen_string_literal: true

require 'open3'
require 'shellwords'
require_relative 'suite_pass_cache'

# The test files a change touches, for the local gates (the pre-commit hook and
# the stage 1 push gate). When CI already runs the full suite on every pull
# request, running it again on each commit and each push costs about 25 minutes
# apiece on one machine-wide lock and proves nothing CI does not. The local
# gates then run only these files and CI keeps the full run.
module ChangedTests
  WORKFLOWS = '.github/workflows/*.{yml,yaml}'
  CI_SUITE = /\brake test\b/
  LOADER = "ARGV.each { |f| require File.expand_path(f) }"
  # A docs-only commit runs these two by name instead of the suite.
  DOCS_TESTS = %w[test/docs_check_test.rb test/change_schema_spec_test.rb].freeze
  # Files whose covering tests the basename rule cannot find (non-Ruby files,
  # or tests named for the behavior rather than the file). Each adds to, never
  # replaces, the basename match; a listed test that does not exist is dropped.
  EXPLICIT = {
    '.githooks/pre-commit' => %w[test/pre_commit_hook_test.rb],
    'CHANGE.md' => %w[test/change_schema_spec_test.rb test/change_merge_guard_test.rb test/change_policy_authority_test.rb],
    'Rakefile' => %w[test/rakefile_test.rb test/run_report_test.rb test/suite_pass_cache_test.rb test/test_run_test.rb test/test_shards_test.rb],
    'install.rb' => %w[test/install_test.rb test/install_githooks_test.rb],
    'scripts/cf_cli.rb' => %w[test/cf_doctor_test.rb test/cf_doctor_hooks_path_test.rb],
    'scripts/cf_doctor.rb' => %w[test/cf_doctor_hooks_path_test.rb],
    'scripts/changed_tests.rb' => %w[test/changed_tests_empty_selection_test.rb],
    'scripts/goal_links.rb' => %w[test/live_sessions_test.rb test/queue_goal_test.rb],
    'scripts/inbox_team_projects.rb' => %w[test/inbox_team_client_test.rb],
    'scripts/machine_queue.rb' => %w[test/live_sessions_test.rb test/queue_goal_test.rb test/suite_lock_test.rb],
    'scripts/queue_goal.rb' => %w[test/suite_lock_test.rb],
    'scripts/skill_detect.rb' => %w[test/live_sessions_test.rb],
    **%w[line machine stopping store waiter].to_h { |part| [ "scripts/suite_lock/#{part}.rb", %w[test/queue_goal_test.rb test/suite_lock_test.rb] ] },
    # The inventory gate, the lane plan and the shard weights read the manifest.
    'test/manifest.yml' => %w[test/test_manifest_test.rb test/test_run_test.rb test/test_shards_test.rb]
  }.freeze

  module_function

  # True when a workflow in the repo runs `rake test`: the full suite is CI's.
  def ci_runs_suite?(root)
    Dir.glob(File.join(root, WORKFLOWS)).any? { |path| File.read(path).match?(CI_SUITE) }
  end

  # A changed test file anywhere under test/ stands for itself; any other
  # changed Ruby file maps to every test/**/<basename>_test.rb that exists,
  # plus any EXPLICIT tests for that path.
  def for_paths(root, paths)
    paths.flat_map do |rel|
      mapped = explicit(root, rel)
      next mapped unless rel.end_with?('.rb')
      next File.file?(File.join(root, rel)) ? [ rel ] : [] if test_file?(rel)

      mapped + Dir.glob("test/**/#{File.basename(rel, '.rb')}_test.rb", base: root)
    end.uniq.sort
  end

  # What a commit runs, as [kind, files]. `paths` are added or modified,
  # `deleted` are removed, `renamed_from` are the old paths of renames.
  #   :none           nothing staged
  #   :deleted_tests  only test files were removed: nothing left to run
  #   :docs           every path is markdown outside skills/ and not CHANGE.md
  #   :files          every path maps to a test
  #   :full           anything else, with the unmapped paths
  # A deleted test file needs no run. Any other deleted code path is unmapped:
  # neither its basename test nor its EXPLICIT tests are all of what loaded it. A rename's old path counts like a changed file:
  # its basename and EXPLICIT tests run beside the new path's, and with none
  # it is unmapped.
  def selection(root, paths, deleted: [], renamed_from: [])
    gone_tests, deleted = deleted.partition { |rel| test_file?(rel) }
    moved_tests, renamed_from = renamed_from.partition { |rel| test_file?(rel) }
    all = paths + deleted + renamed_from
    return [ :deleted_tests, gone_tests + moved_tests ] if all.empty? && !(gone_tests + moved_tests).empty?
    return [ :none, [] ] if all.empty?
    return [ :docs, DOCS_TESTS ] if all.all? { |rel| docs?(rel) }

    code = ->(list) { list.reject { |rel| docs?(rel) } }
    unmapped = code.(paths + renamed_from).select { |rel| for_paths(root, [ rel ]).empty? } +
               code.(deleted)
    return [ :full, unmapped ] unless unmapped.empty?

    files = for_paths(root, paths + renamed_from)
    files |= DOCS_TESTS if all.any? { |rel| docs?(rel) }
    [ :files, files.sort ]
  end

  def test_file?(rel) = rel.match?(%r{\Atest/.+_test\.rb\z})

  def explicit(root, rel) = EXPLICIT.fetch(rel, []).select { |test| File.file?(File.join(root, test)) }

  def docs?(rel) = rel.end_with?('.md') && rel != 'CHANGE.md' && !rel.start_with?('skills/')

  # The full suite, behind the machine-wide suite lock where the repo has one.
  # `max_wait` (seconds) caps the lock wait; past it suite_lock exits 75 and
  # names the holder.
  def full_command(root, max_wait: nil)
    return 'bundle exec rake test' unless File.file?(File.join(root, 'scripts/suite_lock.rb'))

    wait = max_wait ? " --max-wait #{Integer(max_wait)}" : ''
    "ruby scripts/suite_lock.rb#{wait} -- bundle exec rake test"
  end

  # Loads the files in one process. Never `rake test`, whose green run records
  # a full-suite pass (see the Rakefile).
  # test/git_fixture.rb is preloaded only where it exists: it is this repo's
  # helper, and the gate also runs in repos that have none.
  def command(root, files)
    preload = File.file?(File.join(root, 'test/git_fixture.rb')) ? ' -rgit_fixture' : ''
    # Rake's test task puts lib on the load path; keep it when the repo has one.
    lib = File.directory?(File.join(root, 'lib')) ? ' -Ilib' : ''
    "bundle exec ruby -w#{lib} -Itest#{preload} -e #{LOADER.shellescape} #{files.shelljoin}"
  end

  # The staged changes as selection's keywords: { paths:, deleted:, renamed_from: }.
  # A rename lists its new path under paths and its old one under renamed_from.
  def staged(root)
    out, status = Open3.capture2('git', '-C', root, '-c', 'core.quotePath=false', 'diff', '--cached', '--name-status', '-M', '--diff-filter=ACMRD')
    changes = { paths: [], deleted: [], renamed_from: [] }
    return changes unless status.success?

    out.each_line(chomp: true) do |line|
      code, *names = line.split("\t")
      case code[0]
      when 'D' then changes[:deleted] << names[0]
      when 'R'
        changes[:renamed_from] << names[0]
        changes[:paths] << names[1]
      else changes[:paths] << names[0]
      end
    end
    changes
  end
end

if $PROGRAM_NAME == __FILE__
  root = Dir.pwd
  $stdout.sync = true # exec drops a buffered line
  case ARGV.first
  when 'ci-runs-suite' then exit(ChangedTests.ci_runs_suite?(root) ? 0 : 1)
  when 'staged'
    max_wait = ARGV[1] == '--max-wait' ? ARGV[2] : nil
    changes = ChangedTests.staged(root)
    kind, files = ChangedTests.selection(root, changes[:paths], deleted: changes[:deleted], renamed_from: changes[:renamed_from])
    case kind
    when :none
      puts '[changed-tests] nothing staged'
      exit 0
    when :deleted_tests
      puts "[changed-tests] only removed test files, nothing to run: #{files.join(' ')}"
      exit 0
    when :full
      puts "[changed-tests] no test maps to: #{files.join(' ')}"
      if SuitePassCache.hit?(root, SuitePassCache.index_tree(root))
        puts '[changed-tests] the full suite already passed for the staged tree (suite-pass cache hit)'
        exit 0
      end
      puts '[changed-tests] running the full suite'
      exec(ChangedTests.full_command(root, max_wait: max_wait))
    else
      puts "[changed-tests] #{files.size} test file(s): #{files.join(' ')}"
      exec(ChangedTests.command(root, files))
    end
  else
    warn 'usage: changed_tests.rb ci-runs-suite | staged [--max-wait SECONDS]'
    exit 2
  end
end
