# frozen_string_literal: true

require 'open3'
require 'shellwords'

# The test files a change touches, for the local gates (the pre-commit hook and
# the stage 1 push gate). When CI already runs the full suite on every pull
# request, running it again on each commit and each push costs about 25 minutes
# apiece on one machine-wide lock and proves nothing CI does not. The local
# gates then run only these files and CI keeps the full run.
module ChangedTests
  WORKFLOWS = '.github/workflows/*.{yml,yaml}'
  CI_SUITE = /\brake test\b/
  LOADER = "ARGV.each { |f| require File.expand_path(f) }"

  module_function

  # True when a workflow in the repo runs `rake test`: the full suite is CI's.
  def ci_runs_suite?(root)
    Dir.glob(File.join(root, WORKFLOWS)).any? { |path| File.read(path).match?(CI_SUITE) }
  end

  # A changed test file anywhere under test/ stands for itself; any other
  # changed Ruby file maps to every test/**/<basename>_test.rb that exists.
  def for_paths(root, paths)
    paths.flat_map do |rel|
      next [] unless rel.end_with?('.rb')
      next File.file?(File.join(root, rel)) ? [ rel ] : [] if rel.match?(%r{\Atest/.+_test\.rb\z})

      Dir.glob("test/**/#{File.basename(rel, '.rb')}_test.rb", base: root)
    end.uniq.sort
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
  case ARGV.first
  when 'ci-runs-suite' then exit(ChangedTests.ci_runs_suite?(root) ? 0 : 1)
  when 'staged'
    files = ChangedTests.for_paths(root, ChangedTests.staged(root))
    if files.empty?
      puts '[changed-tests] no test file maps to the staged files'
      exit 0
    end
    puts "[changed-tests] #{files.size} test file(s): #{files.join(' ')}"
    exec(ChangedTests.command(root, files))
  else
    warn 'usage: changed_tests.rb ci-runs-suite | staged'
    exit 2
  end
end
