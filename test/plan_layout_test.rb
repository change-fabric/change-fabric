# frozen_string_literal: true

require_relative "test_helpers"
require_relative "#{File.expand_path('../scripts', __dir__)}/plan_layout"
require_relative "support/rendered_workflow"

class PlanLayoutTest < Minitest::Test
  LISTED = %w[plan.md goal.md workflow.js story.json story/a.json diagrams/a.svg diagrams/b/c.svg
              inputs/run.sh inputs/data/x.csv].freeze
  UNLISTED = %w[notes.md run.log story/a.txt story/deep/a.json roast/round-1.json other/plan.md
                .DS_Store diagrams/.DS_Store inputs/.hidden].freeze

  def setup
    @root = File.realpath(Dir.mktmpdir)
    @dir = File.join(@root, "area", "slug")
    FileUtils.mkdir_p(@dir)
    LISTED.each { |rel| put(rel, "#{rel}\n") }
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def put(rel, body)
    FileUtils.mkdir_p(File.dirname(File.join(@dir, rel)))
    File.write(File.join(@dir, rel), body)
  end

  def digest = PlanLayout.digest(PlanLayout.shas(PlanLayout.read(@dir)))

  def refused(reason)
    error = assert_raises(PlanLayout::Refused) { PlanLayout.read(@dir) }
    assert_equal reason, error.reason
    error
  end

  def test_reads_exactly_the_listed_files_with_their_bytes
    UNLISTED.each { |rel| put(rel, "x\n") }
    files = PlanLayout.read(@dir)
    assert_equal LISTED.sort, files.keys.sort
    assert_equal "story/a.json\n", files["story/a.json"]
  end

  def test_an_unlisted_file_leaves_the_digest_alone
    before = digest
    UNLISTED.each { |rel| put(rel, "x\n") }
    assert_equal before, digest
  end

  def test_one_byte_in_any_listed_file_changes_the_digest
    LISTED.each do |rel|
      before = digest
      put(rel, "#{rel}!")
      refute_equal before, digest, rel
    end
  end

  def test_the_digest_text_names_the_layout_and_sorts_by_path
    text = "cf.plan/1 fixed\n222  a\n111  b\n"
    assert_equal Digest::SHA256.hexdigest(text), PlanLayout.digest("b" => "111", "a" => "222")
  end

  def test_a_link_is_refused_wherever_a_listed_thing_can_be
    %w[plan.md story.json diagrams/a.svg inputs/link].each do |rel|
      path = File.join(@dir, rel)
      FileUtils.rm_f(path)
      File.symlink("/etc/hosts", path)
      refused("link")
      File.delete(path)
      put(rel, "x\n")
    end
    FileUtils.rm_rf(File.join(@dir, "inputs"))
    File.symlink(@root, File.join(@dir, "inputs"))
    refused("link")
  end

  def test_an_unlisted_link_is_skipped
    File.symlink("/etc/hosts", File.join(@dir, "notes.md"))
    assert_equal LISTED.sort, PlanLayout.read(@dir).keys.sort
  end

  def test_a_linked_area_or_plan_folder_is_refused_but_a_linked_root_is_not
    linked_root = "#{@root}-link"
    File.symlink(@root, linked_root)
    assert_equal LISTED.size, PlanLayout.read(File.join(linked_root, "area", "slug")).size

    File.symlink(@dir, File.join(@root, "area", "other"))
    File.symlink(File.join(@root, "area"), File.join(@root, "linked-area"))
    [ %w[area other], %w[linked-area slug] ].each do |parts|
      error = assert_raises(PlanLayout::Refused) { PlanLayout.read(File.join(@root, *parts)) }
      assert_equal "link", error.reason
    end
  ensure
    FileUtils.rm_f(linked_root)
  end

  def test_a_fifo_or_a_folder_in_a_core_place_is_refused
    File.mkfifo(File.join(@dir, "inputs", "pipe"))
    refused("special")
    File.delete(File.join(@dir, "inputs", "pipe"))
    File.delete(File.join(@dir, "goal.md"))
    Dir.mkdir(File.join(@dir, "goal.md"))
    refused("special")
  end

  def test_unsafe_names_are_refused
    [ "inputs/has space", "inputs/a\e[31m", "diagrams/\u00e9.svg" ].each do |rel|
      put(rel, "x")
      refused("name")
      File.delete(File.join(@dir, rel))
    end
    refute PlanLayout.safe?("inputs/../plan.md")
    refute PlanLayout.safe?("/etc/hosts")
    refute PlanLayout.safe?("inputs/.hidden")
    refute PlanLayout.safe?("inputs/#{'a' * 200}")
    assert PlanLayout.safe?("inputs/data/x.csv")
    assert PlanLayout.safe?("inputs/#{'d/' * 6}x")
    refute PlanLayout.safe?("inputs/#{'d/' * 7}x")
  end

  # A case-insensitive disk cannot hold both, so the listing is made to say so.
  def test_two_names_that_differ_only_in_case_are_refused
    put("diagrams/twin.svg", "x")
    File.write(File.join(@dir, "diagrams", "TWIN.svg"), "x")
    real = Dir.method(:children)
    Dir.singleton_class.remove_method(:children)
    Dir.define_singleton_method(:children) do |path, **options|
      names = real.call(path, **options)
      names.include?("twin.svg".b) ? names | [ "TWIN.svg".b ] : names
    end
    refused("name")
  ensure
    if real
      Dir.singleton_class.remove_method(:children)
      Dir.define_singleton_method(:children, real)
    end
  end

  def test_the_entry_cap_counts_files_and_folders
    # LISTED plus the five folders: story, diagrams, diagrams/b, inputs, inputs/data.
    (PlanLayout::MAX_ENTRIES - LISTED.size - 5).times { |i| put("inputs/n#{i}", "") }
    assert PlanLayout.read(@dir)
    put("inputs/one-too-many", "")
    refused("too_big")
  end

  def test_the_size_cap_adds_up_across_files
    used = LISTED.sum { |rel| "#{rel}\n".bytesize }
    put("inputs/big", "")
    File.truncate(File.join(@dir, "inputs", "big"), PlanLayout::MAX_BYTES - used)
    assert PlanLayout.read(@dir)
    put("inputs/more", "x")
    refused("too_big")
  end

  def test_phase_titles_come_from_the_literal_meta_block_only
    text = "const x = { title: \"no\" }\nexport const meta = {\n  phases: [ { title: \"One\" }, { title: \"Two\" } ],\n}\n" \
           "const y = { title: \"no\" }\n"
    assert_equal %w[One Two], PlanLayout.phase_titles(text)
  end
  def template
    File.read(RenderedWorkflow.path(File.expand_path("../skills/plan/reference/workflow-template.js", __dir__)))
  end

  def problems(text, refs: [ "area/slug" ], files: [ "plan.md" ])
    PlanLayout.workflow_problems(text, refs: refs, files: files)
  end

  def without(text, line)
    assert_includes text, line
    text.sub(line, "")
  end

  def test_the_template_follows_the_contract_and_each_part_is_required
    assert_empty problems(template)
    PlanLayout::CONTRACT_LINES.each do |line|
      refute_empty problems(without(template, line)), line
      refute_empty problems(template.sub(line, "// #{line}")), "commented out: #{line}"
    end
    [ "pathRule() +", "MERGE_LINE +", PlanLayout::NO_MERGE, "const INPUTS = {}" ].each do |part|
      refute_empty problems(without(template, part)), part
    end
  end

  def test_a_workflow_may_not_name_its_own_plan
    [ "area/slug", "sender/old-name" ].each do |ref|
      text = "#{template}// see ~/plans/#{ref}/notes\n"
      refute_empty problems(text, refs: [ "area/slug", "sender/old-name" ]), ref
    end
    assert_empty problems("#{template}// area/slug-two\n")
  end

  def test_inputs_must_be_strict_json_naming_sealed_files
    with = ->(value) { template.sub("const INPUTS = {}", "const INPUTS = #{value}") }
    files = [ "inputs/a.sh", "plan.md" ]
    assert_empty problems(with.call(%({\n  "tools/a.sh": "inputs/a.sh"\n})), files: files)
    [ %({"a.sh": "plan.md"}), %({"a.sh": "inputs/gone.sh"}), %({"../a.sh": "inputs/a.sh"}),
      %({'a.sh': 'inputs/a.sh'}), %({"a.sh": "inputs/a.sh",}), %({ /* c */ }), %({"a.sh": 1}) ].each do |value|
      refute_empty problems(with.call(value), files: files), value
    end
  end

  def test_only_is_trusted_for_the_template_shape_and_nothing_hand_written
    assert PlanLayout.only_supported?(template)
    refute PlanLayout.only_supported?("#{template}phase(\"Extra\")\n")
    refute PlanLayout.only_supported?(template.sub('{ title: "PHASE TWO TITLE" },', ""))
    PlanLayout::ONLY_LINES.each { |line| refute PlanLayout.only_supported?(without(template, line)), line }
    refute PlanLayout.only_supported?(template.sub("for (const spec of PHASES)", "for (const spec of OTHER)"))
  end

  def test_judged_reads_either_marker_at_the_start_of_a_line
    heading = "### Judged decisions (unreviewed)"
    [ "## Judged decisions (unreviewed)", "###### Judged decisions (unreviewed)", "#{heading}\r\n",
      "Answered by: judge", "  - Answered by: judge (roast)", "- item\n  ```\n  x\n  ```\n#{heading}",
      "```\nx\n  ```\n#{heading}", "```\n#{heading}", "```\nAnswered by: judge\n```" ].each do |text|
      assert PlanLayout.judged?("# Plan\n#{text}\n".b), text.inspect
    end
    refute PlanLayout.judged?("Use `#{heading}` and `Answered by: judge` for judged entries.\n")
  end

  def test_outside_files_are_the_named_ones_the_list_leaves_out
    %w[tools/seed.sh tools/bin notes.md unnamed.sh roast/x.sh .hidden.sh].each { |rel| put(rel, "x\n") }
    File.chmod(0o755, File.join(@dir, "tools", "bin"))
    text = "run seed.sh, bin, notes.md, x.sh, .hidden.sh and inputs/run.sh"
    found = PlanLayout.outside_files(@dir, [ text ], {})
    assert_equal [ [ "notes.md", false ], [ "tools/bin", true ], [ "tools/seed.sh", true ] ],
                 found.map { |file| [ file.path, file.script ] }
    assert_equal [ "notes.md", "tools/bin" ],
                 PlanLayout.outside_files(@dir, [ text ], { "tools/seed.sh" => "inputs/run.sh" }).map(&:path)
  end
end
