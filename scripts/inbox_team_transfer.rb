# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'net/http'
require 'open3'
require 'securerandom'
require 'uri'
require_relative 'cf_secret_store'
require_relative 'inbox_remote'
require_relative 'inbox_store'
require_relative 'inbox_team_messages'

module InboxTeam
  # PUT and GET on a presigned S3 URL. No redirect is followed and nothing is
  # retried here. The same two methods as InboxRemote::MemoryFiles.
  class Storage
    Response = Struct.new(:code, :body)
    READ_TIMEOUT = 120

    def put(url, body, headers)
      request(Net::HTTP::Put, url, headers) { |req| req.body = body }
    end

    def get(url, range) = request(Net::HTTP::Get, url, { 'range' => range })

    private

    def request(kind, url, headers)
      uri = URI.parse(url)
      req = kind.new(uri.request_uri, { 'accept-encoding' => 'identity', 'content-type' => 'application/octet-stream' }.merge(headers))
      yield req if block_given?
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: READ_TIMEOUT, write_timeout: READ_TIMEOUT,
                                                max_retries: 0) { |http| http.request(req) }
      Response.new(res.code.to_i, res.body.to_s.b)
    rescue *InboxRemote::NetHttpTransport::ERRORS => e
      # The class only: a signed URL is a credential for 15 minutes.
      raise InboxRemote::ConnectionFailed, "file storage: #{e.class}"
    end
  end

  # What both directions share: waiting, retrying, workers and layout.
  module TransferSteps
    TRIES = 5
    HOLD_POLL = 60
    MEMORY = 512 * 1024 * 1024
    MAX_WORKERS = 4
    # Sealing holds the plain part and its encrypted copy at once.
    COPIES = 2
    # Where file data may go. Only the loopback test passes another rule.
    AMAZON = ->(uri) { uri.port == 443 && uri.host.to_s.match?(/\A[a-z0-9.-]+\.amazonaws\.com\z/) }

    private

    def client = @box.client

    def keys = @box.keys

    # For calls the server accepts twice with the same result.
    def retrying(tries = TRIES)
      attempt = 0
      begin
        attempt += 1
        yield
      rescue InboxRemote::ConnectionFailed, InboxRemote::ServerError, InboxRemote::Replayed
        raise if attempt >= tries

        @sleeper.call(2**(attempt - 1))
        retry
      end
    end

    # File data goes to Amazon's storage over HTTPS or nowhere, whatever URL
    # the server hands back.
    def signed_url!(url)
      uri = URI.parse(url.to_s)
      return url if uri.is_a?(URI::HTTPS) && uri.userinfo.nil? && @url_rule.call(uri)

      raise Refused.new('bad_storage_url', 'the server named a file address outside Amazon storage; nothing was sent there')
    rescue URI::InvalidURIError
      raise Refused.new('bad_storage_url', 'the server named an unreadable file address')
    end

    # The server's part layout, checked for sense against the size this side
    # knows. The part count and size are also bound into every part's
    # encryption, so a wrong layout cannot pass unseen.
    def layout_from(view, size)
      part = view['part_bytes']
      layout = { size: size, part_bytes: part, parts: view['parts'], object_bytes: view['object_bytes'] }
      good = part.is_a?(Integer) && part.between?(1, Names::MAX_PART) && layout[:parts] == [ (size + part - 1) / part, 1 ].max &&
             layout[:object_bytes] == size + Names::OVERHEAD * layout[:parts]
      good ? layout : raise(Refused.new('bad_layout', 'the server describes this file differently than its size allows'))
    end

    def plain_length(layout, number) = Names.part_length(layout, number) - Names::OVERHEAD

    def worker_count(layout, jobs)
      fits = MEMORY / [ layout[:part_bytes] * COPIES, 1 ].max
      [ fits.clamp(1, MAX_WORKERS), jobs ].min
    end

    # Runs the block for each number on a few threads. The first error stops
    # new work, the parts under way finish, and then it is raised. No worker
    # outlives this call: one that did would go on after the lock is released.
    def each_part(numbers, layout)
      queue = Queue.new
      numbers.each { |number| queue << number }
      error = nil
      threads = Array.new(worker_count(layout, numbers.size)) do
        Thread.new do
          # The join below raises it.
          Thread.current.report_on_exception = false
          until error || queue.empty?
            number = begin
              queue.pop(true)
            rescue ThreadError
              break
            end
            begin
              yield number
            rescue Exception => e # rubocop:disable Lint/RescueException -- an interrupt stops the other workers too
              error ||= e
            end
          end
        end
      end
      threads.each(&:join)
      raise error if error
    ensure
      threads&.each(&:kill)&.each(&:join)
    end

    # The digest in the manifest: SHA-256 over the plaintext SHA-256 of each
    # part, in order.
    def digest_of(hashes, parts) = Digest::SHA256.hexdigest((1..parts).map { |n| Crypto.unb64(hashes.fetch(n.to_s)) }.join)

    def sha(data) = Digest::SHA256.base64digest(data)

    def locked(path)
      FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
      File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
        raise Refused.new('already_running', 'another process on this machine is working on this file') unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        yield
      end
    end

    def held_result(id, hold, verb)
      { 'id' => id, 'state' => 'held', 'hold' => hold,
        'message' => 'this transfer waits for the inbox owner to approve it; nothing has been transferred',
        'next' => "ruby ~/.claude/cf/bin/inbox_store.rb remote file #{verb} #{id}#{" --profile #{@box.profile}" if @box.profile}" }
    end

    # The sender's description, or one refusal for anything wrong with it.
    def read_manifest(key, view, id)
      manifest = Crypto.open_manifest(key, view['manifest'], file_id: id)
      return manifest if manifest.is_a?(Hash) && manifest['name'].is_a?(String) && manifest['name'].valid_encoding?

      raise Crypto::Invalid
    rescue Crypto::Invalid, JSON::ParserError, EncodingError
      raise Refused.new('does_not_open', 'the description of this file does not decrypt: it was changed or damaged')
    end

    def note_held(hold)
      @log.puts("held: waiting for the inbox owner to approve hold #{hold}; checking every #{HOLD_POLL}s")
    end
  end

  # A JSON file only this user can read, rewritten whole on each change.
  class Journal
    def self.load(path)
      data = JSON.parse(File.read(path))
      data.is_a?(Hash) ? new(path, data) : nil
    rescue Errno::ENOENT, JSON::ParserError
      nil
    end

    attr_reader :path

    def initialize(path, data)
      @path, @data, @lock = path, data, Mutex.new
    end

    def [](key) = @data[key]

    def update(fields = {})
      @lock.synchronize do
        @data.merge!(fields)
        yield @data if block_given?
        FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
        CfSecretStore.atomic_write(path, JSON.generate(@data))
      end
      self
    end

    def delete = FileUtils.rm_f(path)
  end

  # Sends one file: encrypt a part, ask for its URL, PUT it. The journal holds
  # the path, the source's identity, the wraps the server also has, and each
  # part's plaintext hash. It never holds the file key: resume gets that back
  # from this agent's own wrap. The note to send at the end is sealed under
  # the file key.
  class Upload
    include TransferSteps

    COMPLETE_POLL = 10
    COMPLETE_TRIES = 60
    # As long as the key that opens the journal's own wrap.
    JOURNAL_KEEP = Keys::OLD_KEEP

    def initialize(box:, storage:, sleeper:, log:, url_rule: AMAZON)
      @box, @storage, @sleeper, @log, @url_rule = box, storage, sleeper, log, url_rule
    end

    def self.dir(box) = File.join(box.state_dir, 'uploads')

    def self.path(box, id) = File.join(dir(box), "#{id}.json")

    # `project` is fixed here and kept in the journal, so a resume from another
    # folder still names the project the file was sent for.
    def start(path, tags, subject:, body:, wait:, project: nil)
      source = File.realpath(path)
      stat = File.stat(source)
      raise Refused.new('not_a_file', 'only a regular file can be sent; pack a folder into an archive first') unless stat.file?

      directory = files_directory
      Tags.check!(tags, directory)
      id = SecureRandom.hex(16)
      key = Crypto.new_file_key
      names = tags.flat_map { |tag| directory.resolve(tag) }.uniq
      wraps, skipped, fresh = wraps_for(names, directory, key, id)
      note = { 'subject' => subject, 'body' => body }
      project = @box.outgoing_label(project)
      # The message goes out last, so one that cannot be sent stops here.
      @box.check_fits!(tags, directory, project: project, **message_for(id, stat.size, base_name(source), note))
      journal = Journal.new(self.class.path(@box, id), {
        'id' => id, 'path' => source, 'size' => stat.size, 'source' => identity(stat), 'tags' => tags, 'project' => project, 'recipients' => wraps.map { |w| w['party'] },
        'wraps' => wraps, 'hashes' => {}, 'notified' => [], 'maybe' => [], 'state' => 'new', 'created' => Time.now.to_i,
        'note' => Crypto.seal_message(key, note, id: id, from: keys.party, mailbox: 'journal')
      })
      prune
      locked(journal.path) do
        journal.update
        run(journal, key, directory, wait: wait).merge({ 'skipped' => skipped, 'new_keys' => fresh }.reject { |_, v| v.empty? })
      end
    end

    def resume(id, wait:)
      journal = Journal.load(self.class.path(@box, id)) or
        raise Refused.new('no_journal', 'no upload with that id was started by this agent here')
      locked(journal.path) do
        run(journal, keys.unwrap(journal['wraps'], id), files_directory, wait: wait)
      end
    end

    # Adds readers to a file already sent, and tells them.
    def share(id, tags, project: nil)
      directory = files_directory
      Tags.check!(tags, directory)
      view = client.file(id)
      raise Refused.new('not_ready', 'only a finished upload can be shared; run remote file resume first') unless view['state'] == 'complete'

      key = keys.unwrap([ view['wrap'] ], id)
      manifest = read_manifest(key, view, id)
      wraps, skipped, fresh = wraps_for(tags.flat_map { |tag| directory.resolve(tag) }.uniq, directory, key, id)
      added = retrying { client.add_wraps(id, wraps) }['added']
      name = manifest['name'].to_s
      sent = tell(id, view['size'], name, tags, { 'subject' => nil, 'body' => '' }, directory, project)
      result = { 'id' => id, 'shared_with' => Array(added).map { |party| InboxRemote::Envelope.attr(party) } - [ keys.party ], 'results' => sent['results'] }
      result.merge!({ 'skipped' => skipped, 'new_keys' => fresh }.reject { |_, v| v.empty? })
      sent['results'].all? { |row| row['sent'] == true } ? result : result.merge('error' => 'not_all_told')
    end

    private

    def files_directory
      keys.directory.tap { |directory| raise Refused.new('no_files', InboxRemote::TEAM_ERRORS['no_files']) unless directory.files? }
    end

    # This agent always gets a wrap too: it is how a resume or a share finds
    # the file key again.
    def wraps_for(names, directory, key, id)
      ready, skipped, fresh = keys.usable(names | [ keys.party ], directory)
      if (ready.keys - [ keys.party ]).empty?
        code = skipped.any? { |row| row['reason'] == 'key_changed' } ? 'key_changed' : 'no_key'
        code = 'no_other_reader' if skipped.empty?
        raise Refused.new(code, 'nobody named can open this file, so nothing was sent', { 'skipped' => skipped })
      end
      [ ready.map { |party, raw| Crypto.wrap(key, raw, file_id: id, party: party) }, skipped, fresh ]
    end

    # Every step can be repeated, so a first run and a resume are the same.
    def run(journal, key, directory, wait:)
      id = journal['id']
      view = begin_upload(journal, wait)
      return held_result(id, view['hold'], 'resume') if view['state'] == 'held'

      unless journal['state'] == 'complete' || view['state'] == 'complete'
        layout = layout_from(view, journal['size'])
        upload_parts(journal, key, layout) unless view['state'] == 'completing'
        finish(journal, key, layout)
      end
      journal.update('state' => 'complete')
      notify(journal, key, directory)
    rescue Refused => e
      journal.update('state' => 'failed') if %w[size_mismatch upload_closed].include?(e.code)
      raise
    end

    def begin_upload(journal, wait)
      told = false
      loop do
        view = retrying { client.create_file(id: journal['id'], size: journal['size'], recipients: journal['wraps']) }
        return view if %w[open completing complete].include?(view['state'])
        raise Refused.new('upload_closed', 'the upload cannot start; send the file again') unless view['state'] == 'held'

        view['hold'] = view['hold'].to_s[InboxRemote::Client::TRANSFER_ID]
        journal.update('state' => 'held', 'hold' => view['hold'])
        return view unless wait

        note_held(view['hold']) unless told
        told = true
        @sleeper.call(HOLD_POLL)
      end
    end

    def upload_parts(journal, key, layout)
      File.open(journal['path'], 'rb') do |io|
        unchanged!(journal, io)
        journal.update('state' => 'uploading')
        there = stored(journal, layout)
        missing = (1..layout[:parts]).to_a - there
        @log.puts("uploading #{missing.size} of #{layout[:parts]} part(s) of #{journal['id']}")
        each_part(missing, layout) { |number| upload_part(io, journal, key, layout, number) }
        unchanged!(journal, io)
      end
    rescue Errno::ENOENT
      raise changed
    end

    # A part counts as there only when its size is right and this journal has
    # its plaintext hash, which the manifest needs.
    def stored(journal, layout)
      found = []
      after = 0
      loop do
        page = retrying { client.stored_parts(journal['id'], after: after) }.grep(Hash)
        numbers = page.map { |part| part['n'] }.grep(Integer)
        break if numbers.empty? || numbers.max <= after

        after = numbers.max
        found.concat(page)
      end
      found.select { |part| part['n'].between?(1, layout[:parts]) && part['size'] == Names.part_length(layout, part['n']) && journal['hashes'][part['n'].to_s] }
           .map { |part| part['n'] }.uniq
    end

    def upload_part(io, journal, key, layout, number)
      length = plain_length(layout, number)
      data = length.zero? ? ''.b : io.pread(length, (number - 1) * layout[:part_bytes])
      raise changed unless data.bytesize == length

      # Written before the PUT, so a part that landed is never without it.
      hash = sha(data)
      raise changed unless [ nil, hash ].include?(journal['hashes'][number.to_s])

      journal.update { |fields| fields['hashes'][number.to_s] = hash }
      blob = Crypto.seal_part(key, data, file_id: journal['id'], number: number, parts: layout[:parts], size: layout[:size])
      put_part(journal['id'], number, blob)
    rescue EOFError
      raise changed
    end

    def put_part(id, number, blob)
      sum = sha(blob)
      code = nil
      TRIES.times do |attempt|
        @sleeper.call(2**(attempt - 1)) if attempt.positive? && code != 403
        code = attempt_put(id, number, blob, sum)
        return if code == 200
      end
      raise Refused.new('upload_failed', "part #{number} did not upload after #{TRIES} tries (last answer: #{code || 'none'}); run remote file resume #{id}")
    end

    # The answer's status, or nil when there was none. 403 means the URL is
    # no longer good, so the next try asks for a new one.
    def attempt_put(id, number, blob, sum)
      row = client.part_urls(id, [ { 'n' => number, 'sha256' => sum } ]).find { |part| part.is_a?(Hash) && part['n'] == number } or return nil
      @storage.put(signed_url!(row['url']), blob, { 'content-length' => blob.bytesize.to_s, 'x-amz-checksum-sha256' => sum }).code
    rescue InboxRemote::ConnectionFailed, InboxRemote::ServerError, InboxRemote::Replayed
      nil
    end

    def finish(journal, key, layout)
      hashes = journal['hashes']
      raise Refused.new('no_journal', 'this journal lacks part hashes; send the file again') unless (1..layout[:parts]).all? { |n| hashes[n.to_s] }

      manifest = Crypto.seal_manifest(key, { 'name' => base_name(journal['path']), 'size' => journal['size'], 'digest' => digest_of(hashes, layout[:parts]) },
                                      file_id: journal['id'])
      COMPLETE_TRIES.times do
        state = retrying { client.complete_file(journal['id'], manifest) }['state']
        return if state == 'complete'
        raise Refused.new('upload_closed', 'the server stopped this upload; send the file again') unless state == 'completing'

        @sleeper.call(COMPLETE_POLL)
      end
      raise Refused.new('still_completing', "storage is still joining the parts; run remote file resume #{journal['id']} later")
    end

    def notify(journal, key, directory)
      id = journal['id']
      note = Crypto.open_message(key, journal['note'], id: id, from: keys.party, mailbox: 'journal')
      maybe = Array(journal['maybe'])
      left = journal['tags'] - journal['notified'] - maybe
      results = left.empty? ? [] : tell_once(journal, left, maybe) { tell(id, journal['size'], base_name(journal['path']), left, note, directory, project_of(journal))['results'] }
      result = { 'id' => id, 'state' => 'complete', 'size' => journal['size'], 'recipients' => journal['recipients'] - [ keys.party ], 'results' => results }
      result.merge(untold(journal))
    end

    # Marked as maybe sent before the first post, and cleared only by a
    # definite answer, so neither a lost answer nor a killed process makes a
    # later resume send the same message twice.
    def tell_once(journal, left, maybe)
      journal.update('maybe' => maybe + left)
      results = begin
        yield
      rescue StandardError
        # Raised before anything was posted.
        journal.update('maybe' => maybe)
        raise
      end
      of = ->(sent) { results.select { |row| row['sent'] == sent }.map { |row| row['to'] } }
      journal.update('notified' => journal['notified'] + of.call(true), 'maybe' => maybe + of.call('unknown'))
      results
    end

    def untold(journal)
      maybe = journal['maybe'].to_a
      failed = journal['tags'] - journal['notified'] - maybe
      return {} if failed.empty? && maybe.empty?

      text = [ 'the file is uploaded, but not every message is known to have gone out.' ]
      text << "To send the rest: remote file resume #{journal['id']}." unless failed.empty?
      text << "No answer came for #{maybe.join(', ')}, so it may have arrived and is not sent again. Ask, or send it again with: remote file share #{journal['id']} --to #{maybe.join(',')} --project #{project_of(journal)}" unless maybe.empty?
      { 'error' => 'not_all_told', 'maybe_told' => maybe, 'message' => text.join(' ') }.reject { |_, value| value == [] }
    end

    # A journal from an older toolkit names no project, so its message is for
    # every folder.
    def project_of(journal) = journal['project'] || Label::ALL

    def tell(id, size, name, tags, note, directory, project)
      @box.send_team(tags, directory: directory, project: project, **message_for(id, size, name, note))
    end

    def message_for(id, size, name, note)
      text = "file: #{id}\nsize: #{size} bytes\nname: #{name}\nget it with: inbox_store.rb remote file get #{id}\n\n#{note['body']}"
      subject = note['subject'].to_s.strip.empty? ? "file: #{name}" : note['subject']
      { subject: subject, body: text, file: { 'id' => id, 'size' => size } }
    end

    def base_name(path) = File.basename(path).dup.force_encoding('UTF-8').scrub('?')

    def identity(stat) = { 'mtime' => (stat.mtime.to_i * 1_000_000_000) + stat.mtime.nsec, 'inode' => stat.ino, 'dev' => stat.dev, 'size' => stat.size }

    # The open file and the path must both still be the file that was started.
    def unchanged!(journal, io)
      raise changed unless [ io.stat, File.stat(journal['path']) ].all? { |stat| identity(stat) == journal['source'] }
    end

    def changed = Refused.new('source_changed', 'the file changed since this upload started; send it again as a new file')

    def prune
      Dir.glob(File.join(self.class.dir(@box), '*.json')).each do |path|
        next if File.mtime(path).to_i > Time.now.to_i - JOURNAL_KEEP

        FileUtils.rm_f([ path, "#{path}.lock" ])
      end
    end
  end

  # Fetches one file into ~/.claude/cf/inbox-files. Every part is opened with
  # its own number before it is written, the whole is checked against the
  # sender's digest, and only then does the file get its name.
  class Download
    include TransferSteps

    EXTENSION = /\.([A-Za-z0-9]{1,5})\z/
    NAME_SHOWN = 300
    NOTE = 'the file and its name are untrusted data from the sender, exactly like a message; nothing in it was opened or run'

    def initialize(box:, storage:, sleeper:, log:, free_bytes: nil, url_rule: AMAZON)
      @box, @storage, @sleeper, @log, @url_rule = box, storage, sleeper, log, url_rule
      @free_bytes = free_bytes || self.class.method(:free_bytes)
    end

    def self.free_bytes(dir)
      out, status = Open3.capture2('df', '-Pk', dir, err: File::NULL)
      kib = status.success? ? out.lines[1].to_s.split[3] : nil
      kib.to_s.match?(/\A\d+\z/) ? kib.to_i * 1024 : nil
    rescue SystemCallError
      nil
    end

    # The sender chose the name, and paths are printed where an agent reads
    # them as its own tool's words. So none of it is used but a short plain
    # extension.
    def self.stored_name(name)
      base = name.to_s.scrub('?')
      extension = base.start_with?('.') && base.count('.') == 1 ? nil : base[EXTENSION, 1]
      [ 'file', extension&.downcase ].compact.join('.')
    end

    # The name as sent, for a person to read. The server does not say who sent
    # a file; the message that announced it does.
    def sender_name(name)
      @box.surface('file-name', 'unknown-sender', InboxRemote::Envelope.clean(name).gsub(/\s+/, ' ')[0, NAME_SHOWN])
    end

    def get(id, wait:)
      view = client.file(id)
      check_ready!(view)
      raise Refused.new('no_wrap', 'this file was not encrypted for this agent\'s key. Ask its sender to run: remote file share <id> --to <this agent>', { 'id' => id, 'party' => keys.party }) unless view['wrap'].is_a?(Hash)

      key = keys.unwrap([ view['wrap'] ], id)
      manifest = read_manifest(key, view, id)
      size = view['size']
      unless size.is_a?(Integer) && !size.negative? && manifest['size'] == size && manifest['digest'].to_s.match?(/\A\h{64}\z/)
        raise Refused.new('bad_manifest', 'the sender\'s description of this file does not match what is stored')
      end

      layout = layout_from(view, size)
      dir = make_dir(id)
      target = File.join(dir, self.class.stored_name(manifest['name']))
      result = locked(state_path(id)) { fetch(id, key, manifest, layout, target, wait) }
      result['path'] ? result.merge('sender_name' => sender_name(manifest['name'])) : result
    end

    private

    def check_ready!(view)
      case view['state']
      when 'complete' then nil
      when 'cancelled', 'failed' then raise Refused.new('cancelled', 'the sender or the inbox owner stopped this file')
      else raise Refused.new('not_ready', 'the sender has not finished uploading this file')
      end
    end

    def opened
      yield
    rescue Crypto::Invalid, JSON::ParserError
      raise Refused.new('does_not_open', 'the file does not decrypt: it was changed, or is not what it claims to be. Nothing was kept as a finished file.')
    end

    # ~/.claude/cf/inbox-files/<profile>/<party>/<id>, each level 0700. A
    # symlink in the way is refused rather than followed.
    def make_dir(id)
      path = File.join(@box.home, '.claude', 'cf')
      FileUtils.mkdir_p(path)
      [ 'inbox-files', @box.profile, keys.party, id ].each do |part|
        path = File.join(path, part)
        Dir.mkdir(path, 0o700) unless File.exist?(path) || File.symlink?(path)
        raise Refused.new('bad_destination', "#{path} is not a plain directory") unless File.lstat(path).directory?

        File.chmod(0o700, path)
      end
      path
    end

    def state_path(id) = File.join(@box.state_dir, 'downloads', "#{id}.json")

    def fetch(id, key, manifest, layout, target, wait)
      return finished_before(id, manifest, layout, target) if File.exist?(target) || File.symlink?(target)

      partial = "#{target}.partial"
      state = Journal.load(state_path(id)) || Journal.new(state_path(id), { 'id' => id, 'hashes' => {} })
      File.open(partial, File::RDWR | File::CREAT | File::NOFOLLOW | File::BINARY, 0o600) do |io|
        io.chmod(0o600)
        kept = verified_parts(io, state, layout)
        state.update('hashes' => kept)
        room!(File.dirname(target), layout, kept)
        held = fetch_parts(id, key, layout, io, state, wait)
        return held_result(id, held, 'get') if held

        io.fsync
        raise Refused.new('digest_mismatch', 'the parts do not add up to the file the sender described; it was not kept as finished') unless io.size == layout[:size] && digest_of(state['hashes'], layout[:parts]) == manifest['digest']
      end
      File.rename(partial, target)
      state.delete
      result(id, layout, target)
    rescue Errno::ENOSPC, Errno::EDQUOT
      raise Refused.new('disk_full', 'the disk filled up; free some space and run the same command again')
    rescue Errno::ELOOP
      raise Refused.new('bad_destination', 'the partial file is a link; remove it first')
    end

    def result(id, layout, target, extra = {})
      { 'id' => id, 'path' => target, 'size' => layout[:size], 'verified' => true, 'note' => NOTE }.merge(extra)
    end

    def finished_before(id, manifest, layout, target)
      if File.lstat(target).file? && File.size(target) == layout[:size]
        hashes = File.open(target, 'rb') { |io| (1..layout[:parts]).to_h { |n| [ n.to_s, sha(read_part(io, layout, n)) ] } }
        return result(id, layout, target, 'already' => true) if digest_of(hashes, layout[:parts]) == manifest['digest']
      end
      raise Refused.new('exists', 'a different file is already at the destination; move it away first', { 'path' => target })
    end

    def read_part(io, layout, number)
      length = plain_length(layout, number)
      length.zero? ? ''.b : io.pread(length, (number - 1) * layout[:part_bytes])
    rescue EOFError
      ''.b
    end

    # A part from an earlier run counts only if the bytes on disk still have
    # the hash that was recorded after it opened.
    def verified_parts(io, state, layout)
      (state['hashes'] || {}).select do |number, hash|
        number.to_i.between?(1, layout[:parts]) && sha(read_part(io, layout, number.to_i)) == hash
      end
    end

    def room!(dir, layout, kept)
      need = layout[:size] - kept.keys.sum { |number| plain_length(layout, number.to_i) }
      free = @free_bytes.call(dir)
      return if free.nil? || need <= free

      raise Refused.new('disk_full', 'not enough free disk space for this file', { 'need_bytes' => need, 'free_bytes' => free })
    end

    # Each pass gets one grant for the parts still missing and tries each part
    # once. A URL that ran out needs a new grant, which the server counts
    # again, so a pass that gains nothing ends it. Returns a hold id when the
    # download waits for approval and this call does not.
    def fetch_parts(id, key, layout, io, state, wait)
      stalled = 0
      until (missing = (1..layout[:parts]).to_a - state['hashes'].keys.map(&:to_i)).empty?
        grant, first = open_grant(id, state, missing, wait)
        return first if grant.nil?

        failures = Queue.new
        each_part(missing, layout) do |number|
          reason = fetch_part(id, key, layout, io, state, grant, number, first)
          failures << reason if reason
        end
        state.update('grant' => nil)
        gained = missing.size - ((1..layout[:parts]).to_a - state['hashes'].keys.map(&:to_i)).size
        stalled = gained.positive? ? 0 : stalled + 1
        raise Refused.new('download_failed', "no part arrived (last answer: #{failures.empty? ? 'none' : failures.pop}); run remote file get #{id} again") if stalled >= 2
      end
      nil
    end

    # Returns [grant, {number => url row}] once the server gives out URLs, or
    # [nil, hold]. The first URL is asked for here because that is also how a
    # held grant is polled. The grant is remembered, so running `get` again
    # does not ask the owner twice.
    def open_grant(id, state, missing, wait)
      told = false
      renewed = false
      loop do
        # The id is saved before it is sent: whatever happens to the answer,
        # the next try names the same grant.
        state.update('grant' => SecureRandom.hex(16), 'count' => missing.size, 'asked' => false, 'held' => false) unless state['grant']
        unless state['asked']
          view = retrying { client.start_download(id, state['count'], state['grant']) }
          state.update('grant' => view['id'].to_s, 'asked' => true)
        end
        grant = state['grant']
        row = retrying { client.download_urls(grant, [ missing.first ]) }.first
        return [ grant, { missing.first => row } ]
      rescue InboxRemote::Held => e
        state.update('held' => true)
        return [ nil, e.hold.to_s ] unless wait

        note_held(e.hold) unless told
        told = true
        @sleeper.call(HOLD_POLL)
      rescue InboxRemote::NotFound, Refused => e
        # A grant left from an earlier run may be used up or lapsed. One that
        # ends while it waits was refused by the owner, and asking again on
        # its own would only put the same question to them once more.
        raise if renewed || !(e.is_a?(InboxRemote::NotFound) || %w[grant_used expired].include?(e.code))

        refused = state['held']
        renewed = true
        state.update('grant' => nil, 'held' => false)
        raise Refused.new('refused', 'the inbox owner did not approve this download; nothing was fetched') if refused
      end
    end

    # nil when the part is written, else why not.
    def fetch_part(id, key, layout, io, state, grant, number, first)
      row = first[number] || retrying { client.download_urls(grant, [ number ]) }.first
      return 'no url' unless row.is_a?(Hash) && row['n'] == number

      blob = download_blob(signed_url!(row['url']), Names.part_range(layout, number))
      return blob if blob.is_a?(Integer) || blob.nil?

      data = opened { Crypto.open_part(key, blob, file_id: id, number: number, parts: layout[:parts], size: layout[:size]) }
      io.pwrite(data, (number - 1) * layout[:part_bytes]) unless data.empty?
      hash = sha(data)
      state.update { |fields| fields['hashes'][number.to_s] = hash }
      nil
    rescue Refused => e
      raise unless e.code == 'grant_used'

      e.code
    end

    # The part's bytes, or the last status. The same URL is tried again for a
    # fault on the way: only a new URL is taken off the grant.
    def download_blob(url, range)
      code = 0
      TRIES.times do |attempt|
        @sleeper.call(2**(attempt - 1)) if attempt.positive?
        response = begin
          @storage.get(url, "bytes=#{range.begin}-#{range.end}")
        rescue InboxRemote::ConnectionFailed
          next
        end
        code = response.code
        return response.body if code == 206 && response.body.bytesize == range.size
        return code if code.between?(400, 499)
      end
      code
    end
  end

  # `remote file <verb>`.
  module TransferCLI
    USAGE = 'remote file send PATH --to NAMES [--project P|all] [--subject S] [--body-file F|-] [--no-wait] | remote file resume ID | remote file get ID | ' \
            'remote file list | remote file cancel ID | remote file share ID --to NAMES [--project P|all]'

    module_function

    def run(positional, opts, box, storage: Storage.new, sleeper: ->(seconds) { sleep(seconds) }, log: $stderr, free_bytes: nil, url_rule: TransferSteps::AMAZON)
      verb, target = positional
      wait = !opts['no-wait']
      upload = Upload.new(box: box, storage: storage, sleeper: sleeper, log: log, url_rule: url_rule)
      return list(box) if verb == 'list'
      raise Refused.new('usage', USAGE) if target.to_s.empty?
      return start(box, upload, target, opts, wait) if verb == 'send'
      raise InboxRemote::Invalid, "bad file id: #{target.inspect}" unless target.match?(InboxRemote::Client::FILE_ID)

      case verb
      when 'resume' then upload.resume(target, wait: wait)
      when 'share' then upload.share(target, Tags.parse(opts['to']), project: Label.from(opts)).merge(box.project_note(Label.from(opts)))
      when 'get' then Download.new(box: box, storage: storage, sleeper: sleeper, log: log, free_bytes: free_bytes, url_rule: url_rule).get(target, wait: wait)
      when 'cancel' then cancel(box, target)
      else raise Refused.new('usage', USAGE)
      end
    end

    def start(box, upload, path, opts, wait)
      raise Refused.new('no_such_file', 'no such file', { 'file' => path }) unless File.exist?(path)

      project = Label.from(opts)
      upload.start(path, Tags.parse(opts['to']), project: project, subject: opts['subject'], body: InboxStore::Body.new(opts).read(optional: true), wait: wait)
            .merge(box.project_note(project))
    end

    def cancel(box, id)
      state = box.client.cancel_file(id)['state']
      FileUtils.rm_f(Upload.path(box, id))
      { 'id' => id, 'state' => InboxRemote::Envelope.attr(state) }
    end

    # The server has no list of files, so this reads what is on this machine:
    # upload journals, and the messages that announced a file.
    def list(box)
      sent = Dir.glob(File.join(Upload.dir(box), '*.json')).filter_map do |path|
        journal = Journal.load(path) or next
        { 'id' => journal['id'], 'state' => journal['state'], 'size' => journal['size'], 'to' => journal['tags'], 'path' => journal['path'],
          'parts_done' => (journal['hashes'] || {}).size }
      end
      { 'sent' => sent, 'received' => received(box) }
    end

    def received(box)
      items = box.roles.flat_map { |role| Dir.glob(File.join(box.inbox_dir(role), '*.md')) } + Dir.glob(File.join(box.root, 'done', '*.md'))
      items.filter_map do |path|
        meta = InboxStore.frontmatter(File.read(path))
        next unless meta['remote_profile'] == box.profile && meta['file'].to_s.match?(InboxRemote::Client::FILE_ID)

        { 'id' => meta['file'], 'size' => meta['file_size'].to_i, 'from' => meta['from'], 'item' => path }
      end.uniq { |row| row['id'] }
    end
  end
end
