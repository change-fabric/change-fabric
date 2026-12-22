# frozen_string_literal: true

require 'base64'
require 'json'
require 'fileutils'
require 'time'

module ApprovalConsole
  # One console's own TOTP seed on this machine, in consoles/<rp_id>/. The seed
  # and its replay fence share a file, so a crash can never leave one without
  # the other. A console that never had one uses the machine's shared seed.
  #
  #   own_code.json        the seed in use, its label, fence and lockout
  #   own_code.next.json   a change not yet known to be finished: the new seed,
  #                        its ciphertext and the ciphertext it replaces
  #   own_code.set         empty; says own_code.json must be there, so a lost
  #                        file fails closed instead of reading as shared
  #
  # The next file is written before the console's SEED row changes and renamed
  # into place after it, so the new seed is never only on the console.
  class OwnCode
    # Its message never quotes the file: a JSON error would print the seed.
    class Unreadable < StandardError; end

    FILE = 'own_code.json'
    NEXT = 'own_code.next.json'
    MARK = 'own_code.set'
    SEED_BYTES = 20

    # Every counter present and of its type: a missing one would read as fresh.
    def self.state?(state)
      count = ->(value) { value.is_a?(Integer) && !value.negative? }
      state.is_a?(Hash) && %w[last_step failures lockouts locked_until].all? { |key| state.key?(key) } &&
        (state['last_step'].nil? || count.call(state['last_step'])) && count.call(state['failures']) && count.call(state['lockouts']) &&
        (state['locked_until'].nil? || !Time.iso8601(state['locked_until'].to_s).nil?)
    rescue ArgumentError
      false
    end

    # write: (path, text), atomic and 0600.
    def initialize(dir, write:)
      @dir = dir
      @write = write
    end

    def exist? = File.file?(mark) || File.file?(current)

    def unfinished? = File.file?(staged)

    def usable? = readable?(current)

    # False for a damaged or voided next file: only a new rotation gets past it.
    def resumable? = unfinished? && readable?(staged)

    def seed = Base64.strict_decode64(read(current)['seed'])

    def label = read(current)['label']

    # Whether the seed in use is the one the console holds as `ciphertext`.
    def holds?(ciphertext) = usable? && !ciphertext.nil? && read(current)['ciphertext'] == ciphertext

    # The fence and lockout counters.
    def state = read(current)['state']

    def write_state(state)
      @write.call(current, JSON.pretty_generate(read(current).merge('state' => state)))
      set_mark
    end

    # { 'seed', 'label', 'ciphertext', 'replaces', 'old_works', 'state' } of the
    # unfinished change. old_works is false when it was staged over one that
    # could not be read, so the console may hold neither this seed nor the old.
    def pending = read(staged)

    def stage(seed:, label:, ciphertext:, replaces:, state:)
      old_works = !unfinished?
      @write.call(staged, JSON.pretty_generate('seed' => Base64.strict_encode64(seed), 'label' => label.to_s,
                                               'ciphertext' => ciphertext, 'replaces' => replaces,
                                               'old_works' => old_works, 'state' => state))
      sync_dir
    end

    # Puts the staged seed in use with `state` as its fence.
    def promote(state)
      @write.call(staged, JSON.pretty_generate(pending.merge('state' => state)))
      File.rename(staged, current)
      set_mark
      sync_dir
    end

    # Back to the seed in use, for a change known not to have happened.
    def discard = FileUtils.rm_f(staged)

    # Drops the staged seed when the console holds some third one: offline
    # codes stay refused until a new rotation, because the old seed is gone too.
    def void = @write.call(staged, '')

    # Every file here that holds a seed.
    def files = [ current, staged ].select { |file| File.file?(file) }

    private

    def current = File.join(@dir, FILE)

    def staged = File.join(@dir, NEXT)

    def mark = File.join(@dir, MARK)

    def set_mark = File.file?(mark) || @write.call(mark, '')

    def readable?(file)
      read(file)
      true
    rescue Unreadable
      false
    end

    # A new name is only durable once its directory is.
    def sync_dir = File.open(@dir, &:fsync)

    def read(file)
      data = JSON.parse(File.read(file))
      return data if data.is_a?(Hash) && seed?(data['seed']) && data['label'].is_a?(String) && self.class.state?(data['state'])

      raise JSON::ParserError
    rescue JSON::ParserError, SystemCallError, ArgumentError
      raise Unreadable, "the code file of console #{File.basename(@dir)} is missing or damaged; run totp-rotate for it", cause: nil
    end

    def seed?(text) = text.is_a?(String) && Base64.strict_decode64(text).bytesize == SEED_BYTES
  end
end
