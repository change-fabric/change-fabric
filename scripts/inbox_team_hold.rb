# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require_relative 'approval_console/canonical'
require_relative 'approval_console/client'
require_relative 'approval_console/local_store'
require_relative 'approval_console/standing_receipt'
require_relative 'cf_secret_store'
require_relative 'change_grant_store'
require_relative 'inbox_remote'
require_relative 'inbox_store'
require_relative 'inbox_team_keys'
require_relative 'pulse_grants'

module InboxTeam
  # The inbox owner's side of a large transfer. An alert is only acknowledged
  # or cancelled. A held transfer opens in one way: the owner's phone approves
  # a console request whose signed summary names this hold, party, direction
  # and exact size, and the owner's AWS session then marks the row approved,
  # on the condition that none of that has changed. No inbox route can do it,
  # so an inbox secret alone never opens a hold, and no autopilot covers the
  # `grant` request type.
  #
  # Everything here is read back from GET /transfers. A message about a
  # transfer, from whoever, is only a reason to look.
  class Holds
    CONSOLE = File.join(__dir__, 'approval_console.rb')
    OWNER_FIELDS = { 'aws_profile' => /\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}\z/, 'table' => /\A[A-Za-z0-9_][A-Za-z0-9_.-]{2,254}\z/,
                     'region' => /\A[a-z]{2}(-[a-z]+)+-\d\z/ }.freeze
    TAP_SECONDS = 3600
    GRANT_LIFE = '2h'
    RUN = ->(argv) { Open3.capture3(*argv).then { |out, err, status| [ out, err, status.success? ] } }

    def initialize(box:, console: RUN, aws: RUN, grants: -> { PulseGrants.new }, records: -> { ChangeGrantStore.new.all }, clock: -> { Time.now },
                   status: HoldRequests.method(:status))
      @box, @console, @aws, @grants, @records = box, console, aws, grants, records
      @asked = HoldRequests.new(box, clock: clock, status: status)
    end

    # Rows that read as transfers; anything else the server sends is dropped.
    def self.rows(client)
      client.transfers.select do |row|
        row['id'].to_s.match?(InboxRemote::Client::TRANSFER_ID) && %w[alert hold].include?(row['kind']) && %w[up down].include?(row['direction']) &&
          row['bytes'].is_a?(Integer) && Names.valid_party?(row['party'])
      end
    end

    # Rows the owner still has to answer.
    def self.waiting(client)
      rows(client).select { |row| row['acknowledged'] != true && (row['kind'] == 'alert' || row['state'] == 'held') }
    end

    def self.size_text(bytes)
      return "#{bytes} bytes" if bytes < 1_000_000

      bytes < 1_000_000_000 ? format('%.1f MB', bytes / 1e6) : format('%.1f GB', bytes / 1e9)
    end

    def list
      mine = owner?
      { 'owner' => mine, 'transfers' => self.class.rows(@box.client).map { |row| view(row, mine) } }
    end

    def ack(id)
      owner!
      row = find(id)
      raise Refused.new('not_an_alert', 'a held transfer is answered with remote hold request or remote hold refuse') if row['kind'] == 'hold' && row['state'] == 'held'

      @box.client.ack_transfer(id)
      { 'id' => id, 'acknowledged' => true }
    end

    # Stops an alerted or held transfer. A download is stopped by its own id,
    # so other people can still fetch the file.
    def cancel(id)
      row = find(id)
      if row['direction'] == 'down'
        @box.client.cancel_download(row['download'].to_s)
      else
        @box.client.cancel_file(row['file'].to_s)
      end
      acknowledge(id)
      { 'id' => id, 'cancelled' => true }
    end

    def refuse(id)
      owner!
      held!(id)
      cancel(id).merge('refused' => true)
    end

    # Starts the console request. Nothing is approved here. The row is not
    # acknowledged: while the request waits nobody is reminded, and once it
    # has ended without an approval the reminders start again. Asking again
    # meanwhile returns the same request, so the phone shows one.
    def request(id)
      owner!
      row = held!(id)
      open = @asked.waiting(id)
      return asked(row, open).merge('already_asked' => true) if open

      argv = [ RbConfig.ruby, CONSOLE, 'request', '--type', 'grant', '--scope', scope(id), '--summary', summary(row),
               '--ttl', TAP_SECONDS.to_s, '--expires', GRANT_LIFE, '--no-wait' ]
      out, err, ok = @console.call(argv)
      answer = ok ? parse(out) : nil
      unless answer && answer['request_id'].to_s.match?(/\A[A-Za-z0-9-]{8,128}\z/) && answer['url'].to_s.start_with?('https://')
        raise Refused.new('request_failed', "the approval request did not start: #{InboxRemote::Envelope.clean(err).lines.last.to_s.strip[0, 300]}")
      end

      @asked.record(id, answer.slice('request_id', 'url'), TAP_SECONDS)
      asked(row, answer)
    end

    def asked(row, answer)
      id = row['id']
      { 'hold' => id, 'request_id' => answer['request_id'], 'url' => answer['url'], 'summary' => summary(row),
        'next' => [ 'post the url in chat', "in the background: ruby ~/.claude/cf/bin/approval_console.rb record #{answer['request_id']}",
                    "when it exits 0: ruby ~/.claude/cf/bin/inbox_store.rb remote hold release #{id}#{" --profile #{@box.profile}" if @box.profile}" ] }
    end

    # Marks the row approved, only with a verified tap for exactly this hold.
    def release(id)
      owner!
      row = held!(id)
      check_tap!(row)
      approve(row, owner_config)
      { 'hold' => id, 'released' => true, 'message' => 'the waiting client starts within a minute' }
    end

    def scope(id) = "inbox_transfer_#{id[0, 16]}"

    # What the phone shows and signs. The exact byte count and the whole hold
    # id are in it, so nothing can change inside the rounding or behind the
    # short scope.
    def summary(row)
      verb = row['direction'] == 'up' ? 'upload' : 'download'
      "Inbox #{@box.project}: let #{row['party']} #{verb} #{self.class.size_text(row['bytes'])} (#{row['bytes']} bytes, hold #{row['id']})"
    end

    private

    def owner? = @box.keys.directory.owner == Names.person(@box.client.config.party)

    def owner! = owner? || raise(Refused.new('not_owner', 'only the inbox owner answers for transfers'))

    def find(id)
      raise InboxRemote::Invalid, "bad transfer id: #{id.to_s[0, 80].inspect}" unless id.to_s.match?(InboxRemote::Client::TRANSFER_ID)

      self.class.rows(@box.client).find { |row| row['id'] == id } || raise(Refused.new('no_such_transfer', 'no open transfer has that id'))
    end

    def held!(id)
      row = find(id)
      return row if row['kind'] == 'hold' && row['state'] == 'held'

      raise Refused.new('not_held', "that transfer is not waiting for approval (state #{InboxRemote::Envelope.attr(row['state'])})")
    end

    # Best effort: a hold left unacknowledged only means one more reminder.
    def acknowledge(id)
      @box.client.ack_transfer(id)
    rescue InboxRemote::Error
      nil
    end

    # PulseGrants re-verifies the passkey receipt, repo, machine and expiry of
    # every record. The summary is then read from the very body it verified,
    # found by its hash.
    def check_tap!(row)
      grants = @grants.call
      wanted = scope(row['id'])
      matching = grants.active.select { |grant| grant.scope_list == [ wanted ] }
      if matching.empty?
        reason = grants.refusal_for(wanted)
        raise Refused.new('no_tap', "no phone approval stands for this hold#{" (#{reason})" if reason}; run remote hold request #{row['id']}")
      end
      return if matching.any? { |grant| signed_summary(grant.id) == summary(row) }

      raise Refused.new('tap_mismatch', 'the phone approved something else than this transfer is now; ask for a new approval', { 'transfer_now' => summary(row) })
    end

    def signed_summary(grant_id)
      record = @records.call.find do |entry|
        text = entry['proof'].is_a?(Hash) ? entry['proof']['body'] : nil
        text.is_a?(String) && ApprovalConsole::Canonical.body_sha256(text) == grant_id
      end
      record && ApprovalConsole::StandingReceipt.body_of(record, 'grant')&.fetch('summary', nil)
    end

    # Written by whoever deployed the inbox. It names an AWS profile, the
    # table and the region, and holds no secret.
    def owner_config
      path = File.join(InboxRemote::Config.profile_dir(@box.profile), 'owner.json')
      data = JSON.parse(File.read(path))
      stat = File.stat(path)
      raise Refused.new('bad_owner_config', "#{path} must belong to you with mode 0600") unless stat.owned? && (stat.mode & 0o077).zero?
      raise Refused.new('bad_owner_config', "#{path} needs #{OWNER_FIELDS.keys.join(', ')}") unless data.is_a?(Hash) && OWNER_FIELDS.all? { |name, shape| data[name].to_s.match?(shape) }

      data
    rescue Errno::ENOENT
      raise Refused.new('no_owner_config', "#{path} is missing; the deploy step writes it (#{OWNER_FIELDS.keys.join(', ')})")
    rescue JSON::ParserError
      raise Refused.new('bad_owner_config', "#{path} is not JSON")
    end

    def approve(row, config)
      profile = config['aws_profile']
      argv = [ 'aws', '--profile', profile, '--region', config['region'], '--no-cli-pager', 'dynamodb', 'update-item', '--table-name', config['table'],
               '--key', JSON.generate('pk' => { 'S' => 'transfer' }, 'sk' => { 'S' => row['id'] }),
               '--update-expression', 'SET #s = :approved',
               '--condition-expression', '#s = :held AND #b = :bytes AND #p = :party',
               '--expression-attribute-names', JSON.generate('#s' => 'state', '#b' => 'bytes', '#p' => 'party'),
               '--expression-attribute-values', JSON.generate(':approved' => { 'S' => 'approved' }, ':held' => { 'S' => 'held' },
                                                              ':bytes' => { 'N' => row['bytes'].to_s }, ':party' => { 'S' => row['party'] }) ]
      _out, err, ok = @aws.call(argv)
      raise aws_problem(err.to_s, profile) unless ok
    rescue Errno::ENOENT
      raise Refused.new('aws_failed', 'the aws command is not installed')
    end

    # The error's name only: AWS messages carry account ids.
    def aws_problem(err, profile)
      return Refused.new('hold_moved', 'the transfer changed or was already answered; run remote transfers') if err.include?('ConditionalCheckFailed')
      if err.match?(/sso|token|credential|expired|log ?in/i)
        return Refused.new('aws_sign_in', "sign in first: aws sso login --profile #{profile}. The phone approval stays good until it expires; then run this again")
      end

      Refused.new('aws_failed', "AWS refused the change (#{err[/\((\w+)\)/, 1] || 'unknown error'})")
    end

    def parse(text)
      data = JSON.parse(text.to_s.lines.last.to_s)
      data if data.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end

    def view(row, mine)
      result = { 'id' => row['id'], 'kind' => row['kind'], 'state' => InboxRemote::Envelope.attr(row['state']), 'direction' => row['direction'],
                 'party' => row['party'], 'bytes' => row['bytes'], 'size' => self.class.size_text(row['bytes']),
                 'total_24h' => (self.class.size_text(row['total']) if row['total'].is_a?(Integer)),
                 'created' => InboxRemote::Envelope.attr(row['created']), 'acknowledged' => row['acknowledged'] == true }
      open = mine && row['state'] == 'held' && @asked.waiting(row['id'])
      return result.merge('approval_requested' => open.slice('request_id', 'url')) if open

      mine && (row['kind'] == 'alert' || row['state'] == 'held') ? result.merge('ask' => question(row)) : result
    end

    # The two questions, with their exact options and what each one runs.
    def question(row)
      size = self.class.size_text(row['bytes'])
      verb = row['direction'] == 'up' ? 'upload' : 'download'
      if row['kind'] == 'alert'
        { 'question' => "#{row['party']} crossed the alert size with a #{verb} of #{size} in the #{@box.project} inbox. Leave it running?",
          'options' => { 'Leave it running (Recommended)' => "remote transfers ack #{row['id']}", 'Cancel it' => "remote transfers cancel #{row['id']}" } }
      else
        { 'question' => "#{row['party']} is waiting to #{verb} #{size} in the #{@box.project} inbox. Approve it?",
          'options' => { 'Send the approval to my phone (Recommended)' => "remote hold request #{row['id']}", 'Refuse it' => "remote hold refuse #{row['id']}" } }
      end
    end
  end

  # The console requests this machine started and has no answer to yet.
  class HoldRequests
    # What the console says about a request. nil when it does not answer, and
    # `gone` when it no longer knows the request. Only reads: an approval
    # still counts through `record` and the checks in `release` alone.
    def self.status(request_id, store: ApprovalConsole::LocalStore.new, client: nil)
      rp = store.request_console(request_id)
      client ||= ApprovalConsole::Client.for(rp ? store.for_console(rp) : store)
      client&.proof(request_id)&.fetch('status', nil)
    rescue ApprovalConsole::Client::Unreachable
      nil
    rescue ApprovalConsole::Client::Refused
      'gone'
    end

    def initialize(box, clock:, status: nil)
      @clock, @status = clock, status
      @path = File.join(box.state_dir, "#{box.project}.hold-requests.json")
    end

    # The request made for this hold in the last hour, or nil.
    def open(id) = live[id]

    # The same, but forgotten once the console says it was denied, expired or
    # is gone, so the owner can ask again at once. A console that does not
    # answer changes nothing.
    def waiting(id)
      row = open(id) or return
      return row if [ nil, 'pending', 'approved' ].include?(@status.call(row['request_id']))

      save(live.except(id))
      nil
    end

    def record(id, answer, seconds) = save(live.merge(id => answer.merge('until' => @clock.call.to_i + seconds)))

    private

    def save(rows)
      FileUtils.mkdir_p(File.dirname(@path))
      CfSecretStore.atomic_write(@path, JSON.generate(rows))
    end

    def live
      data = JSON.parse(File.read(@path))
      data.is_a?(Hash) ? data.select { |_id, row| row.is_a?(Hash) && row['until'].to_i > @clock.call.to_i } : {}
    rescue Errno::ENOENT, JSON::ParserError
      {}
    end
  end

  # What `remote watch` looks at each round in the owner's profile, so an
  # alert reaches a session even when its message never arrived. A row is
  # named once, then again each hour until it is answered.
  class OwnerWatch
    REMIND = 3600

    def initialize(box, reader, clock: -> { Time.now })
      @box, @clock = box, clock
      @asked = HoldRequests.new(box, clock: clock)
      @path = File.join(box.state_dir, "#{box.project}.#{reader}.transfers.json")
    end

    def due
      return [] unless owner?

      now = @clock.call.to_i
      seen = load
      ids = Holds.waiting(@box.client).map { |row| row['id'] }
      due = ids.select { |id| seen[id].to_i <= now - REMIND && !@asked.open(id) }
      save(seen.slice(*ids).merge(due.to_h { |id| [ id, now ] })) unless due.empty?
      due
    end

    private

    def owner?
      return @owner unless @owner.nil?

      @owner = @box.keys.directory.owner == Names.person(@box.client.config.party)
    end

    def load
      data = JSON.parse(File.read(@path))
      data.is_a?(Hash) ? data : {}
    rescue Errno::ENOENT, JSON::ParserError
      {}
    end

    def save(data)
      FileUtils.mkdir_p(File.dirname(@path))
      CfSecretStore.atomic_write(@path, JSON.generate(data))
    end
  end

  # `remote transfers ...` and `remote hold ...`.
  module HoldCLI
    USAGE = 'remote transfers | remote transfers ack|cancel ID | remote hold request|release|refuse ID'

    module_function

    def run(verb, positional, box, **seams)
      holds = Holds.new(box: box, **seams)
      action, id = positional
      return holds.list if verb == 'transfers' && action.nil?

      allowed = verb == 'transfers' ? %w[ack cancel] : %w[request release refuse]
      raise Refused.new('usage', USAGE) unless allowed.include?(action) && id

      holds.public_send(action, id)
    end
  end
end
