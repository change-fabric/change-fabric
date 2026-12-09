# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "digest"
require "json"
require_relative "../scripts/change_autopilot_store"

class ChangeAutopilotStoreTest < Minitest::Test
  ID = "a" * 64

  def setup
    @dir = Dir.mktmpdir
    @store = ChangeAutopilotStore.new(root: @dir)
  end

  def teardown = FileUtils.remove_entry(@dir)

  def test_record_lookup_and_all
    @store.record(repo: "repo:x", autopilot_id: ID, proof: { "k" => 1 }, policy_sha: "p", recorded_by: "t")
    assert_equal({ "k" => 1 }, @store.lookup(repo: "repo:x", autopilot_id: ID)["proof"])
    assert_nil @store.lookup(repo: "repo:y", autopilot_id: ID)
    assert_equal 1, @store.all.size
  end

  def test_tombstone
    refute @store.ended?(ID)
    @store.end!(autopilot_id: ID, by: "agent", reason: "done")
    assert @store.ended?(ID)
    assert_equal "done", JSON.parse(File.read(File.join(@dir, "#{ID}.ended")))["reason"]
  end

  def test_a_bad_id_is_refused_and_reads_as_ended
    assert_raises(ArgumentError) { @store.end!(autopilot_id: "../x", by: "a", reason: "r") }
    assert @store.ended?("../x")
  end

  def test_ledger_appends_rows_and_is_not_a_receipt
    @store.append_ledger(ID, "gate" => "review")
    @store.append_ledger(ID, "gate" => "carve_out")
    assert_equal %w[review carve_out], @store.ledger(ID).map { |row| row["gate"] }
    assert_empty @store.all
    assert_empty @store.ledger("b" * 64)
  end

  def ledger_file = File.join(@dir, "#{ID}.jsonl")
  def checkpoint_file = File.join(@dir, "checkpoints", "#{ID}.json")
  def lines = File.binread(ledger_file).lines
  def write_lines(rows) = File.binwrite(ledger_file, rows.join)
  def three_rows = %w[review carve_out run_script].each { |gate| @store.append_ledger(ID, "gate" => gate) }

  def test_three_rows_link_from_genesis_to_the_previous_line_and_verify_after_reopening
    three_rows
    rows = lines.map { |line| JSON.parse(line) }
    assert_equal "0" * 64, rows[0]["prev"]
    assert_equal Digest::SHA256.hexdigest(lines[0].chomp), rows[1]["prev"]
    assert_equal Digest::SHA256.hexdigest(lines[1].chomp), rows[2]["prev"]
    canonical = JSON.generate(rows[2].except("row_sha256").sort.to_h)
    assert_equal Digest::SHA256.hexdigest(canonical), rows[2]["row_sha256"]
    assert_equal({ "rows" => 3, "row_sha256" => rows[2]["row_sha256"] }, JSON.parse(File.read(checkpoint_file)))
    verdict = ChangeAutopilotStore.new(root: @dir).verify_ledger(ID)
    assert_equal [ true, 3, 0, nil, rows[2]["row_sha256"] ], verdict.to_h.values_at(:ok, :rows, :unchained, :broken_line, :last_row_sha256)
  end

  def test_an_edited_field_breaks_the_chain_at_that_line
    three_rows
    edited = lines
    edited[1] = edited[1].sub('"carve_out"', '"prod"')
    write_lines(edited)
    verdict = @store.verify_ledger(ID)
    assert_equal [ false, 2, "row_sha256 does not match the row" ], verdict.to_h.values_at(:ok, :broken_line, :reason)
  end

  def test_an_edited_row_with_its_hash_recomputed_breaks_at_the_next_line
    three_rows
    edited = lines
    row = JSON.parse(edited[1]).merge("gate" => "prod")
    edited[1] = "#{JSON.generate(ChangeAutopilotStore.chain(row, edited[0].chomp))}\n"
    write_lines(edited)
    assert_equal [ 3, "prev does not match the previous line" ], @store.verify_ledger(ID).to_h.values_at(:broken_line, :reason)
  end

  def test_a_deleted_middle_row_breaks_at_the_line_that_followed_it
    three_rows
    write_lines(lines.values_at(0, 2))
    assert_equal [ false, 2, "prev does not match the previous line" ], @store.verify_ledger(ID).to_h.values_at(:ok, :broken_line, :reason)
  end

  def test_reordered_rows_break_at_the_first_moved_line
    three_rows
    write_lines(lines.values_at(0, 2, 1))
    assert_equal [ false, 2 ], @store.verify_ledger(ID).to_h.values_at(:ok, :broken_line)
  end

  def test_a_deleted_last_row_holds_as_a_chain_but_fails_against_the_checkpoint
    three_rows
    write_lines(lines.first(2))
    verdict = @store.verify_ledger(ID)
    assert_equal [ false, nil, "checkpoint mismatch: 2 rows, the checkpoint expects at least 3" ], verdict.to_h.values_at(:ok, :broken_line, :reason)
    assert_raises(ChangeAutopilotStore::LedgerBroken) { @store.append_ledger(ID, "gate" => "review") }
    assert_equal 2, lines.size
  end

  def test_a_replaced_last_row_fails_against_the_checkpoint_even_when_the_count_matches
    three_rows
    kept = lines.first(2)
    write_lines(kept + [ "#{JSON.generate(ChangeAutopilotStore.chain({ 'gate' => 'prod' }, kept[1].chomp))}\n" ])
    assert_equal "checkpoint mismatch: line 3 is not the checkpointed row", @store.verify_ledger(ID).reason
  end

  def test_a_deleted_ledger_under_a_checkpoint_fails_and_refuses_the_next_append
    three_rows
    File.delete(ledger_file)
    assert_equal [ false, 0 ], @store.verify_ledger(ID).to_h.values_at(:ok, :rows)
    assert_raises(ChangeAutopilotStore::LedgerBroken) { @store.append_ledger(ID, "gate" => "review") }
    refute File.exist?(ledger_file)
  end

  def test_a_truncated_tail_line_breaks_at_that_line
    three_rows
    File.truncate(ledger_file, File.size(ledger_file) - 10)
    assert_equal [ false, 3, "unterminated line" ], @store.verify_ledger(ID).to_h.values_at(:ok, :broken_line, :reason)
  end

  def test_a_torn_tail_past_the_checkpoint_is_trimmed_and_the_next_append_lands
    three_rows
    sound = File.binread(ledger_file)
    File.binwrite(ledger_file, "#{sound}{\"gate\":\"pro")
    assert_output(nil, /trimmed a torn last line \(12 bytes\)/) { @store.append_ledger(ID, "gate" => "prod") }
    assert_equal sound, File.binread(ledger_file).lines.first(3).join
    assert_equal [ true, 4 ], @store.verify_ledger(ID).to_h.values_at(:ok, :rows)
  end

  def test_a_torn_checkpointed_row_stays_broken_and_refuses_the_append
    three_rows
    File.truncate(ledger_file, File.size(ledger_file) - 1)
    torn = File.binread(ledger_file)
    assert_raises(ChangeAutopilotStore::LedgerBroken) { @store.append_ledger(ID, "gate" => "prod") }
    assert_equal torn, File.binread(ledger_file)
  end

  def test_verify_reports_a_recoverable_torn_tail_and_leaves_the_bytes
    three_rows
    File.open(ledger_file, "a") { |file| file.write("{\"ga") }
    torn = File.binread(ledger_file)
    assert_equal [ false, 4, "unterminated last line, recoverable on next append" ],
                 @store.verify_ledger(ID).to_h.values_at(:ok, :broken_line, :reason)
    assert_equal torn, File.binread(ledger_file)
  end

  def test_a_legacy_ledger_with_a_torn_tail_and_no_checkpoint_recovers
    write_lines([ "{\"gate\":\"review\"}\n", "{\"gate\":\"car" ])
    assert_output(nil, /\(12 bytes\)/) { @store.append_ledger(ID, "gate" => "run_script") }
    assert_equal "{\"gate\":\"review\"}\n", lines[0]
    assert_equal [ true, 2, 1 ], @store.verify_ledger(ID).to_h.values_at(:ok, :rows, :unchained)
  end

  def test_a_corrupt_line_is_returned_by_ledger_and_fails_verify
    three_rows
    corrupted = lines
    corrupted[1] = "not json\n"
    write_lines(corrupted)
    assert_equal [ "review", { "corrupt" => true, "line" => 2 }, "run_script" ],
                 @store.ledger(ID).map { |row| row["corrupt"] ? row : row["gate"] }
    assert_equal [ 2, "unparsable line" ], @store.verify_ledger(ID).to_h.values_at(:broken_line, :reason)
  end

  def test_a_missing_ledger_with_no_checkpoint_is_an_empty_valid_ledger
    assert_empty @store.ledger(ID)
    assert_equal [ true, 0, nil ], @store.verify_ledger(ID).to_h.values_at(:ok, :rows, :last_row_sha256)
    missing = File.join(@dir, "never")
    assert ChangeAutopilotStore.new(root: missing).verify_ledger(ID).ok
    refute File.exist?(missing)
  end

  def test_an_unreadable_or_malformed_checkpoint_fails_closed
    @store.append_ledger(ID, "gate" => "review")
    [ "not json", JSON.generate("rows" => 0, "row_sha256" => "a" * 64), JSON.generate("rows" => 1, "row_sha256" => "short") ].each do |text|
      File.write(checkpoint_file, text)
      assert_equal [ false, "checkpoint unreadable" ], @store.verify_ledger(ID).to_h.values_at(:ok, :reason), text
      assert_raises(ChangeAutopilotStore::LedgerBroken) { @store.append_ledger(ID, "gate" => "review") }
    end
    assert_equal 1, lines.size
  end

  def test_a_pre_chain_file_reports_its_unchained_prefix_and_chains_from_its_last_line
    write_lines([ "{\"gate\":\"review\"}\n", "{\"gate\":\"carve_out\"}\n" ])
    @store.append_ledger(ID, "gate" => "run_script")
    assert_equal Digest::SHA256.hexdigest("{\"gate\":\"carve_out\"}"), JSON.parse(lines[2])["prev"]
    verdict = @store.verify_ledger(ID)
    assert_equal [ true, 3, 2 ], verdict.to_h.values_at(:ok, :rows, :unchained)
  end

  def test_an_unchained_row_after_the_chain_started_breaks_it
    @store.append_ledger(ID, "gate" => "review")
    File.open(ledger_file, "a") { |file| file.write("{\"gate\":\"prod\"}\n") }
    assert_equal [ 2, "prev does not match the previous line" ], @store.verify_ledger(ID).to_h.values_at(:broken_line, :reason)
  end

  def test_a_failed_append_raises_and_leaves_ledger_and_checkpoint_as_they_were
    @store.append_ledger(ID, "gate" => "review")
    before = File.read(checkpoint_file)
    File.chmod(0o400, ledger_file)
    assert_raises(Errno::EACCES) { @store.append_ledger(ID, "gate" => "carve_out") }
    assert_equal 1, lines.size
    assert_equal before, File.read(checkpoint_file)
  ensure
    File.chmod(0o600, ledger_file)
  end

  def test_a_failed_checkpoint_write_raises_and_takes_the_appended_row_back_out
    @store.append_ledger(ID, "gate" => "review")
    File.chmod(0o500, File.dirname(checkpoint_file))
    assert_raises(Errno::EACCES) { @store.append_ledger(ID, "gate" => "carve_out") }
    assert_equal [ "review" ], @store.ledger(ID).map { |row| row["gate"] }
    assert @store.verify_ledger(ID).ok
  ensure
    File.chmod(0o700, File.dirname(checkpoint_file))
  end

  def test_two_stores_appending_at_once_both_land_on_one_valid_chain
    stores = [ ChangeAutopilotStore.new(root: @dir), ChangeAutopilotStore.new(root: @dir) ]
    stores.each_with_index.map do |store, which|
      Thread.new { 25.times { |n| store.append_ledger(ID, "gate" => "review", "n" => "#{which}-#{n}") } }
    end.each(&:join)
    expected = (0..1).flat_map { |which| (0...25).map { |n| "#{which}-#{n}" } }.sort
    assert_equal expected, ChangeAutopilotStore.new(root: @dir).ledger(ID).map { |row| row["n"] }.sort
    assert_equal [ true, 50 ], ChangeAutopilotStore.new(root: @dir).verify_ledger(ID).to_h.values_at(:ok, :rows)
  end

  def test_published_root_is_recorded_per_autopilot
    Dir.mktmpdir do |dir|
      store = ChangeAutopilotStore.new(root: dir)
      assert_nil store.published_root("a" * 64)
      store.mark_published("a" * 64, root: "/some/checkout")
      assert_equal "/some/checkout", store.published_root("a" * 64)
      assert_nil store.published_root("b" * 64)
      File.write(File.join(dir, "#{'c' * 64}.published"), "not json")
      assert_equal "", store.published_root("c" * 64)
    end
  end

  def test_a_renewal_marker_round_trips_under_its_own_extension_and_is_not_a_receipt
    at = Time.utc(2026, 12, 2, 10, 0, 0)
    assert_nil @store.renewal(ID)
    @store.mark_renewal(ID, request_id: "req-1", expires_at: at + 3600, at: at)
    assert_equal({ request_id: "req-1", expires_at: at + 3600, at: at }, @store.renewal(ID))
    assert File.file?(File.join(@dir, "#{ID}.renewal"))
    assert_empty @store.all
  end

  def test_an_unreadable_renewal_marker_reads_as_none_and_a_bad_id_is_refused
    File.write(File.join(@dir, "#{ID}.renewal"), "not json")
    assert_nil @store.renewal(ID)
    File.write(File.join(@dir, "#{ID}.renewal"), JSON.generate("request_id" => "r", "expires_at" => "soon", "at" => "now"))
    assert_nil @store.renewal(ID)
    assert_raises(ArgumentError) { @store.mark_renewal("../x", request_id: "r", expires_at: Time.now) }
  end
end
