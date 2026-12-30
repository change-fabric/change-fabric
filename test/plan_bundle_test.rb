# frozen_string_literal: true

require_relative "support/plan_run_fixture"

# `cf plan export`: one file, stopped by a link or a home path, and written
# whatever private details it lists. Every plan here is made up.
class PlanBundleTest < Minitest::Test
  include PlanRunFixture

  # Built from parts, so this file holds no home path or secret of its own.
  HOME_PATH = [ "", "Users", "someone", "x" ].join("/")
  PASSWORD = "hunter2" + "swordfish"
  TERM = "Zebracorp"

  def setup
    super
    @terms = ENV.delete("CF_SENSITIVE_TERMS_FILE")
    FileUtils.mkdir_p(desktop)
  end

  def teardown
    ENV["CF_SENSITIVE_TERMS_FILE"] = @terms
    super
  end

  def desktop = File.join(@home, "Desktop")

  def written = Dir.glob(File.join(desktop, "*"), File::FNM_DOTMATCH).reject { |path| File.directory?(path) }

  def export(*flags) = cli("export", REF, *flags)

  def exported(*flags)
    status, out = export(*flags)
    assert_equal 0, status, out
    out
  end

  def bundle = JSON.parse(File.read(written.fetch(0)))

  def refused(reason, *flags)
    status, out = export(*flags)
    body = JSON.parse(out)
    assert_equal [ 1, reason ], [ status, body["reason"] ], out
    assert_empty written
    body
  end

  def test_the_document_holds_the_listed_files_and_the_digest_check_gives
    put("notes.txt", "not part of the plan\n")
    put("roast/round-1.json", "{}")
    put("diagrams/.DS_Store", "x")
    out = exported
    document = bundle
    assert_equal %w[cf.plan.bundle/1 fixed area example], document.values_at("format", "layout", "area", "slug")
    assert_equal [ "~/.claude/cf/plans/area/example", "" ], document.values_at("dir", "from")
    assert_equal @now.iso8601, document["exported_at"]
    assert_equal File.mtime(File.join(@dir, "plan.md")).to_i, document["plan_mtime"]
    assert_equal check[1]["digest"], document["digest"]
    assert_equal FILES.keys.sort, document["files"].map { |file| file["path"] }
    document["files"].each do |file|
      data = file["data"].unpack1("m0")
      assert_equal FILES[file["path"]].b, data
      assert_equal [ data.bytesize, Digest::SHA256.hexdigest(data) ], file.values_at("size", "sha256")
    end
    assert_equal "area-example-#{document['digest'][0, 8]}.cfplan.json", File.basename(written.fetch(0))
    assert_equal 0o600, File.stat(written.fetch(0)).mode & 0o777
    assert_includes out, "Anyone with this file can read the whole plan."
    assert_includes out, written.fetch(0)
    FILES.each_key { |rel| assert_includes out, rel }
    assert_includes out, "these files have no yes on this Mac"
  end

  def test_from_is_only_what_was_passed_and_an_approved_plan_has_no_yes_notice
    approved_plan
    out = exported("--from", "a made-up sender")
    assert_equal "a made-up sender", bundle["from"]
    refute_includes out, "no yes on this Mac"
  end

  def test_a_plan_outside_the_home_folder_has_no_dir
    root = File.realpath(Dir.mktmpdir)
    FileUtils.mkdir_p(File.join(root, "area"))
    FileUtils.mv(@dir, File.join(root, "area", "example"))
    ENV["CF_PLANS_ROOT"] = root
    exported
    assert_equal "", bundle["dir"]
  ensure
    FileUtils.remove_entry(root)
  end

  def test_a_link_anywhere_writes_nothing_and_is_named
    %w[inputs/link roast/link .hidden/link notes].each do |rel|
      path = File.join(@dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.symlink(@home, path)
      assert_includes refused("link")["message"], "example/#{rel}"
      File.delete(path)
    end
    exported
  end

  def test_checks_refusals_apply
    status, out = cli("export", "area/nothing")
    assert_equal [ 1, "missing" ], [ status, JSON.parse(out)["reason"] ]
    put("workflow.js", "// ===== ENGINE (do not edit) =====\n")
    refused("drive_plan")
    put("workflow.js", WORKFLOW)
    put("inputs/big", "")
    File.truncate(File.join(@dir, "inputs/big"), PlanLayout::MAX_BYTES + 1)
    refused("too_big")
    File.delete(File.join(@dir, "inputs/big"), File.join(@dir, "goal.md"))
    refused("incomplete")
  end

  def test_a_home_path_in_any_text_file_stops_and_names_the_line
    FILES.each_key do |rel|
      put(rel, "#{FILES[rel]}\n// see #{HOME_PATH}\n")
      line = FILES[rel].count("\n") + 2
      body = refused("home_path")
      assert_equal [ "#{rel}:#{line}" ], body["lines"], rel
      refute_includes JSON.generate(body), "someone"
      put(rel, FILES[rel])
    end
  end

  def test_a_home_path_after_an_escape_or_a_flag_is_still_found
    home = [ "", "home", "someone", "x" ].join("/")
    [ "\"Read:\\n#{HOME_PATH}\"", "\"Read:\\r#{HOME_PATH}\"", "\"\\t#{home}\"", "cc -I#{HOME_PATH}/inc", "--prefix#{home}", "file://#{HOME_PATH}",
      "DIR=#{home}" ].each do |text|
      put("inputs/run.sh", "#{text}\n")
      assert_equal [ "inputs/run.sh:1" ], refused("home_path")["lines"], text
    end
  end

  def test_this_machines_home_is_found_wherever_it_is_with_its_line
    FILES.each_key do |rel|
      put(rel, "#{FILES[rel]}\n// see /System/Volumes/Data#{@home}/x\n")
      assert_equal [ "#{rel}:#{FILES[rel].count("\n") + 2}" ], refused("home_path")["lines"], rel
      put(rel, FILES[rel])
    end
    put("inputs/run.sh", "#{@home}-other\n")
    exported
  end

  def test_a_refusal_does_not_quote_the_file
    put("story.json", %({"hero": "x", password=#{PASSWORD}9}))
    body = refused("incomplete")
    assert(body["lines"].any? { |line| line.end_with?("does NOT parse") }, body.inspect)
    refute_includes JSON.generate(body), PASSWORD
  end

  def test_paths_that_are_not_an_absolute_home_path_pass
    put("inputs/run.sh", "~/x src/home/page ./home/x my-app/home/page https://example.com/home/x\n")
    exported
  end

  def test_private_details_are_listed_without_the_text_and_the_file_is_written
    list = File.join(@home, "terms.txt")
    File.write(list, "#{TERM}\n")
    ENV["CF_SENSITIVE_TERMS_FILE"] = list
    token = "ghp_" + ("a1" * 12)
    put("inputs/run.sh", <<~TEXT)
      echo #{TERM}
      psql postgres://me:#{PASSWORD}@db.example.com/x
      psql postgres://me:#{PASSWORD}@localhost:5432/x
      redis://:#{PASSWORD}@host.docker.internal
      echo #{token}
      curl https://example.com:443/a@b
    TEXT
    out = exported
    [ "inputs/run.sh:1  sensitive term", "inputs/run.sh:2  password URL\n", "inputs/run.sh:3  password URL (local)",
      "inputs/run.sh:4  password URL (local)", "inputs/run.sh:5  provider token" ].each { |line| assert_includes out, line }
    refute_includes out, "inputs/run.sh:6"
    [ TERM, PASSWORD, token ].each { |secret| refute_includes out, secret }
    assert_equal 1, written.size
  end

  # Each value is made up and built from parts.
  def secret_lines
    word = "Zx9" + ("q7" * 10)
    { "DB_PASSWORD=#{word}" => "credential assignment", %({"client_secret": "#{word}"}) => "credential assignment",
      "AWS_SECRET_ACCESS_KEY=#{word}" => "credential assignment", "password: letmeinplease" => "credential assignment",
      "x #{'AK' + 'IA'}#{'A1' * 8}" => "aws access key", "Authorization: Bearer #{word}" => "bearer token",
      "-----BEGIN PGP " + "PRIVATE KEY BLOCK-----" => "secret or key", "-----BEGIN " + "PRIVATE KEY-----" => "private key",
      [ "ey" + "Jhbgciabc", "ey" + "Jhbgciabc", word ].join(".") => "jwt",
      "x #{'sk' + '_live_'}#{word}" => "secret or key", "x #{'gl' + 'pat-'}#{word}" => "secret or key",
      "x #{'AI' + 'za'}#{'a1' * 17}b" => "secret or key", "x #{'api' + 'key_'}#{'a1' * 10}_#{'b2' * 32}" => "secret or key",
      "https://#{word}@example.com/x.git" => "token in a URL",
      "https://hooks." + "slack.com/services/T0/B0/x" => "webhook URL",
      "postgres://me:hun/ter2@db.example.com" => "password URL", "postgres://me:p#w@db.example.com" => "password URL",
      "a://u:pw@db.example.com,b://u:pw@localhost" => "password URL", "a://u:pw@127.0.0.1/x" => "password URL (local)" }
  end

  def test_each_kind_of_secret_is_named_by_line_and_never_shown
    secrets = secret_lines
    put("inputs/run.sh", "#{secrets.keys.join("\n")}\n")
    out = exported
    secrets.each_with_index do |(text, kind), index|
      assert_includes out, "  inputs/run.sh:#{index + 1}  #{kind}\n"
      refute_includes out, text
    end
    assert_equal secrets.values.count("secret or key"), out.scan("  secret or key\n").size, "a named kind is not listed again"
  end

  def test_talk_about_secrets_and_placeholders_gives_no_warning
    put("inputs/run.sh", <<~TEXT)
      password: ask the owner
      const APP_TOKEN = process.env.APP_TOKEN
      MY_API_KEY=$API_KEY_2024 MY_SECRET=${SECRET_2} APP_TOKEN: <your-token-1>
      tokens: 1200000000 https://example.com:8080/a/@scope/x git@github.com:me/x.git https://me@example.com
    TEXT
    out = exported
    refute_includes out, "inputs/run.sh:"
    assert_includes out, "A scan misses things: read the files too."
  end

  def test_the_terms_checked_are_said_and_names_are_checked_too
    list = File.join(@home, "terms.txt")
    File.write(list, "#{TERM}\nOthercorp\n")
    ENV["CF_SENSITIVE_TERMS_FILE"] = list
    out = exported
    assert_includes out, "2 sensitive terms"
    refute_includes out, "holds a sensitive term"
    { [ "--from", TERM ] => nil, [] => "inputs/#{TERM}-rates.txt" }.each do |flags, rel|
      File.delete(*written)
      put(rel, "x\n") if rel
      assert_includes exported(*flags), "a file name, the plan's own name or --from holds a sensitive term"
    end
  end

  def test_a_terms_list_that_cannot_be_used_is_said_and_the_file_is_written
    list = File.join(@home, "terms.txt")
    File.binwrite(list, "Caf\xE9corp\n")
    folder = File.join(@home, "folder")
    FileUtils.mkdir_p(folder)
    [ list, folder ].each do |path|
      ENV["CF_SENSITIVE_TERMS_FILE"] = path
      assert_includes exported, "the sensitive terms list could not be read, so no term was checked"
      File.delete(*written)
    end
  end

  def test_a_changed_plan_loses_its_yes_and_files_it_names_are_listed
    approved_plan
    put("notes.csv", "x\n")
    put("plan.md", "#{FILES['plan.md']}\nRead notes.csv.\n")
    out = exported
    assert_includes out, "these files have no yes on this Mac"
    assert_includes out, "notes.csv is named by the plan and is not packed"
  end

  def test_utf_16_text_is_said_not_to_be_scanned
    put("inputs/wide.txt", "hello".encode("UTF-16LE").b)
    assert_match(/not scanned.*inputs\/wide\.txt/, exported)
  end

  def test_an_out_path_in_a_saved_plan_or_that_cannot_be_read_is_refused
    [ File.join(@dir, "inputs", "b.json"), "~nosuchuser-at-all/x" ].each { |path| refused("bad_out", "--out", path) }
    refute_path_exists File.join(@dir, "inputs", "b.json")
    refused("bad_out", "--out", File.join(@home, "nowhere", "x.json"))
  end

  def test_a_write_that_fails_part_way_leaves_nothing
    target = File.join(@home, "out.json")
    assert_raises(TypeError, NoMethodError) { PlanBundle.write(target, BasicObject.new) }
    refute_path_exists target
  end

  def test_a_file_that_is_not_text_is_packed_and_said_not_to_be_scanned
    put("diagrams/shot.png", "\x89PNG\r\n\x1A\n\xFF #{HOME_PATH}".b)
    out = exported
    assert_match(/PNGs cannot be scanned\): diagrams\/shot\.png/, out)
  end

  def test_the_size_cap_is_the_one_import_uses
    assert_equal PlanLayout::MAX_BYTES, PlanRun.new.instance_variable_get(:@bundle_max)
    exported
    size = File.size(written.fetch(0))
    File.delete(written.fetch(0))

    @deps = { bundle_max: size - 1 }
    message = refused("bundle_too_big")["message"]
    assert_includes message, "#{size} bytes"
    assert_includes message, "37 MB"

    @deps = { bundle_max: size }
    exported
    assert_equal size, File.size(written.fetch(0))
  end

  def test_an_existing_file_is_never_replaced
    target = File.join(@home, "out.json")
    File.write(target, "mine")
    status, out = export("--out", target)
    assert_equal [ 1, "exists", "mine" ], [ status, JSON.parse(out)["reason"], File.read(target) ]
    File.delete(target)
    File.symlink(File.join(@home, "elsewhere"), target)
    status, out = export("--out", target)
    assert_equal [ 1, "exists" ], [ status, JSON.parse(out)["reason"] ]
    refute_path_exists File.join(@home, "elsewhere")
    File.delete(target)
    exported("--out", target)
    assert_equal "cf.plan.bundle/1", JSON.parse(File.read(target))["format"]
    assert_empty written.grep(/cfplan/)
  end

  def test_no_desktop_asks_for_out
    FileUtils.remove_entry(desktop)
    refused("no_desktop")
  end

  def test_a_plan_whose_only_failure_is_the_resource_gate_is_exported
    put("workflow.js", WORKFLOW.gsub("await gate(", "await other("))
    assert_equal "needs_refresh", check[1]["reason"]
    assert_includes exported, "needs /cf:plan --refresh area/example"
  end

  def test_a_plan_that_needs_a_refresh_is_exported_and_names_the_unpacked_script
    put("workflow.js", WORKFLOW.sub(/^const LIVE_DIRS.*\n/, ""))
    put("tools/build.sh", "echo build\n")
    put("plan.md", "#{FILES['plan.md']}\nRun tools/build.sh.\n")
    out = exported
    assert_includes out, "needs /cf:plan --refresh area/example"
    assert_includes out, "uses the script tools/build.sh, which is not packed"
    refute_includes bundle["files"].map { |file| file["path"] }, "tools/build.sh"
  end
end
