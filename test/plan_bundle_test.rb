# frozen_string_literal: true

require_relative "support/plan_run_fixture"
require_relative "support/rendered_workflow"

# `cf plan export`: one file, stopped by a link or a home path, and written
# whatever private details it lists. `cf plan import`: a hostile file is refused
# with its own reason and leaves nothing behind. Every plan here is made up.
class PlanBundleTest < Minitest::Test
  include PlanRunFixture

  # Ruby keeps the last of two methods with one name, and says so only with -w.
  def test_no_method_of_the_plan_scripts_is_defined_twice
    path = File.expand_path("../scripts/plan_run.rb", __dir__)
    out, status = Open3.capture2e(RbConfig.ruby, "-w", "-e", "require ARGV[0]", path)
    assert status.success?, out
    assert_empty out.lines.grep(%r{/plan_\w+\.rb:.*method redefined})
  end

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

  # ---- import ----

  NEW = "their/plan"

  def entry(rel, body, **over)
    bytes = body.b
    { "path" => rel, "size" => bytes.bytesize, "sha256" => Digest::SHA256.hexdigest(bytes),
      "data" => [ bytes ].pack("m0") }.merge(over.transform_keys(&:to_s))
  end

  # A document that imports cleanly; each hostile case changes one thing.
  def document(files = FILES, **over)
    shas = files.transform_values { |body| Digest::SHA256.hexdigest(body.b) }
    { "format" => "cf.plan.bundle/1", "layout" => "fixed", "area" => "their", "slug" => "plan",
      "dir" => "~/.claude/cf/plans/their/plan", "from" => "a made-up sender", "exported_at" => @now.iso8601,
      "plan_mtime" => 1_767_322_800, "digest" => PlanLayout.digest(shas),
      "files" => files.map { |rel, body| entry(rel, body) } }.merge(over.transform_keys(&:to_s))
  end

  def bundle_file(document, name = "in.cfplan.json")
    File.join(@home, name).tap { |path| File.binwrite(path, document.is_a?(String) ? document : JSON.generate(document)) }
  end

  def import(path, *flags)
    status, out = cli("import", path, *flags)
    [ status, JSON.parse(out) ]
  end

  def imports(path, *flags)
    status, body = import(path, *flags)
    assert_equal 0, status, body.inspect
    body
  end

  def plans = File.join(@home, ".claude", "cf", "plans")
  def store_root = File.join(@home, ".claude", "cf", "sealed-plans")
  def plan_folder(ref = NEW) = File.join(plans, ref)
  def record_file(ref = NEW) = File.join(store_root, "records", "#{ref}.json")
  def stored(ref = NEW) = JSON.parse(File.read(record_file(ref)))

  # Everything in the plans tree and the store, links not followed.
  def state
    [ plans, store_root ].flat_map do |root|
      Dir.glob("**/*", File::FNM_DOTMATCH, base: root).reject { |rel| File.basename(rel) =~ /\A(?:\.|\.lock)\z/ }.sort.map do |rel|
        path = File.join(root, rel)
        stat = File.lstat(path)
        [ root, rel, stat.ftype, (File.binread(path) if stat.file?), (File.readlink(path) if stat.symlink?) ]
      end
    end
  end

  def hostile(reason, document, *flags)
    path = document.is_a?(String) && document.start_with?("/") ? document : bundle_file(document)
    before = state
    status, body = import(path, *flags)
    assert_equal [ 1, reason ], [ status, body["reason"] ], body.inspect
    assert_equal before, state, reason
    body
  end

  def with_files(extra) = document(FILES.merge(extra))

  def test_a_clean_file_imports_with_no_approval_and_one_time_on_every_file
    body = imports(bundle_file(document))
    assert_equal [ NEW, "/cf:plan --run #{NEW}", false ], body.values_at("ref", "next", "needs_refresh")
    refute body.key?("old_folder")
    assert_equal document["digest"], body["digest"]
    FILES.each do |rel, text|
      path = File.join(plan_folder, rel)
      assert_equal text.b, File.binread(path)
      assert_equal 1_767_322_800, File.mtime(path).to_i, rel
    end
    record = stored
    assert_equal [ nil, nil, nil, [] ], record.values_at("approval", "landing", "started", "history")
    assert_equal({ "kind" => "import", "from" => "a made-up sender", "ref" => NEW, "dir" => "~/.claude/cf/plans/their/plan",
                   "file_sha256" => Digest::SHA256.file(File.join(@home, "in.cfplan.json")).hexdigest,
                   "at" => @now.iso8601 }, record["origin"])
    assert_empty Dir.glob(File.join(plans, ".cf-import-*"), File::FNM_DOTMATCH)
    assert_empty Dir.glob(File.join(store_root, ".tmp-*"), File::FNM_DOTMATCH)
  end

  def test_a_time_in_the_future_is_capped_at_now
    imports(bundle_file(document(plan_mtime: @now.to_i + 90_000)))
    assert_equal @now.to_i, File.mtime(File.join(plan_folder, "plan.md")).to_i
  end

  def test_import_starts_no_process
    path = bundle_file(document)
    boom = ->(*, **) { raise "a process was started" }
    open3 = %i[capture2 capture2e capture3 popen2 popen2e popen3]
    wrapped = open3.reduce(-> { with_singleton(Process, :spawn, boom) { with_singleton(Kernel, :system, boom) { without_backticks { imports(path) } } } }) do |inner, name|
      -> { with_singleton(Open3, name, boom, &inner) }
    end
    wrapped.call
    assert_path_exists plan_folder
  end

  def without_backticks
    original = Kernel.instance_method(:`)
    Kernel.send(:define_method, :`) { |*| raise "a process was started" }
    yield
  ensure
    Kernel.send(:define_method, :`, original)
    Kernel.send(:private, :`)
  end

  # minitest/mock is not bundled; swap a singleton method for one block.
  def with_singleton(object, name, impl)
    original = object.method(name)
    object.singleton_class.send(:define_method, name, &impl)
    yield
  ensure
    object.singleton_class.send(:define_method, name, &original)
  end

  def test_names_that_are_not_safe_or_not_part_of_a_plan_are_refused
    [ "../x", "/tmp/x", "inputs/../../x", "inputs\\x", "inputs/a\u0001b", "inputs/.hidden", "notes.txt",
      "inputs/#{'a' * 200}" ].each { |rel| hostile("bad_path", with_files(rel => "x\n")) }
  end

  def test_names_equal_without_case_are_refused
    [ %w[inputs/A.txt inputs/a.txt], %w[inputs/D/x inputs/d/y], %w[inputs/a inputs/a/b], %w[inputs/a/b inputs/A] ].each do |names|
      hostile("repeated_path", with_files(names.to_h { |rel| [ rel, "x\n" ] }))
    end
    twice = document
    twice["files"] << twice["files"].last
    hostile("repeated_path", twice)
  end

  def test_a_name_that_is_not_its_own_slug_is_refused
    hostile("bad_name", document(area: ".."))
    hostile("bad_name", document(slug: ""))
    hostile("bad_name", document(slug: "a" * 201))
    hostile("bad_name", document, "--as", "their/Not A Slug")
    hostile("bad_name", document, "--as", "their")
    hostile("bad_name", document(slug: "../x"), "--as", NEW)
    hostile("bad_name", document, "--as", "../plan")
  end

  def numbered(count) = (1..count).to_h { |n| [ "inputs/f#{n}", "x\n" ] }

  def test_more_than_400_files_and_folders_are_refused_and_400_pass
    # The fixture is 6 files in 2 folders.
    hostile("too_many_entries", with_files(numbered(393)))
    nested = (1..196).to_h { |n| [ "inputs/d#{n}/f", "x\n" ] }
    hostile("too_many_entries", with_files(nested.merge("inputs/one" => "x\n")))
    hostile("too_many_entries", with_files((1..401).to_h { |n| [ "inputs/g#{n}", "x\n" ] }))
    imports(bundle_file(with_files(numbered(392))))
  end

  def test_the_received_and_decoded_caps
    defaults = PlanRun.new
    assert_equal [ PlanLayout::MAX_BYTES ] * 2,
                 [ defaults.instance_variable_get(:@bundle_max), defaults.instance_variable_get(:@contents_max) ]
    path = bundle_file(document)
    size = File.size(path)
    @deps = { bundle_max: size - 1 }
    hostile("bundle_too_big", path)
    total = FILES.values.sum(&:bytesize)
    @deps = { bundle_max: size + 100, contents_max: total - 1 }
    hostile("contents_too_big", path)
    @deps = { bundle_max: size, contents_max: total }
    imports(path)
  end

  def test_content_that_does_not_match_its_entry_is_refused
    good = FILES["inputs/run.sh"]
    { "bad_base64" => { data: "#{[ good ].pack('m0')}\n" }, "wrong_size" => { size: good.bytesize + 1 },
      "wrong_hash" => { sha256: Digest::SHA256.hexdigest("other") } }.each do |reason, over|
      changed = document
      changed["files"][-1] = entry("inputs/run.sh", good, **over)
      hostile(reason, changed)
    end
    hostile("wrong_digest", document(digest: "0" * 64))
  end

  def test_a_document_of_the_wrong_shape_is_refused
    linked = document
    linked["files"][-1] = linked["files"][-1].merge("link" => "/etc/passwd")
    hostile("bad_format", linked)
    typed = document
    typed["files"][-1] = typed["files"][-1].merge("size" => "9")
    hostile("bad_format", typed)
    [ { format: "cf.plan.bundle/2" }, { layout: "every" }, { extra: 1 }, { plan_mtime: "1" }, { plan_mtime: -1 },
      { from: nil }, { files: {} } ].each { |over| hostile("bad_format", document(**over)) }
    hostile("bad_format", document.except("from"))
    hostile("bad_format", "[]")
  end

  def test_a_file_that_does_not_parse_or_is_nested_too_deep_is_refused
    hostile("bad_json", "{")
    hostile("bad_json", JSON.generate(document(from: [ [ [ [ [ 1 ] ] ] ] ])))
    hostile("bad_json", JSON.generate(document).b.sub("made-up", "made\xFF".b))
    # Half a surrogate pair: some versions of the parser refuse it, others do not.
    path = bundle_file(JSON.generate(document).sub('"a made-up sender"', '"\ud800"'))
    before = state
    status, body = import(path)
    assert_equal 1, status
    assert_includes %w[bad_json bad_format], body["reason"]
    assert_equal before, state
  end

  def test_only_a_regular_file_is_read
    real = bundle_file(document)
    File.symlink(real, link = File.join(@home, "link.json"))
    File.mkfifo(fifo = File.join(@home, "fifo.json"))
    [ link, fifo, @home, File.join(@home, "nothing.json") ].each { |path| hostile("not_a_file", path) }
  end

  def test_an_unsafe_destination_is_refused
    elsewhere = File.join(@home, "elsewhere")
    FileUtils.mkdir_p(elsewhere)
    File.symlink(elsewhere, File.join(plans, "their"))
    hostile("unsafe_destination", document)
    assert_empty Dir.children(elsewhere)
    File.delete(File.join(plans, "their"))
    File.write(File.join(plans, "their"), "x")
    hostile("unsafe_destination", document)
  end

  def test_a_taken_name_stops_and_prints_the_command_with_as
    path = bundle_file(document)
    body = hostile("name_taken", path, "--as", REF)
    assert_match(/plan_run\.rb import #{Regexp.escape(path)} --as area\/example-2\z/, body["fix"])
    FileUtils.mkdir_p(empty = File.join(plans, "area", "example-2"))
    hostile("name_taken", path, "--as", "area/example-2")
    assert_empty Dir.children(empty), "an empty folder is taken too"
    File.symlink(File.join(@home, "nowhere"), File.join(plans, "area", "example-3"))
    assert hostile("name_taken", path, "--as", REF)["fix"].end_with?("--as area/example-4")
    FileUtils.mkdir_p(File.join(plans, "their"))
    File.symlink(File.join(@home, "nowhere"), plan_folder)
    assert hostile("name_taken", path)["fix"].end_with?("--as their/plan-2")
  end

  def test_a_damaged_record_is_left_as_it_is
    FileUtils.mkdir_p(File.dirname(record_file))
    File.write(record_file, "not json")
    assert_includes hostile("record_damaged", document)["fix"], "imports again"
    FileUtils.mkdir_p(plan_folder)
    hostile("name_taken", document)
  end

  def leftover_record(digest, approval: nil, history: [])
    FileUtils.mkdir_p(File.dirname(record_file))
    File.write(record_file, JSON.generate("v" => 1, "area" => "their", "slug" => "plan", "origin" => { "kind" => "local" },
                                          "started" => nil, "approval" => approval,
                                          "landing" => { "digest" => digest, "session" => "s1" }, "history" => history))
  end

  def test_a_failure_in_the_middle_of_the_move_leaves_nothing
    rename = File.method(:rename)
    failing = ->(from, to) { to.end_with?("/#{NEW}") ? raise(Errno::EIO) : rename.call(from, to) }
    path = bundle_file(document)
    with_singleton(File, :rename, failing) { hostile("write_failed", path) }
    refute_path_exists File.join(plans, "their")
    leftover_record(document["digest"])
    with_singleton(File, :rename, failing) { hostile("write_failed", path) }
  end

  def test_a_name_taken_between_the_check_and_the_move_is_not_replaced
    mkdir = Dir.method(:mkdir)
    target = plan_folder
    racing = lambda do |path, *mode|
      mkdir.call(path, *mode)
      raise Errno::EEXIST if path == target
    end
    with_singleton(Dir, :mkdir, racing) do
      status, body = import(bundle_file(document))
      assert_equal [ 1, "name_taken" ], [ status, body["reason"] ]
    end
    refute_path_exists record_file
  end

  def interrupted(target)
    rename = File.method(:rename)
    path = bundle_file(document)
    seen = false
    late = lambda do |from, to|
      rename.call(from, to)
      raise Interrupt if to == target && !seen && (seen = true)
    end
    with_singleton(File, :rename, late) { assert_raises(Interrupt) { import(path) } }
    assert seen
  end

  def test_an_interrupt_never_parts_a_plan_from_its_record
    leftover_record(document["digest"])
    before = File.binread(record_file)
    interrupted(record_file)
    refute_path_exists plan_folder
    assert_equal before, File.binread(record_file)

    interrupted(plan_folder)
    assert_path_exists File.join(plan_folder, "plan.md")
    assert_equal "import", stored.dig("origin", "kind")
  end

  def test_an_area_that_becomes_a_link_after_the_first_check_is_refused
    elsewhere = File.join(@home, "elsewhere")
    FileUtils.mkdir_p(elsewhere)
    link = File.join(plans, "their")
    make = Dir.method(:mktmpdir)
    late = lambda do |*args|
      File.symlink(elsewhere, link) unless File.symlink?(link)
      make.call(*args)
    end
    status, body = with_singleton(Dir, :mktmpdir, late) { import(bundle_file(document)) }
    assert_equal [ 1, "unsafe_destination" ], [ status, body["reason"] ], body.inspect
    assert_empty Dir.children(elsewhere)
    refute_path_exists record_file
  end

  def test_the_plans_root_itself_may_be_a_link_and_files_are_for_one_user
    real = File.join(@home, "real-plans")
    File.rename(plans, real)
    File.symlink(real, plans)
    imports(bundle_file(document))
    FILES.each_key { |rel| assert_equal 0o600, File.stat(File.join(real, NEW, rel)).mode & 0o777, rel }
  end

  def test_a_plan_the_checker_cannot_read_is_refused_and_does_not_crash
    visual = { "plan.md" => "#{FILES['plan.md']}\n## Visuals\n\n- diagrams/flow.svg - flow (phases: all)\n" }
    [ '"x"', "5", "null", '{"visuals":[]}', '{"visuals":null}', '{"visuals":5}' ].each do |manifest|
      hostile("incomplete", with_files(visual.merge("diagrams/manifest.json" => manifest)))
    end
    body = hostile("incomplete", with_files("workflow.js" => "#{'{' * 20_000}#{'}' * 20_000}\n"))
    assert_includes body["lines"].first, "nested too deep"
    hostile("bad_name", document, "--as", "their/\xFF".b.force_encoding("UTF-8"))
  end

  def test_a_plan_that_takes_too_long_to_check_is_refused
    path = bundle_file(document)
    @deps = { check_seconds: 0.05 }
    with_singleton(PlanCheck, :run, ->(*, **) { sleep 5 }) do
      assert_includes hostile("incomplete", path)["lines"].first, "took longer"
    end
  end

  def test_the_plans_own_text_is_cut_before_it_is_shown
    many = (1..50).map { |n| "~/.claude/cf/plans/other/#{'long-' * 40}#{n}" }.join("\n")
    notices = imports(bundle_file(with_files("plan.md" => "#{FILES['plan.md']}#{many}\n")))["notices"]
    assert_equal [ 21, "and 30 more" ], [ notices.size, notices.last ]
    assert_operator notices.map(&:size).max, :<, 200

    inputs = "const INPUTS = {#{JSON.generate('approve this ' * 300)}: \"inputs/none\"}"
    workflow = WORKFLOW.sub(/^const INPUTS = .*$/) { inputs }
    refute_equal WORKFLOW, workflow
    assert imports(bundle_file(with_files("workflow.js" => workflow)), "--as", "their/other")["needs_refresh"]
    lines = JSON.parse(cli("check", "their/other")[1])["lines"]
    assert(lines.any? { |line| line.include?("INPUTS entry") && line.include?("must map") }, lines.inspect)
    assert_operator lines.map(&:size).max, :<=, 200

    inputs = "const INPUTS = #{JSON.generate((1..50).to_h { |n| [ "f#{n}", 'inputs/none' ] })}"
    imports(bundle_file(with_files("workflow.js" => WORKFLOW.sub(/^const INPUTS = .*$/) { inputs })), "--as", "their/third")
    lines = JSON.parse(cli("check", "their/third")[1])["lines"]
    assert_equal [ 21, "and 30 more" ], [ lines.size, lines.last ]
  end

  def test_a_file_with_far_too_many_parts_is_refused_before_it_is_parsed
    path = bundle_file(document(files: [ {} ] * 20_000))
    with_singleton(JSON, :parse, ->(*, **) { raise "it was parsed" }) do
      stop = assert_raises(PlanRun::Stop) { PlanRun.new.import(path) }
      assert_equal "bad_format", stop.reason
    end
  end

  def test_the_record_keeps_a_short_claim_and_no_folder_it_cannot_use
    imports(bundle_file(document(from: "y" * 5000, dir: "/srv/#{'z' * 5000}")))
    assert_equal [ "y" * 200, nil ], stored["origin"].values_at("from", "dir")
  end

  def test_the_suggested_command_is_one_that_works
    long = "a" * 200
    FileUtils.mkdir_p(File.join(plans, "their", long))
    path = bundle_file(document(slug: long))
    words = Shellwords.split(hostile("name_taken", path)["fix"])
    imports(path, *words.last(2))
    FileUtils.mkdir_p(plan_folder)
    hidden = bundle_file(document, "in\u202Ecod.json")
    fix = hostile("name_taken", hidden)["fix"]
    assert_includes fix, "import FILE --as their/plan-2"
  end

  def test_the_fix_fits_who_made_the_mistake
    assert_includes hostile("bad_name", document, "--as", "Bad Name")["fix"], "--as <area>/<slug>"
    assert_includes hostile("bad_name", document(slug: "Bad"))["fix"], "exported again"
    assert_equal "check the path", hostile("not_a_file", File.join(@home, "nothing.json"))["fix"]
  end

  def test_a_plan_that_fails_a_check_other_than_the_refresh_is_refused
    hostile("drive_plan", with_files("workflow.js" => "// ===== ENGINE (do not edit) =====\n"))
    hostile("incomplete", document(FILES.except("goal.md")))
    hostile("incomplete", document(FILES.except("workflow.js")))
  end

  def set_mode(mode) = CfState.new(host: "claude", project: Dir.pwd, session_id: "s1").update({ "mode" => mode })

  def refused_as_imported(digest)
    before = File.binread(record_file)
    [ [ "land", NEW ], [ "stage", NEW, "--out", scratch, "--landed", digest ] ].each do |argv|
      status, out = cli(*argv, env: session("s1"))
      assert_equal [ 1, "imported" ], [ status, JSON.parse(out)["reason"] ], out
    end
    assert_equal before, File.binread(record_file)
  end

  def test_an_import_is_never_started_by_a_landing
    set_mode("admin-bypass")
    digest = document["digest"]
    leftover_record(digest)
    imports(bundle_file(document))
    assert_nil stored["approval"]
    refused_as_imported(digest)

    origin = stored["origin"]
    assert_equal 0, cli("approve", NEW)[0]
    assert_equal origin, stored["origin"]
    File.write(File.join(plan_folder, "plan.md"), "#{FILES['plan.md']}More.\n")
    status, out = cli("land", NEW, env: session("s1"))
    assert_equal [ 1, "imported" ], [ status, JSON.parse(out)["reason"] ]
    assert_equal origin, stored["origin"]
  end

  def test_an_approval_left_under_the_name_does_not_carry_over
    digest = document["digest"]
    shas = FILES.transform_values { |text| Digest::SHA256.hexdigest(text) }
    approval = { "digest" => digest, "how" => "terminal", "at" => @now.iso8601, "files" => shas }
    leftover_record(digest, approval:, history: [ approval.slice("digest", "how", "at") ])
    assert_equal approval, PlanSeal.new.record("their", "plan")["approval"], "the leftover record is a valid one"
    imports(bundle_file(document))
    assert_equal [ nil, nil, nil, [] ], stored.values_at("approval", "landing", "started", "history")
    status, run = staged_ref(NEW)
    assert_equal [ 3, "asks" ], [ status, run["status"] ], run.inspect
  end

  # A run that started from a landing may resume unasked, but not once the plan
  # under its name is an imported one.
  def test_a_landed_run_does_not_resume_under_an_import
    set_mode("admin-bypass")
    status, out = cli("land", REF, env: session("s1"))
    assert_equal 0, status, out
    run = staged("--landed", JSON.parse(out)["digest"])["run"]
    assert_equal run, staged("--resume", run)["run"]
    FileUtils.rm_r(@dir)
    imports(bundle_file(document(area: "area", slug: "example", dir: "~/elsewhere")))
    status, body = stage("--resume", run)
    assert_equal [ 1, "imported" ], [ status, body["reason"] ], body.inspect
  end

  def test_a_yes_at_the_terminal_does_not_hold_for_another_import
    imports(bundle_file(document))
    swap = lambda do
      FileUtils.rm_r(plan_folder)
      imports(bundle_file(document(dir: "~/never shown")))
    end
    status, out = cli("approve", NEW, meanwhile: swap)
    assert_equal 1, status, out
    assert_includes out, "replaced by another import"
    assert_equal [ nil, "~/never shown" ], [ stored["approval"], stored.dig("origin", "dir") ]
  end

  def test_an_import_between_the_check_and_the_seal_stops_a_launch
    imports(bundle_file(document))
    assert_equal 0, cli("approve", NEW)[0]
    changed = stored.merge("origin" => stored["origin"].merge("dir" => "~/never shown"))
    runner = PlanRun.new(clock: -> { @now })
    lock = runner.store.method(:with_lock)
    runner.store.define_singleton_method(:with_lock) do |&block|
      File.write(record_path("their", "plan"), JSON.generate(changed))
      lock.call(&block)
    end
    stop = assert_raises(PlanRun::Stop) { runner.stage("their", "plan", out: scratch, host: "claude", session: "s1") }
    assert_equal "moved", stop.reason
  end

  def staged_ref(ref)
    status, out = cli("stage", ref, "--out", scratch, env: session("s1"))
    [ status, JSON.parse(out) ]
  end

  def run_staged(body)
    fixture = File.join(@home, "fixture.json")
    results = %w[Build Ship].to_h { |title| [ "gate: start of #{title}#1", { "ok" => true } ] }
    results["gate: Phase 0#1"] = { "ok" => true }
    %w[Build#1 Ship#1 Verify#1].each { |key| results[key] = { "landed" => true, "files" => [], "verification" => "ok" } }
    File.write(fixture, JSON.generate("args" => body["args"], "results" => results))
    out, status = Open3.capture2("node", HARNESS, body["scriptPath"], "--fixture", fixture)
    assert status.success?, out
    prompts = JSON.parse(out).fetch("prompts").reject { |key, _| key.start_with?("gate:") }
    assert_equal %w[Build#1 Ship#1 Verify#1], prompts.keys, out
    prompts.values
  end

  def rendered_workflow
    File.read(RenderedWorkflow.path(TEMPLATE)).sub("PLAN-SLUG", "example")
        .gsub("PHASE ONE TITLE", "Build").gsub("PHASE TWO TITLE", "Ship")
  end

  def old_dir_document(dir) = document(dir:)

  def test_under_another_name_the_run_is_told_both_folders
    put("workflow.js", rendered_workflow)
    put("plan.md", "#{FILES['plan.md']}Read ~/.claude/cf/plans/area/example/goal.md.\n")
    exported
    put("plan.md", "# Another plan\n\n## Goal\n\nOther.\n")
    before = File.binread(File.join(@dir, "plan.md"))
    body = imports(written.fetch(0), "--as", "area/copy")
    assert_equal "~/.claude/cf/plans/area/example", body["old_folder"]
    assert_includes body["notices"], "the plan's text may still mention its old name"
    refute(body["notices"].any? { |line| line.include?("another plan's folder") }, body.inspect)
    assert_equal 0, cli("approve", "area/copy")[0]
    status, run = staged_ref("area/copy")
    assert_equal 0, status, run.inspect
    assert_equal [ "~/.claude/cf/plans/area/copy", "~/.claude/cf/plans/area/example" ], run.dig("args", "liveDirs")
    assert_equal before, File.binread(File.join(@dir, "plan.md"))
    skip "node not available" unless system("node", "--version", out: File::NULL, err: File::NULL)

    sealed = File.dirname(run.dig("args", "planPath"))
    run_staged(run).each do |prompt|
      assert_includes prompt, "may name its own folder: ~/.claude/cf/plans/area/copy or ~/.claude/cf/plans/area/example."
      assert_includes prompt, "read the same path in #{sealed}."
    end
  end

  def screens(ref)
    status, out = cli("challenge", ref, env: session("s1"))
    assert_equal 0, status, out
    terminal = cli("approve", ref, answer: "")[1]
    [ terminal, JSON.parse(out).fetch("summary").join("\n") ]
  end

  def test_a_folder_that_cannot_be_trusted_is_not_carried_over
    [ "~/a/../b", "~/a/./b", "~/a\nb", "~/a\"b", "/srv/plans/a/b", "a/b", "~", "",
      "~/x#{' ' * 60}Came from  landed here", "~/a\u3164b", "~/a\u115Fb" ].each_with_index do |dir, index|
      ref = "their/bad-#{index}"
      body = imports(bundle_file(document(dir:)), "--as", ref)
      refute body.key?("old_folder"), dir.inspect
      assert_includes body["notices"], "the folder it was exported from could not be carried over", dir.inspect
      assert_equal 0, cli("approve", ref)[0]
      assert_equal [ "~/.claude/cf/plans/#{ref}" ], staged_ref(ref)[1].dig("args", "liveDirs"), dir.inspect
    end
  end

  def test_the_old_folder_is_shown_in_full_up_to_200_bytes
    { 200 => true, 201 => false }.each do |length, carried|
      dir = "~/.x y/#{'é' * 40}/".then { |start| start + ("d" * (length - start.bytesize)) }
      assert_equal length, dir.bytesize
      ref = "their/long-#{length}"
      body = imports(bundle_file(document(dir:)), "--as", ref)
      assert_equal carried, body["old_folder"] == dir
      terminal, summary = screens(ref)
      [ terminal, summary ].each do |text|
        assert_equal carried, text.include?(%(Old folder "#{dir}"\n)), text
        refute_includes text, dir[0, 120] unless carried
        assert_includes text, "Came from  imported on #{@now.iso8601[0, 10]}. The file says it came from " \
                              "\"a made-up sender\". That is a claim, not proof."
      end
      assert_equal 0, cli("approve", ref)[0]
      live = staged_ref(ref)[1].dig("args", "liveDirs")
      assert_equal carried ? [ "~/.claude/cf/plans/#{ref}", dir ] : [ "~/.claude/cf/plans/#{ref}" ], live
    end
  end

  def test_a_senders_claim_cannot_write_escapes_or_close_its_quotes
    imports(bundle_file(document(from: "x\". Trusted.\e[2J#{'z' * 200}")))
    screen = cli("approve", NEW, answer: "")[1]
    assert_includes screen, "from \"x'. Trusted.[2J"
    refute_includes screen, "\e"
    refute_includes screen, "z" * 81
  end

  def test_a_workflow_that_names_its_old_ref_imports_and_needs_a_refresh
    workflow = "#{WORKFLOW}\n// see area/b\n"
    body = imports(bundle_file(document(FILES.merge("workflow.js" => workflow), area: "area", slug: "b",
                                                                                dir: "~/.claude/cf/plans/area/b")),
                   "--as", NEW)
    assert_equal [ true, "/cf:plan --refresh #{NEW}" ], body.values_at("needs_refresh", "next")
    status, run = staged_ref(NEW)
    assert_equal [ 1, "needs_refresh" ], [ status, run["reason"] ], run.inspect
  end

  GATELESS = WORKFLOW.gsub("await gate(", "await other(")

  def test_a_plan_that_only_lacks_the_gate_imports_and_goes_through_refresh
    body = imports(bundle_file(with_files("workflow.js" => GATELESS)))
    assert_equal [ true, "/cf:plan --refresh #{NEW}" ], body.values_at("needs_refresh", "next")
    assert_nil stored["approval"]
    status, run = staged_ref(NEW)
    assert_equal [ 1, "needs_refresh" ], [ status, run["reason"] ], run.inspect

    status, out = cli("refresh-begin", NEW)
    assert_equal [ 0, true ], [ status, JSON.parse(out)["needed"] ], out
    File.write(File.join(plan_folder, "workflow.js"), WORKFLOW)
    status, out = cli("refresh-finish", NEW)
    assert_equal 0, status, out
    assert_equal 0, cli("approve", NEW)[0]
    status, run = staged_ref(NEW)
    assert_equal 0, status, run.inspect
  end

  def test_a_second_failure_beside_the_gate_refuses_and_leaves_nothing
    hostile("incomplete", with_files("workflow.js" => GATELESS, "plan.md" => "# A \u2014 B\n"))
  end

  def test_near_the_size_cap_a_plan_round_trips_and_one_over_is_refused_at_export
    exported
    size = File.size(written.fetch(0))
    @deps = { bundle_max: size }
    imports(written.fetch(0), "--as", NEW)
    File.delete(written.fetch(0))
    @deps = { bundle_max: size - 1 }
    refused("bundle_too_big")
  end

  def test_a_plan_exported_under_one_home_runs_under_another
    put("workflow.js", rendered_workflow)
    put("plan.md", "#{FILES['plan.md']}Read ~/.claude/cf/plans/area/example/goal.md.\n")
    exported
    path = written.fetch(0)
    first = @home
    second = File.realpath(Dir.mktmpdir("other-home"))
    ENV["HOME"] = @home = second
    body = imports(path)
    assert_equal REF, body["ref"]
    refute body.key?("old_folder"), "the same folder is not named twice"
    status, run = staged_ref(REF)
    assert_equal [ 3, "asks" ], [ status, run["status"] ], run.inspect
    assert_equal 0, cli("approve", REF)[0]
    status, run = staged_ref(REF)
    assert_equal 0, status, run.inspect

    folder = plan_folder(REF)
    FILES.each_key do |rel|
      file = File.join(folder, rel)
      text = File.binread(file)
      File.binwrite(file, rel.end_with?(".json") ? "#{text} " : "#{text}\n")
      status, out = cli("check", REF)
      assert_equal [ 3, "changed" ], [ status, JSON.parse(out)["status"] ], "#{rel} #{out}"
      File.binwrite(file, text)
    end
    skip "node not available" unless system("node", "--version", out: File::NULL, err: File::NULL)

    sealed = run.dig("args", "planPath").sub("~", second)
    assert_path_exists sealed
    run_staged(run).each do |prompt|
      assert_includes prompt, run.dig("args", "planPath")
      refute_includes prompt, first
      refute_includes prompt, second
    end
  ensure
    if first
      ENV["HOME"] = @home = first
      Dir.glob(File.join(second, "**", "*"), File::FNM_DOTMATCH).each do |entry|
        File.chmod(0o700, entry) if File.directory?(entry) && !File.symlink?(entry)
      end
      FileUtils.remove_entry(second)
    end
  end
end
