# frozen_string_literal: true

require 'openssl'
require 'optparse'
require_relative 'aws_operator'
require_relative 'enroll'
require_relative 'new_code'
require_relative 'sync'

module ApprovalConsoleCli
  # `totp-rotate --console <rpId> --profile <aws profile> --label <name>`: gives
  # one enrolled console a new TOTP seed of its own. Other consoles, passkeys,
  # receipt keys, pins and open requests are untouched; an open request then
  # needs the new code. Running it again after an interruption finishes the
  # interrupted change instead of starting another.
  module Rotate
    USAGE = 'usage: approval_console.rb totp-rotate --console <rpId> --profile <aws profile> --label <name> ' \
            '[--only-if-shared] [--function NAME]'

    module_function

    def run(args, ctx)
      opts = parse(args)
      unless opts
        ctx.stderr.puts USAGE
        return 1
      end
      refusal = ApprovalConsoleCli.human_only_refusal(ctx.stdin, ctx.env, ctx.parents) || unready(opts, ctx)
      return refuse(ctx, refusal) if refusal

      own = ctx.store.own_code
      if opts[:only_if_shared] && own.usable? && !own.unfinished?
        note(ctx, "#{opts[:label]} already has its own code; nothing to do")
        return 0
      end
      rotate(opts, ctx)
    rescue ApprovalConsole::AwsOperator::Failed => e
      refuse(ctx, "#{e.message}; #{aftermath(ctx)}")
    end

    def parse(args)
      opts = { function: Enroll::FUNCTION }
      OptionParser.new do |o|
        o.on('--console RPID') { |value| opts[:console] = value }
        o.on('--profile NAME') { |value| opts[:profile] = value }
        o.on('--label NAME') { |value| opts[:label] = value }
        o.on('--function NAME') { |value| opts[:function] = value }
        o.on('--only-if-shared') { opts[:only_if_shared] = true }
      end.parse(args)
      opts[:region] = Enroll::URL_SHAPE.match("https://#{opts[:console]}")&.[](2)
      opts if opts[:region] && !opts[:profile].to_s.empty? && opts[:label].to_s.match?(NewCode::LABEL)
    rescue OptionParser::ParseError
      nil
    end

    # Binds ctx.store to the console; nil or why it cannot be rotated here.
    def unready(opts, ctx)
      return 'this machine has no TOTP seed; run totp-enroll first' unless ctx.store.enrolled?

      ctx.store.migrate!
      ctx.store = ctx.store.for_console(opts[:console])
      ctx.store.unenrolled_reason
    end

    def rotate(opts, ctx)
      operator = Enroll.operator(opts, ctx)
      env = operator.function_env(opts[:function])
      problem = wrong_console(operator, env, opts, ctx)
      return refuse(ctx, problem) if problem
      return report(NewCode.finish(operator, env, ctx), opts, ctx, finished: true) if ctx.store.own_code.resumable?

      queued = unsynced_problem(ctx)
      return refuse(ctx, queued) if queued

      row = operator.item(env['TABLE_NAME'], "M##{ctx.store.machine_id}", 'SEED')
      return refuse(ctx, 'the console has no code for this machine; run enroll first') unless row

      report(NewCode.set(operator, env, opts[:label], ctx, was: row['ciphertext']), opts, ctx)
    end

    # A wrong AWS profile must stop before a secret is shown.
    def wrong_console(operator, env, opts, ctx)
      live = operator.function_url(opts[:function])
      return "#{opts[:function]} answers on #{live}, not #{ctx.store.base_url}" unless live.chomp('/') == ctx.store.base_url.to_s.chomp('/')

      meta = operator.item(env['TABLE_NAME'], "M##{ctx.store.machine_id}", 'META')
      "the console does not hold this machine's key; run enroll first" unless meta && same_key?(meta['machine_key'], ctx.store.machine_key)
    end

    def same_key?(pem, key)
      !key.nil? && OpenSSL::PKey.read(pem.to_s).public_to_der == key.public_to_der
    rescue OpenSSL::PKey::PKeyError
      false
    end

    # Queued offline approvals carry codes from the seed about to go.
    def unsynced_problem(ctx)
      return nil if ctx.store.unsynced.empty?

      client = ctx.client
      ApprovalConsole::Sync.run(store: ctx.store, client: client) if client
      'offline approvals are still waiting to sync; run sync first' unless ctx.store.unsynced.empty?
    end

    def report(result, opts, ctx, finished: false)
      case result
      when :done
        note(ctx, "#{finished ? 'finished the earlier change: ' : ''}#{ctx.store.own_code.label} now needs its own code. Other consoles are unchanged.")
        0
      when :no_code then refuse(ctx, "no valid code from the new secret was typed; #{aftermath(ctx)}")
      when :busy then refuse(ctx, 'another run left a change unfinished; this secret was dropped, run this again to finish that one')
      when :queued then refuse(ctx, 'an offline approval was queued meanwhile; nothing changed, run this again')
      when :changed then refuse(ctx, changed(opts, ctx))
      end
    end

    def changed(opts, ctx)
      return "another run settled this change first; this secret was dropped, check `status` to see which code #{opts[:label]} uses now" unless ctx.store.own_code.unfinished?

      "the console's code for this machine was changed by something else; neither the new secret nor the old code can be relied on, run this again for #{opts[:label]}"
    end

    def aftermath(ctx) = NewCode.aftermath(ctx.store.own_code, 'totp-rotate')

    def refuse(ctx, reason) = ApprovalConsoleCli.refuse(ctx.stderr, 'totp-rotate', reason)

    def note(ctx, text) = ctx.stderr.puts("[approval_console] #{text}")
  end
end
