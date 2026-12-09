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
    'Rakefile' => %w[test/run_report_test.rb],
    'install.rb' => %w[test/install_test.rb test/install_githooks_test.rb],
    'scripts/cf_cli.rb' => %w[test/cf_doctor_test.rb test/cf_doctor_hooks_path_test.rb],
    'scripts/cf_doctor.rb' => %w[test/cf_doctor_hooks_path_test.rb],
    'scripts/changed_tests.rb' => %w[test/changed_tests_empty_selection_test.rb]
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
      explicit = EXPLICIT.fetch(rel, []).select { |test| File.file?(File.join(root, test)) }
      next explicit unless rel.end_with?('.rb')
      next File.file?(File.join(root, rel)) ? [ rel ] : [] if rel.match?(%r{\Atest/.+_test\.rb\z})

      explicit + Dir.glob("test/**/#{File.basename(rel, '.rb')}_test.rb", base: root)
    end.uniq.sort
  end

  # What a commit of `paths` runs, as [kind, files]. :none only for an empty
  # list. :docs when every path is markdown outside skills/ and not CHANGE.md.
  # :files when every path maps to a test. Anything else (YAML, shell, a
  # Dockerfile, a skill, a Ruby file with no test) is :full, with the unmapped
  # paths, so a change no test covers never passes having run nothing.
  def selection(root, paths)
    return [ :none, [] ] if paths.empty?
    return [ :docs, DOCS_TESTS ] if paths.all? { |rel| docs?(rel) }

    unmapped = paths.reject { |rel| docs?(rel) }.select { |rel| for_paths(root, [ rel ]).empty? }
    return [ :full, unmapped ] unless unmapped.empty?

    files = for_paths(root, paths)
    files |= DOCS_TESTS if paths.any? { |rel| docs?(rel) }
    [ :files, files.sort ]
  end

  def docs?(rel) = rel.end_with?('.md') && rel != 'CHANGE.md' && !rel.start_with?('skills/')

  # The full suite, behind the machine-wide suite lock where the repo has one.
  def full_command(root)
    lock = File.file?(File.join(root, 'scripts/suite_lock.rb')) ? 'ruby scripts/suite_lock.rb -- ' : ''
    "#{lock}bundle exec rake test"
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

  def staged(root)
    out, status = Open3.capture2('git', '-C', root, 'diff', '--cached', '--name-only', '--diff-filter=ACMR')
    status.success? ? out.lines(chomp: true) : []
  end
end

if $PROGRAM_NAME == __FILE__
  root = Dir.pwd
  $stdout.sync = true # exec drops a buffered line
  case ARGV.first
  when 'ci-runs-suite' then exit(ChangedTests.ci_runs_suite?(root) ? 0 : 1)
  when 'staged'
    kind, files = ChangedTests.selection(root, ChangedTests.staged(root))
    case kind
    when :none
      puts '[changed-tests] nothing staged'
      exit 0
    when :full
      puts "[changed-tests] no test maps to: #{files.join(' ')}"
      if SuitePassCache.hit?(root, SuitePassCache.index_tree(root))
        puts '[changed-tests] the full suite already passed for the staged tree (suite-pass cache hit)'
        exit 0
      end
      puts '[changed-tests] running the full suite'
      exec(ChangedTests.full_command(root))
    else
      puts "[changed-tests] #{files.size} test file(s): #{files.join(' ')}"
      exec(ChangedTests.command(root, files))
    end
  else
    warn 'usage: changed_tests.rb ci-runs-suite | staged'
    exit 2
  end
end
