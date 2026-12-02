# frozen_string_literal: true

require "fileutils"
require "open3"

# A local stand-in for a hosted repository and a PR against it: an origin repo
# with a base branch and a PR branch, and a checkout of it. ChangePrFacts
# fetches from `origin` through its remote_url test seam, never through git
# configuration. No network.
module PrGitFixture
  PR_URL = "https://github.com/acme/widgets/pull/612"

  def git!(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir, "-c", "user.email=t@t.test", "-c", "user.name=t", "-c", "commit.gpgsign=false", *args)
    raise "git #{args.join(' ')} failed: #{out}" unless status.success?

    out.strip
  end

  def write_files!(dir, files)
    files.each do |path, text|
      full = File.join(dir, path)
      FileUtils.mkdir_p(File.dirname(full))
      File.write(full, text)
    end
  end

  # { origin:, checkout:, base_sha:, head_sha: }: `main` holds `base`, branch
  # `pr` adds `pr_files` on top of it. The checkout has fetched neither the PR
  # head nor anything beyond a clone of main.
  def build_pr_fixture(dir, base: { "README.md" => "a\n" }, pr_files: { "docs/a.md" => "x\n" })
    origin = File.join(dir, "origin")
    FileUtils.mkdir_p(origin)
    git!(origin, "init", "-q", "-b", "main")
    write_files!(origin, base)
    git!(origin, "add", "-A")
    git!(origin, "commit", "-q", "-m", "base")
    base_sha = git!(origin, "rev-parse", "HEAD")
    git!(origin, "checkout", "-q", "-b", "pr")
    write_files!(origin, pr_files)
    git!(origin, "add", "-A")
    git!(origin, "commit", "-q", "-m", "pr")
    head_sha = git!(origin, "rev-parse", "HEAD")
    git!(origin, "checkout", "-q", "main")
    checkout = File.join(dir, "checkout")
    git!(dir, "clone", "-q", "--branch", "main", origin, checkout)
    { origin: origin, checkout: checkout, base_sha: base_sha, head_sha: head_sha }
  end

  # A gh stand-in answering only the API's ref for the base branch (the tip the
  # origin has right now), and nothing else.
  def fake_api(fx, branch: "main")
    lambda do |*args|
      raise ChangePrFacts::Unreadable, "unexpected gh call #{args.first(2)}" unless args.first == "api"

      "#{git!(fx[:origin], 'rev-parse', branch)}\n"
    end
  end
end
