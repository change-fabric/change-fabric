# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "tmpdir"
require "fileutils"
require_relative "../install"
require_relative "../scripts/skill_providers"

class InstallProvidersTest < Minitest::Test
  def setup = @dir = Dir.mktmpdir
  def teardown = FileUtils.remove_entry(@dir)

  def skill(name, front)
    dir = File.join(@dir, name)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "SKILL.md"), "---\nname: cf:#{name}\n#{front}---\nbody\n")
    dir
  end

  def test_collects_providers_per_skill
    dirs = [ skill("image", "providers: [openai]\n"), skill("walk", "providers: [openai, gemini]\n"), skill("plain", "") ]
    assert_equal({ "openai" => %w[cf:image cf:walk], "gemini" => %w[cf:walk] }, SkillProviders.collect(dirs))
  end

  def test_reads_utf8_skills_without_a_utf8_locale
    dir = skill("status", "providers: [openai]\n")
    File.write(File.join(dir, "SKILL.md"), "---\nname: cf:status\nproviders: [openai]\n---\nWidth \u2264 80\n")
    script = "require \"./scripts/skill_providers\"; p SkillProviders.collect([ARGV[0]])"
    out = IO.popen({ "LANG" => "C", "LC_ALL" => "C" }, [ RbConfig.ruby, "-e", script, dir ], chdir: File.expand_path("..", __dir__), err: [ :child, :out ], &:read)
    assert_includes out, "cf:status"
  end

  def test_unknown_provider_fails_loudly
    err = assert_raises(SkillProviders::UnknownProvider) { SkillProviders.collect([ skill("x", "providers: [acme]\n") ]) }
    assert_includes err.message, "cf:x declares unknown provider \"acme\""
  end

  def test_the_repo_declares_the_paid_skills
    repo = File.expand_path("..", __dir__)
    required = SkillProviders.collect(Dir.glob(File.join(repo, "skills", "*")).select { |p| File.directory?(p) })
    assert_equal %w[cf:image cf:imagine cf:prototype cf:roast cf:walkthrough], required["openai"]
    assert_equal %w[cf:music cf:narrate cf:roast cf:walkthrough], required["elevenlabs"]
    assert_equal %w[cf:b-roll cf:walkthrough], required["gemini"]
    assert_equal %w[cf:pulse], required["typesafe"]
  end

  def test_install_records_required_providers_and_reports_them
    home = Dir.mktmpdir
    paths = Install::Paths.new(repo: File.expand_path("..", __dir__), home: home)
    out, = capture_io { Install::Installer.new(paths: paths, ruby: "/usr/bin/ruby").install }
    data = JSON.parse(File.read(File.join(paths.runtime_root, "installation.json")))
    assert_includes data.dig("required_providers", "gemini"), "cf:b-roll"
    assert_match(/paid providers required: .*gemini \(cf:b-roll, cf:walkthrough\)/, out)
    assert_includes out, "Run cf:enroll to add keys; paid skills run it on demand."
    refute_includes out, "prompted at SessionStart"
    assert File.file?(File.join(paths.state_root, "config", "providers.yml"))
    # The checkout's own tags vary (CI fetches none); the tagged case is tested on a temp repo below.
    assert_equal Install::SourceVersion.of(paths.repo).slice("source_version", "source_sha"), data.slice("source_version", "source_sha")
    assert_equal "checkout", data["source_channel"]
    assert_match(/\A[0-9a-f]{40}\z/, data["source_sha"])
  ensure
    FileUtils.remove_entry(home)
  end

  def test_source_version_for_a_homebrew_keg_is_the_formula_version
    keg = File.join(@dir, "opt", "homebrew", "Cellar", "change-fabric", "0.66.0", "libexec")
    FileUtils.mkdir_p(keg)
    assert_equal({ "source_version" => "0.66.0", "source_sha" => nil, "source_channel" => "brew" }, Install::SourceVersion.of(keg))
  end

  def test_source_version_is_absent_for_an_unknown_source
    assert_equal({}, Install::SourceVersion.of(@dir))
  end

  def git!(*args) = assert(system("git", "-C", @dir, "-c", "user.email=t@example.test", "-c", "user.name=t", *args), args.join(" "))

  def init_repo!
    git!("init", "-q")
    git!("commit", "-q", "--allow-empty", "-m", "x")
  end

  def test_source_version_for_a_tagged_checkout_is_git_describe
    init_repo!
    git!("tag", "-a", "skills/v1.2.3", "-m", "v")
    git!("tag", "-a", "other/v9.9.9", "-m", "v")
    data = Install::SourceVersion.of(@dir)
    assert_equal "skills/v1.2.3", data["source_version"]
    assert_equal "checkout", data["source_channel"]
    git!("commit", "-q", "--allow-empty", "-m", "y")
    assert_match(/\Askills\/v1\.2\.3-1-g[0-9a-f]+\z/, Install::SourceVersion.of(@dir)["source_version"])
    assert_match(/\A[0-9a-f]{40}\z/, data["source_sha"])
  end

  def test_source_version_for_a_checkout_without_tags_records_the_sha_only
    init_repo!
    data = Install::SourceVersion.of(@dir)
    assert_nil data["source_version"]
    assert_match(/\A[0-9a-f]{40}\z/, data["source_sha"])
  end
end
