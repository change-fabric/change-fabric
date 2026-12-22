# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/team_inbox"
require_relative "support/loopback_tls"
require_relative "../scripts/inbox_team_transfer"

# The class that carries file bytes, over a real TLS socket on this machine.
# The inbox side stays in memory; only its storage addresses are pointed at
# the loopback server.
class InboxTeamStorageTest < Minitest::Test
  include TeamHomes

  AWS = "https://memory.s3.amazonaws.com"

  # Rewrites the addresses the stand-in hands out.
  Rewrite = Struct.new(:server, :to) do
    def call(...)
      status, headers, body = server.call(...)
      [ status, headers, body.gsub(AWS, to) ]
    end
  end

  def setup
    super
    @faults = []
    @web = LoopbackTls.new(@base) { |request| @faults.shift || store(request) }.trust
    %w[bob.desk alice.mbp].each { |agent| join(agent) }
    @rewrite = Rewrite.new(@server, @web.url)
  end

  def teardown
    @web.stop
    super
  end

  def client(agent, secret: @server.secrets[agent])
    settings = InboxRemote::Config::Settings.new(endpoint: TeamStandIn::URL, party: agent, secret: secret, profile: "demo")
    InboxRemote::Client.new(settings, transport: @rewrite || @server, clock: -> { @now.to_i }, sleeper: ->(_) { })
  end

  def store(request)
    url = "#{AWS}#{request.target}"
    answer = request.method == "PUT" ? @server.s3.put(url, request.body, request.headers) : @server.s3.get(url, request.headers["range"])
    [ answer.code, {}, answer.body ]
  end

  def file(agent, *argv, rule: ->(uri) { uri.host == "localhost" && uri.port == @web.port })
    RemoteInbox::CLI.transfer_seams = { sleeper: ->(_) { }, log: StringIO.new, url_rule: rule }.compact
    argv << "--no-body" if argv.first == "send"
    cli(agent, "file", *argv)
  end

  def seen = Array.new(@web.requests.size) { @web.requests.pop }

  def source(size = 3000) = File.join(@base, "data.bin").tap { |path| File.binwrite(path, Random.new(5).bytes(size)) }

  def send_file = file("bob.desk", "send", source, "--to", "alice")

  def test_a_file_goes_up_and_comes_down_over_tls
    sent = send_file
    assert_equal "complete", sent["state"], sent.inspect
    got = file("alice.mbp", "get", sent["id"])
    assert FileUtils.identical?(source, got["path"])
  end

  def test_signed_headers_arrive_exactly_once_and_as_signed
    sent = send_file
    seen.each do |request|
      signed = [ request.body.bytesize.to_s, Digest::SHA256.base64digest(request.body) ]
      assert_equal signed, request.headers.values_at("content-length", "x-amz-checksum-sha256")
      names = request.raw_headers.map { |name, _| name.downcase }
      assert_equal names.uniq, names
      assert_equal %w[x-amz-checksum-sha256], names.grep(/\Ax-amz/)
      refute_includes names, "transfer-encoding"
      refute_includes names, "authorization"
    end
    file("alice.mbp", "get", sent["id"])
    layout = @server.files[sent["id"]][:layout]
    want = (1..3).map { |n| InboxRemote::Team.part_range(layout, n) }.map { |range| "bytes=#{range.begin}-#{range.end}" }
    assert_equal want, seen.map { |request| request.headers["range"] }.sort_by { |text| text[/\d+/].to_i }
  end

  def test_a_403_is_answered_with_a_new_address_both_ways
    @faults << [ 403, {}, "" ]
    sent = send_file
    assert_equal "complete", sent["state"]
    puts_seen = seen
    assert_equal [ 4, 4 ], [ puts_seen.size, puts_seen.map(&:target).uniq.size ]
    @faults << [ 403, {}, "" ]
    assert_equal true, file("alice.mbp", "get", sent["id"])["verified"]
    gets = seen
    assert_equal [ 4, 4 ], [ gets.size, gets.map(&:target).uniq.size ]
  end

  def test_a_dropped_connection_is_tried_again_both_ways
    @faults << :drop
    sent = send_file
    assert_equal "complete", sent["state"]
    @faults << :drop
    assert_equal true, file("alice.mbp", "get", sent["id"])["verified"]
  end

  def test_a_truncated_body_is_never_written_as_a_part
    sent = send_file
    @faults << [ :truncate, "x" * 1052 ]
    got = file("alice.mbp", "get", sent["id"])
    assert FileUtils.identical?(source, got["path"])
    FileUtils.rm_rf(File.dirname(got["path"]))
    @faults.concat(Array.new(60) { [ :truncate, "x" * 1052 ] })
    assert_equal "download_failed", file("alice.mbp", "get", sent["id"])["error"]
  end

  def test_a_redirect_is_not_followed
    @faults.concat(Array.new(20) { [ 307, { "Location" => "#{@web.url}/elsewhere" }, "" ] })
    assert_equal "upload_failed", send_file["error"]
    refute(seen.any? { |request| request.target == "/elsewhere" })
  end

  def test_a_certificate_nobody_vouches_for_gets_no_request
    dir = File.join(@base, "stranger").tap { |path| FileUtils.mkdir_p(path) }
    stranger = LoopbackTls.new(dir) { [ 200, {}, "" ] }
    error = assert_raises(InboxRemote::ConnectionFailed) { InboxTeam::Storage.new.put("#{stranger.url}/secret?sig=1", "x", {}) }
    refute_includes error.message, "sig="
    assert_equal 0, stranger.requests.size
  ensure
    stranger&.stop
  end

  def test_the_real_rule_still_refuses_the_loopback_server
    assert_equal "bad_storage_url", file("bob.desk", "send", source, "--to", "alice", rule: nil)["error"]
    assert_empty seen
  end
end
