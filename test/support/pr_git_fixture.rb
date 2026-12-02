# frozen_string_literal: true

require "fileutils"
require "open3"

# A local stand-in for a hosted repository and a PR against it: an origin repo
# with a base branch and a PR branch, and a checkout whose config rewrites the
# PR's https URL to that origin, so ChangePrFacts.local_change fetches from a
# file path. No network.
module PrGitFixture
  PR_REPO_URL = "https://github.com/acme/widgets.git"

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
  def build_pr_fixture(dir, url: PR_REPO_URL, base: { "README.md" => "a\n" }, pr_files: { "docs/a.md" => "x\n" })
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
    git!(checkout, "config", "url.#{origin}.insteadOf", url)
    { origin: origin, checkout: checkout, base_sha: base_sha, head_sha: head_sha }
  end
end
