# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "json"
require_relative "../scripts/explainer_sources"

# sources.json for a plan dir: every heading with its GitHub slug and line
# span, the Decisions and Phases sections, and the plan's visuals.
class ExplainerSourcesTest < Minitest::Test
  PLAN = File.expand_path("fixtures/explainer/plan", __dir__)

  def sources = @sources ||= ExplainerSources.for_plan(PLAN)

  def heading(slug) = sources["headings"].find { |h| h["slug"] == slug }

  def test_headings_carry_github_slugs_and_spans
    decisions = heading("decisions-settled-do-not-re-litigate")
    assert_equal [ 2, 5, 10 ], decisions.values_at("level", "start", "end")
    assert_equal [ 16, 29 ], heading("phases").values_at("start", "end")
    assert_equal [ 22, 25 ], heading("phase-2-read-through-client").values_at("start", "end")
    assert_equal [ 1, 36 ], heading("lantern-cache-a-read-through-cache-for-the-demo-catalog").values_at("start", "end")
  end

  def test_names_the_decisions_and_phases_sections
    assert_equal({ "decisions" => "decisions-settled-do-not-re-litigate", "phases" => "phases" }, sources["sections"])
  end

  def test_lists_visuals_with_phase_tags_and_digests
    visual = sources["visuals"].first
    assert_equal "diagrams/flow.svg", visual["path"]
    assert_equal "flow", visual["type"]
    assert_equal "all", visual["phases"]
    assert_match(/\A\h{64}\z/, visual["sha256"])
  end

  def test_records_the_plan_digest
    assert_match(/\Asha256:\h{64}\z/, sources.dig("source", "plan_digest"))
  end

  def test_slug_rules
    assert_equal "phase-1-pdf-page-size-kwargs", ExplainerSources.slug("Phase 1: PDF page size kwargs")
    assert_equal "verify-opus", ExplainerSources.slug("Verify (opus)")
    assert_equal "a-b", ExplainerSources.slug("`a` b")
  end

  def test_repeated_headings_and_fences
    found = ExplainerSources.headings([ "# A\n", "```\n", "# not a heading\n", "```\n", "## Notes\n", "## Notes\n" ])
    assert_equal %w[a notes notes-1], found.map { |h| h["slug"] }
    assert_equal [ 1, 6 ], found.first.values_at("start", "end")
  end

  def test_cli_writes_sources_json_into_the_out_dir
    Dir.mktmpdir do |out|
      assert_output(/sources\.json/) { assert_equal 0, ExplainerSources.main([ "--plan", PLAN, "--out", out ]) }
      assert_equal 1, JSON.parse(File.read(File.join(out, "sources.json")))["schema"]
    end
  end

  BASE = "a" * 40
  HEAD = "b" * 40
  MERGE_BASE = "c" * 40

  DIFF = <<~DIFF
    diff --git a/lib/old.rb b/lib/new.rb
    similarity index 80%
    rename from lib/old.rb
    rename to lib/new.rb
    --- a/lib/old.rb
    +++ b/lib/new.rb
    @@ -3 +3,2 @@ def a
    -old
    +new
    +more
    diff --git a/lib/gone.rb b/lib/gone.rb
    deleted file mode 100644
    --- a/lib/gone.rb
    +++ /dev/null
    @@ -1,4 +0,0 @@
    -a
    -b
    -c
    -d
  DIFF

  # Stub for gh and git: answers by command prefix, records every call.
  class Stub
    attr_reader :calls

    def initialize(have_objects: true)
      @calls = []
      @have = have_objects
    end

    def call(argv, _dir)
      @calls << argv.join(" ")
      case argv.first(2).join(" ")
      when "gh pr" then [ JSON.generate("number" => 12, "title" => "T", "baseRefOid" => BASE, "headRefOid" => HEAD), true ]
      when "gh repo" then [ "acme/widgets\n", true ]
      when "git cat-file" then [ "", @have ]
      when "git fetch" then [ "", true ]
      when "git merge-base" then [ "#{MERGE_BASE}\n", true ]
      when "git rev-parse" then [ "#{argv[3][/\A\w+/] == "v1" ? BASE : HEAD}\n", true ]
      when "git diff" then [ DIFF, true ]
      else [ "", false ]
      end
    end
  end

  def test_pr_source_diffs_from_the_merge_base_and_records_spans
    stub = Stub.new
    pr = ExplainerSources.for_pr(12, repo: "/tmp/r", runner: stub)
    assert_equal %w[pr acme/widgets 12 b], [ pr.dig("source", "kind"), pr.dig("source", "repo"), pr.dig("source", "number").to_s, pr.dig("source", "head")[0] ]
    assert_equal MERGE_BASE, pr.dig("source", "base")
    assert_includes stub.calls, "git diff -M --unified=0 --no-color #{MERGE_BASE} #{HEAD}"
    refute(stub.calls.any? { |c| c.start_with?("git fetch") })
  end

  def test_rename_and_deletion_spans
    files = ExplainerSources.for_pr(12, repo: "/tmp/r", runner: Stub.new)["files"]
    renamed, gone = files
    assert_equal [ "lib/new.rb", "lib/old.rb", [ [ 3, 4 ] ], [ [ 3, 3 ] ] ], renamed.values_at("path", "old_path", "added", "deleted")
    assert_equal [ "lib/gone.rb", [], [ [ 1, 4 ] ] ], gone.values_at("path", "added", "deleted")
  end

  def test_missing_objects_are_fetched
    stub = Stub.new(have_objects: false)
    ExplainerSources.for_pr(12, repo: "/tmp/r", runner: stub)
    assert_includes stub.calls, "git fetch origin #{BASE} #{HEAD}"
  end

  def test_range_source_uses_the_first_ref_as_given
    range = ExplainerSources.for_range("v1..v2", repo: "/tmp/r", runner: Stub.new)
    assert_equal [ "range", BASE, HEAD ], range["source"].values_at("kind", "base", "head")
    assert_raises(ExplainerSources::Error) { ExplainerSources.for_range("nodots", repo: "/tmp/r", runner: Stub.new) }
  end

  def test_a_failing_command_is_an_error
    failing = ->(_argv, _dir) { [ "", false ] }
    assert_raises(ExplainerSources::Error) { ExplainerSources.for_pr(1, repo: "/tmp/r", runner: failing) }
  end

  def test_range_endpoints_may_contain_dots
    range = ExplainerSources.for_range("v1.0.0..v2.0.0", repo: "/tmp/r", runner: Stub.new)
    assert_equal [ "range", BASE, HEAD ], range["source"].values_at("kind", "base", "head")
    assert_raises(ExplainerSources::Error) { ExplainerSources.for_range("v1.0.0...v2.0.0", repo: "/tmp/r", runner: Stub.new) }
  end

  def test_cli_pr_and_range_write_into_the_out_dir
    Dir.mktmpdir do |out|
      assert_output(/sources\.json/) { assert_equal 0, ExplainerSources.main([ "--pr", "12", "--repo", "/tmp", "--out", out ], runner: Stub.new) }
      assert_equal "pr", JSON.parse(File.read(File.join(out, "sources.json")))["source"]["kind"]
    end
    Dir.mktmpdir do |out|
      assert_output(/sources\.json/) { assert_equal 0, ExplainerSources.main([ "--range", "v1..v2", "--repo", "/tmp", "--out", out ], runner: Stub.new) }
    end
  end

  def test_cli_wants_exactly_one_source
    assert_output(nil, /usage/) { assert_equal 2, ExplainerSources.main([]) }
    assert_output(nil, /usage/) { assert_equal 2, ExplainerSources.main([ "--pr", "1", "--plan", PLAN ]) }
  end

  def test_scratch_dir_is_keyed_by_repo_and_pr_or_range
    pr = { "source" => { "kind" => "pr", "repo" => "acme/widgets", "number" => 12 } }
    range = { "source" => { "kind" => "range", "repo" => "acme/widgets", "base" => "a" * 40, "head" => "b" * 40 } }
    assert_match %r{/\.claude/cf/explainers/acme-widgets/pr-12\z}, ExplainerSources.scratch_dir(pr)
    assert_match %r{/acme-widgets/range-aaaaaaaa-bbbbbbbb\z}, ExplainerSources.scratch_dir(range)
  end
end
