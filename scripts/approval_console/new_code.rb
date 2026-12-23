# frozen_string_literal: true

require 'securerandom'
require 'time'
require_relative 'aws_operator'
require_relative 'local_store'
require_relative 'totp'

module ApprovalConsoleCli
  # Gives one console its own TOTP seed: `totp-rotate` for an enrolled console,
  # `enroll` for every console after a machine's first. The human must type a
  # code from the new seed before anything is written anywhere.
  module NewCode
    TRIES = 3
    LABEL = /\A[A-Za-z0-9][A-Za-z0-9 ._-]{0,39}\z/
    # The service itself refused the write. Anything not listed (a timeout, a
    # lost connection, any 5xx) leaves the outcome unknown. The CLI retries, so even
    # this can follow a first attempt that landed: only the row decides.
    REFUSALS = %w[AccessDenied Validation ResourceNotFound ExpiredToken UnrecognizedClient InvalidSignature IncompleteSignature
                  MissingAuthenticationToken Throttling ProvisionedThroughputExceeded].freeze
    REFUSED = /An error occurred \((?:#{REFUSALS.join('|')})(?:Exception)?\)/

    module_function

    # :done, :no_code (the human did not confirm it), :queued (an offline
    # approval arrived meanwhile), :busy (another run's change is unfinished) or
    # :changed (someone else changed the row).
    # Raises AwsOperator::Failed; `own_code.unfinished?` then says whether the
    # outcome is unknown.
    def set(operator, env, label, ctx, was:)
      store = ctx.store
      seed, step = confirm(ctx, label)
      return :no_code unless seed

      cipher = operator.encrypt_seed(env['SEED_KEY_ID'], seed, store.machine_id, dir: store.dir)
      store.change_code do |own|
        # Staging over it could drop the only copy of a seed the console holds.
        next :busy if own.resumable?
        # It would carry a code from the seed about to go.
        next :queued if store.unsynced.any?

        own.stage(seed: seed, label: label, ciphertext: cipher, replaces: was, state: store.fresh_state(step))
        write(operator, env['TABLE_NAME'], own, ctx)
      end
    end

    # Finishes the change an earlier run left unfinished: the same write again.
    def finish(operator, env, ctx)
      ctx.store.change_code do |own|
        # Another run may have settled it while this one waited for the lock.
        next(own.usable? && !own.unfinished? ? :done : :changed) unless own.resumable?

        write(operator, env['TABLE_NAME'], own, ctx)
      end
    end

    def write(operator, table, own, ctx)
      pending = own.pending
      key = [ "M##{ctx.store.machine_id}", 'SEED' ]
      row = operator.item(table, *key)
      return promote(own, ctx) if holds?(row, pending)
      return drop(own, row) unless row&.fetch('ciphertext') == pending['replaces']

      refusal = put(operator, table, row || { 'pk' => key[0], 'sk' => key[1] }, pending, ctx)
      row = operator.item(table, *key)
      return promote(own, ctx) if holds?(row, pending)
      return drop(own, row) unless refusal

      own.discard if pending['old_works'] && refusal.message.match?(REFUSED)
      raise refusal
    end

    # Returns the failure, if any, for the caller to weigh against the row.
    # shown_at keeps the console's one-time secret page closed for this seed.
    def put(operator, table, row, pending, ctx)
      now = ctx.clock.call.utc.iso8601
      item = row.merge('ciphertext' => pending['ciphertext'], 'shown_at' => now, 'rotated_at' => now)
      was = pending['replaces']
      was ? operator.replace_seed(table, item, was: was) : operator.put_new(table, item)
      nil
    rescue ApprovalConsole::AwsOperator::Failed => e
      e
    end

    def holds?(row, pending) = !row.nil? && row['ciphertext'] == pending['ciphertext']

    def promote(own, ctx)
      own.promote(ctx.store.carried_state(own.pending['state'], now: ctx.clock.call))
      :done
    end

    # Another run may have finished first: then the seed in use is the live one.
    def drop(own, row)
      own.holds?(row&.fetch('ciphertext')) ? own.discard : own.void
      :changed
    end

    # What a person can rely on after a run that did not finish.
    def aftermath(own, verb)
      return 'nothing changed and the old code still works' unless own&.unfinished?

      "it is not known which code the console takes. Keep both app entries and run #{verb} again to finish"
    end

    # [seed, step] once the human typed a valid code from it, else nil. The
    # seed goes to /dev/tty only, on the alternate screen, cleared on the way out.
    def confirm(ctx, label)
      tty = ctx.tty_open.call or return nil
      seed = SecureRandom.random_bytes(ApprovalConsole::LocalStore::SEED_BYTES)
      show(tty, seed, label, ctx.store.label)
      step = read_step(tty, seed, ctx)
      step && [ seed, step ]
    rescue SystemCallError
      nil
    ensure
      close(tty)
    end

    def show(tty, seed, label, machine)
      secret = ApprovalConsole::Base32.encode(seed)
      name = "#{label}-#{machine}".gsub(/[^A-Za-z0-9._-]/, '-')
      tty.print(ALT_ON)
      tty.puts "NEW code for #{label} on this machine (any RFC 6238 app: SHA-1, 6 digits, 30 s)."
      tty.puts 'Add it to your app as a new entry; it is shown once.'
      tty.puts ''
      tty.puts "  secret: #{secret}"
      tty.puts "  uri:    otpauth://totp/cf:#{name}?secret=#{secret}&issuer=cf"
      tty.puts ''
    end

    def read_step(tty, seed, ctx)
      TRIES.times do
        tty.print 'Type the 6 digits the new entry shows now: '
        tty.flush
        typed = tty.gets or return nil
        result = ApprovalConsole::Totp.check(seed, typed.strip, now: ctx.clock.call)
        return result.step if result.ok?

        tty.puts 'That is not the code for this secret.'
      end
      nil
    end

    def close(tty)
      return unless tty

      tty.print("\e[2J\e[H#{ALT_OFF}")
      tty.flush
    rescue SystemCallError, IOError
      nil
    ensure
      tty.close if tty.respond_to?(:close)
    end
  end
end
