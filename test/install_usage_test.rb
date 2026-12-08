# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "open3"
require "rbconfig"

# `install.rb --help` used to run a full install, because the installer read
# no arguments. A help flag must print usage only, and any other argument
# must be refused, with nothing written under HOME either way.
class InstallUsageTest < Minitest::Test
  INSTALL = File.expand_path("../install.rb", __dir__)

  def run_installer(*args)
    Dir.mktmpdir do |home|
      env = { "HOME" => home, "XDG_CONFIG_HOME" => File.join(home, ".config") }
      out, err, status = Open3.capture3(env, RbConfig.ruby, INSTALL, *args)
      written = Dir.glob(File.join(home, "**", "*"), File::FNM_DOTMATCH).reject { |p| File.basename(p).match?(/\A\.\.?\z/) }
      return [ out, err, status.exitstatus, written ]
    end
  end

  def test_help_prints_usage_and_installs_nothing
    %w[--help -h help].each do |flag|
      out, _err, code, written = run_installer(flag)
      assert_equal 0, code, flag
      assert_match(/usage: ruby install\.rb/, out, flag)
      assert_empty written, "#{flag} wrote #{written.first(3)}"
    end
  end

  def test_an_unknown_argument_is_refused_and_installs_nothing
    _out, err, code, written = run_installer("--dry-run")
    assert_equal 2, code
    assert_match(/unknown argument "--dry-run"; nothing was installed/, err)
    assert_match(/usage: ruby install\.rb/, err)
    assert_empty written
  end

  def test_help_mixed_with_an_unknown_argument_is_refused
    _out, err, code, written = run_installer("--help", "--force")
    assert_equal 2, code
    assert_match(/unknown argument "--force"/, err)
    assert_empty written
  end
end
