# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'tmpdir'
require_relative 'inbox_remote'
require_relative 'inbox_remote/server'
require_relative 'inbox_remote/memory_dynamo'
require_relative 'inbox_remote_sync'

# `inbox_store.rb remote selftest`: two parties, alpha and beta, run a full
# round trip through the real client and the real handler in this process,
# over an in-memory store and throwaway directories. No socket is opened and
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
    out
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
