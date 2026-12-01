#!/usr/bin/env ruby
# frozen_string_literal: true

require 'optparse'
require_relative 'hook_event'

# Logs one firing of the doctrine abort line ("stop and report if the spec and
# the tests conflict") as an intervention with rule doctrine/abort. Content
# free: the session id and the rule only, never the conflict text.
module AbortLog
  RULE = 'doctrine/abort'

  def self.record(session: nil, home: nil)
    session = session.to_s.empty? ? ENV.fetch('CLAUDE_SESSION_ID', '') : session
    HookEvent.record('intervention', session: session, home: home, rule_id: RULE,
                                     rule_version: HookEvent.rule_version('abort_log'), outcome: 'abort')
  end
end

if __FILE__ == $PROGRAM_NAME
  session = nil
  OptionParser.new do |opts|
    opts.banner = 'usage: abort_log.rb [--session ID]'
    opts.on('--session ID', 'session id (default: CLAUDE_SESSION_ID)') { |value| session = value }
  end.parse!
  exit(AbortLog.record(session: session) ? 0 : 1)
end
