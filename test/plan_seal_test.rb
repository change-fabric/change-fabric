# frozen_string_literal: true

require_relative "test_helpers"
require_relative "#{File.expand_path('../scripts', __dir__)}/plan_seal"

class PlanSealTest < Minitest::Test
  FILES = { "plan.md" => "plan\n", "inputs/a/run.sh" => "echo\n" }.freeze

  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @store = PlanSeal.new(root: File.join(@tmp, "sealed-plans"), clock: -> { Time.utc(2026, 1, 2, 3, 4, 5) })
  end

  def teardown
    Dir.glob(File.join(@tmp, "**", "*"), File::FNM_DOTMATCH).each do |path|
      File.chmod(0o700, path) if File.directory?(path) && !File.symlink?(path)
    end
    FileUtils.remove_entry(@tmp)
  end

  def sealed
    snapshot = @store.snapshot(FILES)
    @store.with_lock { @store.seal(snapshot) }
    snapshot.digest
  end

  def mode(path) = File.stat(path).mode & 0o777

  def leftovers = Dir.children(@store.root).grep(/\A\.tmp-/)

  def damaged(digest)
    assert_equal "damaged", assert_raises(PlanLayout::Refused) { @store.verify(digest) }.reason
  end

  def test_a_seal_is_read_only_and_verifies
    digest = sealed
    path = @store.folder(digest)
    assert_equal PlanLayout.digest(PlanLayout.shas(FILES)), digest
    assert_equal [ 0o500, 0o500, 0o500 ], [ path, "#{path}/inputs", "#{path}/inputs/a" ].map { |dir| mode(dir) }
    assert_equal [ 0o400, 0o400 ], FILES.keys.map { |rel| mode(File.join(path, rel)) }
    assert_equal path, @store.verify(digest)
    assert_empty leftovers
  end

  def test_sealing_the_same_bytes_again_reuses_the_folder
    first = sealed
    assert_equal first, sealed
    assert_empty leftovers
  end

  def test_a_tampered_file_does_not_verify_and_is_not_repaired
    digest = sealed
    file = File.join(@store.folder(digest), "plan.md")
    File.chmod(0o600, file)
    File.write(file, "other\n")
    damaged(digest)
    assert_raises(PlanLayout::Refused) { sealed }
    assert_equal "other\n", File.read(file)
  end

  def test_a_missing_extra_or_linked_file_does_not_verify
    digest = sealed
    path = @store.folder(digest)
    File.chmod(0o700, path)
    File.write(File.join(path, ".extra"), "x")
    damaged(digest)
    File.delete(File.join(path, ".extra"))
    File.delete(File.join(path, "plan.md"))
    damaged(digest)
    File.write(File.join(@tmp, "outside"), FILES["plan.md"])
    File.symlink(File.join(@tmp, "outside"), File.join(path, "plan.md"))
    damaged(digest)
    damaged("0" * 64)
  end

  def test_a_snapshot_changed_before_the_seal_is_refused
    snapshot = @store.snapshot(FILES)
    file = File.join(snapshot.path, "plan.md")
    File.chmod(0o600, file)
    File.write(file, "swapped\n")
    assert_raises(PlanLayout::Refused) { @store.with_lock { @store.seal(snapshot) } }
    refute File.exist?(@store.folder(snapshot.digest))
  end

  def test_a_failed_or_discarded_snapshot_leaves_nothing
    assert_raises(SystemCallError) { @store.snapshot("inputs/a" => "x", "inputs/a/b" => "x") }
    assert_empty leftovers
    @store.discard(@store.snapshot(FILES).path)
    assert_empty leftovers
  end

  def approval(digest)
    { layout: "fixed", digest: digest, files: {}, how: "terminal", at: @store.now, host: nil, session: nil }
  end

  def write(**fields) = @store.with_lock { @store.write_record("area", "slug", **fields) }

  def record = @store.record("area", "slug")

  def test_no_record_file_is_nil_and_a_record_is_private
    assert_nil record
    write(approval: approval("a" * 64))
    assert_equal 0o600, mode(@store.record_path("area", "slug"))
    assert_equal "2026-01-02T03:04:05Z", record["approval"]["at"]
    assert_equal({ "kind" => "local" }, record["origin"])
  end

  def test_a_write_keeps_origin_and_other_fields_and_moves_a_replaced_approval_to_history
    write(approval: approval("a" * 64))
    path = @store.record_path("area", "slug")
    File.write(path, JSON.generate(record.merge("origin" => { "kind" => "import", "from" => "someone" })))
    write(started: { session: "s", at: "t" })
    write(approval: approval("b" * 64))
    assert_equal({ "kind" => "import", "from" => "someone" }, record["origin"])
    assert_equal({ "session" => "s", "at" => "t" }, record["started"])
    assert_equal [ [ "a" * 64, "terminal" ] ], record["history"].map { |entry| entry.values_at("digest", "how") }
    write(approval: approval("b" * 64))
    assert_equal 1, record["history"].size
    assert_empty Dir.glob("#{path}.*")
  end

  def test_a_record_that_cannot_be_used_is_refused_and_never_overwritten
    write(approval: approval("a" * 64))
    path = @store.record_path("area", "slug")
    good = File.read(path)
    bad = [ good[0, good.size / 2], "not json", "[]", good.sub('"slug": "slug"', '"slug": "other"'),
            JSON.generate("v" => 1, "area" => "area", "slug" => "slug") ]
    bad.each do |text|
      File.write(path, text)
      assert_equal "record_damaged", assert_raises(PlanLayout::Refused) { record }.reason, text
      assert_raises(PlanLayout::Refused) { write(approval: approval("b" * 64)) }
      assert_equal text, File.read(path)
    end
    File.delete(path)
    File.symlink(File.join(@tmp, "gone"), path)
    assert_raises(PlanLayout::Refused) { record }
  end

  def test_a_record_with_a_bad_approval_history_or_origin_is_refused
    write(approval: approval("a" * 64))
    path = @store.record_path("area", "slug")
    good = record
    yes = good["approval"]
    { "approval" => [ yes.merge("how" => "guessed"), yes.merge("digest" => "abc"), yes.except("files"),
                      yes.except("at"), "yes" ],
      "history" => [ [ { "digest" => "abc" } ], [ "x" ], {} ],
      "origin" => [ { "kind" => "elsewhere" }, "local" ],
      "landing" => [ "x" ], "started" => [ "x" ] }.each do |field, values|
      values.each do |value|
        File.write(path, JSON.generate(good.merge(field => value)))
        error = assert_raises(PlanLayout::Refused, "#{field}: #{value.inspect}") { record }
        assert_equal "record_damaged", error.reason
      end
    end
    File.write(path, JSON.generate(good))
    assert_equal good, record
  end

  def test_plan_names_must_be_slugs
    assert_raises(ArgumentError) { @store.record("..", "slug") }
    assert_raises(ArgumentError) { @store.record("area", "") }
  end

  def test_writes_need_the_lock_and_the_lock_is_exclusive
    assert_raises(RuntimeError) { @store.write_record("area", "slug", approval: nil) }
    snapshot = @store.snapshot(FILES)
    assert_raises(RuntimeError) { @store.seal(snapshot) }
    @store.with_lock do
      File.open(File.join(@store.root, ".lock"), "r") do |other|
        refute other.flock(File::LOCK_EX | File::LOCK_NB)
      end
    end
  end
end
