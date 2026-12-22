# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'tmpdir'
require_relative 'inbox_remote'
require_relative 'inbox_remote/server'
require_relative 'inbox_remote/memory_dynamo'
require_relative 'inbox_remote/memory_files'
require_relative 'inbox_remote/file_crypto'
require_relative 'inbox_remote_sync'

# `inbox_store.rb remote selftest`: two parties, alpha and beta, run a full
# round trip through the real client and the real handler in this process,
# over an in-memory store and throwaway directories. Then two agents of a team
# inbox pass one encrypted file. No socket is opened and
# this machine's config, secrets, cursors and inbox are never read or written.
module InboxRemoteSelftest
  ENDPOINT = 'https://selftest.invalid/'

  module_function

  def run
    secrets = { 'alpha' => SecureRandom.hex(32), 'beta' => SecureRandom.hex(32) }
    app = InboxApp.new(store: InboxDynamoStore.new(table: 'selftest', client: InboxRemote::MemoryDynamo.new),
                       secrets: secrets, log: ->(_line) { })
    last = {}
    transport = lambda do |method, uri, headers, body|
      last[:event] = event(method, uri, headers, body)
      response = app.call(last[:event])
      [ response[:statusCode], response[:headers], response[:body] ]
    end
    alpha = client('alpha', secrets['alpha'], transport)
    beta = client('beta', secrets['beta'], transport)
    Dir.mktmpdir('cf-inbox-selftest') { |dir| checks(alpha, beta, transport, app, last, dir) }
  end

  def checks(alpha, beta, transport, app, last, dir)
    out = []
    check(out, 'whoami') { alpha.whoami['party'] == 'alpha' && beta.whoami['party'] == 'beta' }
    check(out, 'send') { alpha.post_message('selftest.QA', subject: 'selftest', body: 'round trip')['cursor'].to_s != '' }
    check(out, 'sync') { sync_one(beta, dir) }
    check(out, 'doc put and get') do
      alpha.put_doc('selftest-doc', 'v1')
      doc = beta.get_doc('selftest-doc')
      doc.text == 'v1' && doc.updated_by == 'alpha'
    end
    check(out, 'replay rejected') { app.call(last[:event])[:statusCode] == 409 }
    check(out, 'wrong secret rejected') do
      client('alpha', SecureRandom.hex(32), transport).whoami
      false
    rescue InboxRemote::Unauthorized
      true
    end
    check(out, 'encrypted file round trip') { file_round_trip }
    out
  end

  # Keys are made here and kept in memory, so no key file is touched.
  def file_round_trip
    crypto = InboxRemote::FileCrypto
    secrets = { 'alpha.one' => SecureRandom.hex(32), 'beta.one' => SecureRandom.hex(32) }
    bucket = InboxRemote::MemoryFiles.new
    app = InboxApp.new(store: InboxDynamoStore.new(table: 'selftest', client: InboxRemote::MemoryDynamo.new), secrets: secrets, owner: 'alpha',
                       policy: InboxApp::Policy.new(project: 'selftest', scoped: true), bucket: bucket, log: ->(_line) { })
    transport = lambda do |method, uri, headers, body|
      app.call(event(method, uri, headers, body)).values_at(:statusCode, :headers, :body)
    end
    alpha, beta = secrets.map { |party, secret| client(party, secret, transport) }
    private_key = crypto.generate
    beta.put_key(crypto.b64(crypto.public_raw(private_key)))
    served = crypto.unb64(alpha.team['parties'].find { |row| row['party'] == 'beta.one' }['public_key'])
    id, key, data = SecureRandom.hex(16), crypto.new_file_key, SecureRandom.bytes(1000)
    view = alpha.create_file(id: id, size: data.bytesize, recipients: [ crypto.wrap(key, served, file_id: id, party: 'beta.one') ])
    bound = { file_id: id, number: 1, parts: view['parts'], size: data.bytesize }
    blob = crypto.seal_part(key, data, **bound)
    part = alpha.part_urls(id, [ { 'n' => 1, 'sha256' => Digest::SHA256.base64digest(blob) } ]).first
    bucket.put(part['url'], blob, part['headers'])
    alpha.complete_file(id, crypto.seal_manifest(key, { 'name' => 'selftest' }, file_id: id))
    mine = crypto.unwrap(beta.file(id)['wrap'], private_key, file_id: id, party: 'beta.one')
    row = beta.download_urls(beta.start_download(id, 1, SecureRandom.hex(16))['id'], [ 1 ]).first
    !bucket.objects.values.join.include?(data) && crypto.open_part(mine, bucket.get(row['url'], row['headers']['range']).body, **bound) == data
  end

  def sync_one(client, dir)
    root = File.join(dir, 'inbox')
    FileUtils.mkdir_p(root)
    File.write(File.join(root, 'roster.json'), JSON.generate('roles' => [ 'QA' ], 'remote_project' => 'selftest'))
    box = RemoteInbox.new(root: root, client: client, cwd: dir, home: dir, machine: 'selftest')
    box.sync('QA')['written'].size == 1
  end

  def check(out, name)
    ok = yield ? true : false
    out << { 'check' => name, 'ok' => ok }
  rescue StandardError => e
    out << { 'check' => name, 'ok' => false, 'error' => e.class.name }
  end

  def client(party, secret, transport)
    config = InboxRemote::Config::Settings.new(endpoint: ENDPOINT, party: party, secret: secret)
    InboxRemote::Client.new(config, transport: transport, clock: -> { Time.now.to_i })
  end

  def event(method, uri, headers, body)
    { 'rawPath' => uri.path, 'rawQueryString' => uri.query.to_s, 'body' => body.to_s, 'isBase64Encoded' => false,
      'headers' => headers, 'requestContext' => { 'http' => { 'method' => method } } }
  end
end
