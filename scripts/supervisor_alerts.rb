# frozen_string_literal: true

require 'json'
require 'time'
require 'fileutils'
require_relative 'pulse_store'
require_relative 'supervisor_core'

# Alert identity and delivery files, shared by the launchd scanner and the
# in-session waiter.
#
#   ~/.claude/cf/supervisor/alerts.json        one entry per alert key
#   ~/.claude/cf/pulse/<session>/alerts.jsonl  lines for that session's waiter
#   ~/.claude/cf/pulse/<session>/waiter.lock   held LOCK_EX while a waiter lives
#
# An alert is sent on first sight, repeats on the core backoff until a waiter
# acks it, then stays quiet until it clears. A recurrence after that is new.
class SupervisorAlerts
  KEEP_RESOLVED_S = 7 * 86_400

  def self.root = File.join(Pulse.root, 'supervisor')

  def self.session_dir(session)
    Pulse.session_dir(session) # refuses an id that could leave the tree
    File.join(Pulse.root, 'pulse', session.to_s)
  end

  def self.alert_file(session) = File.join(session_dir(session), 'alerts.jsonl')
  def self.scan_log = File.join(root, 'scan.log.jsonl')
  def self.path = File.join(root, 'alerts.json')

  # The unresolved alerts SNS has not accepted yet, for a reader that must not
  # change anything. Raises when the file cannot be read.
  def self.waiting_mail
    return [] unless File.file?(path)

    JSON.parse(File.read(path, encoding: 'UTF-8')).values.select { |entry| !entry['resolved_at'] && mail_waits?(entry) }
  end

  # `mail` is { wanted_at, attempted_at, result, failed_at, sent_at }, set once
  # an alert is due by mail. It waits until SNS accepts that very alert, and a
  # later failure of a repeat makes it wait again.
  def self.mail_waits?(entry)
    mail = entry['mail']
    mail.is_a?(Hash) && (mail['sent_at'].nil? || !mail['failed_at'].nil?)
  end

  def self.waiter_lock(session) = File.join(session_dir(session), 'waiter.lock')

  # True while a waiter holds the session's lock. The probe takes a shared lock
  # for an instant, so a waiter that finds the lock busy at start must retry
  # briefly before it decides another waiter is running.
  def self.waiter?(session)
    File.open(waiter_lock(session), File::RDONLY) { |lock| !lock.flock(File::LOCK_SH | File::LOCK_NB) }
  rescue Errno::ENOENT
    false
  end

  # Yields the parsed object under an exclusive lock and writes it back. A file
  # that does not parse is set aside, so alerts are sent again, never lost.
  def self.with_json(path)
    FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
    File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      data = read_json(path)
      result = yield data
      File.write("#{path}.tmp", JSON.generate(data), perm: 0o600)
      File.rename("#{path}.tmp", path)
      result
    end
  end

  def self.read_json(path)
    return {} unless File.file?(path)

    data = JSON.parse(File.read(path, encoding: 'UTF-8'))
    return data if data.is_a?(Hash) && (data.empty? || data.values.all? { |v| v.is_a?(Hash) || v.is_a?(String) })

    raise JSON::ParserError, 'unexpected shape'
  rescue JSON::ParserError
    File.rename(path, "#{path}.corrupt")
    {}
  end

  def initialize(now: Time.now)
    @now = now
  end

  def entries = self.class.with_json(path, &:dup)

  # Whether `problem` would be sent by `apply` now, given a snapshot of entries.
  def due?(problem, entries)
    entry = entries[key(problem)]
    SupervisorCore.alert_due?(entry, @now) || moved?(entry, problem)
  end

  # Whether `problem` has no live alert yet: never sent, resolved, or moved.
  def new?(problem, entries)
    entry = entries[key(problem)]
    entry.nil? || !entry['resolved_at'].nil? || moved?(entry, problem)
  end

  def key(problem) = SupervisorCore.alert_key(problem['session'], problem['kind'], problem['subject'])

  # Merges one scan's problems. Returns the keys { sent:, resolved: }. `keep` is asked about each entry that was
  # not seen this time: true when the scan could not tell whether it cleared.
  def apply(problems, keep: ->(_entry) { false })
    self.class.with_json(path) do |entries|
      moved = problems.select { |problem| moved?(entries[key(problem)], problem) }.map { |problem| key(problem) }
      moved.each { |id| resolve(entries, id) }
      sent = problems.select { |problem| due?(problem, entries) }.each { |problem| send_alert(problem, entries) }
      seen = problems.map { |problem| key(problem) }
      cleared = entries.reject { |id, entry| seen.include?(id) || entry['resolved_at'] || keep.call(entry) }.keys
      cleared.each { |id| resolve(entries, id) }
      entries.reject! { |_, entry| entry['resolved_at'] && @now - Time.parse(entry['resolved_at']) > KEEP_RESOLVED_S }
      { sent: sent.map { |problem| key(problem) }, resolved: moved + cleared }
    end
  end

  # One attempt to mail an alert; the block sends it and returns the result. It
  # is on record before the block runs, so a killed attempt counts as one too.
  # A mail the rate limit held back was no attempt.
  def mail(key)
    before = record_mail(key) { |mail| mail.merge!('wanted_at' => mail['wanted_at'] || iso, 'attempted_at' => iso) }
    result = yield
    record_mail(key) do |mail|
      next mail.replace({ 'wanted_at' => iso }.merge(before)) if result == 'rate_limited'

      mail['result'] = result
      mail['failed_at'] ||= iso if result.start_with?('failed')
      mail.merge!('sent_at' => iso).delete('failed_at') if result == 'sent'
    end
    result
  end

  # An alert whose mail has to wait for a later scan.
  def want_mail(key) = record_mail(key) { |mail| mail['wanted_at'] ||= iso }

  # The waiter calls this for each line it prints. `first_seen` comes from the
  # line, so a late ack never silences a newer occurrence of the same problem.
  def ack(key, first_seen:)
    self.class.with_json(path) do |entries|
      entry = entries[key]
      next false unless entry && !entry['resolved_at'] && entry['first_seen'] == first_seen

      entries[key] = SupervisorCore.alert_acked(entry, @now)
      true
    end
  end

  private

  def path = self.class.path

  # Yields the entry's mail record and returns it as it was.
  def record_mail(key)
    self.class.with_json(path) do |entries|
      next {} unless (entry = entries[key])

      (entry['mail'] || {}).dup.tap { yield(entry['mail'] ||= {}) }
    end
  end
  def iso = @now.utc.iso8601

  def resolve(entries, id)
    entries[id] = SupervisorCore.alert_resolved(entries[id], @now)
  end

  # The agent did something since this alert was raised, then stalled again.
  # That is a new alert, or an acked entry would hide the second stall.
  def moved?(entry, problem) = !entry.nil? && !entry['resolved_at'] && entry['since'] != problem['since']

  # The line is appended before the entry is saved: a crash between the two
  # repeats an alert, it never drops one.
  def send_alert(problem, entries)
    id = key(problem)
    entry = problem.slice('session', 'kind', 'subject', 'since', 'project', 'pid').merge(SupervisorCore.alert_sent(entries[id], @now))
    entry['mail'] = entries[id]['mail'] if entries.dig(id, 'mail') && !entries[id]['resolved_at']
    append(problem, entry, id) unless problem['no_file']
    entries[id] = entry
  end

  def append(problem, entry, id)
    file = self.class.alert_file(problem['session'])
    FileUtils.mkdir_p(File.dirname(file), mode: 0o700)
    line = entry.slice('kind', 'subject', 'since', 'project', 'first_seen', 'step')
                .merge('key' => id, 'at' => iso, 'confirmation' => problem['confirmation'], 'line' => problem['line'])
    File.open(file, File::WRONLY | File::APPEND | File::CREAT, 0o600) do |io|
      io.flock(File::LOCK_EX)
      io.write("#{JSON.generate(line)}\n")
    end
  end
end
