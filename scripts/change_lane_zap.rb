#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'tmpdir'
require_relative 'change_lane'
require_relative 'change_docker'
require_relative 'change_findings'

# The OWASP ZAP penetration-test lane. Runs the digest-pinned ZAP image's
# baseline automation (a passive spider plus passive checks: security headers,
# cookie flags, information leakage, known-vulnerable libraries) against each
# in-scope target on the run network, then parses ZAP's JSON report so every
# alert becomes a finding. The baseline sends no attack traffic, so it is safe
# against a local stack.
#
# Gate policy is this lane's own, stated here because it is a release gate rather
# than a mirror of ZAP's WARN/FAIL exit convention: a high-risk alert fails the
# lane; with `strict: true` any low-risk-or-above alert fails. Everything below
# the fail bar is a warn and still appears in the report. This is the net-new
# lane: no ZAP automation existed in the platform's source repos, so this defines
# the contract rather than porting one.
class ChangeLaneZap < ChangeLane
  # ZAP riskcode: 0 informational, 1 low, 2 medium, 3 high.
  RISK = { '0' => 'informational', '1' => 'low', '2' => 'medium', '3' => 'high' }.freeze

  # The script each mode runs inside the pinned image.
  SCRIPTS = { 'baseline' => 'zap-baseline.py', 'full' => 'zap-full-scan.py' }.freeze

  # The packaged scans exit 0 (clean), 1 (a FAIL rule) or 2 (a WARN rule) once
  # they finish. Any other exit means the scan did not complete.
  FINISHED_EXITS = [ 0, 1, 2 ].freeze

  # The passive baseline always runs. An active `full` scan runs only when the
  # run context says the caller re-checked the profile's allow_active_scan
  # opt-in (the schedule runner, or a standalone `zap --mode full`); anything
  # else is refused with one failing finding before any container starts.
  # Config validation already rejects full outside a schedule override, so
  # this is the last line of defense, and a refusal fails the lane rather than
  # reading as a clean run.
  def run
    return [ mode_refusal ] unless mode == 'baseline' || (mode == 'full' && active_scan_allowed?)

    targets.flat_map { |target| scan(target) }
  end

  # An active scan submits forms.
  def repeatable? = mode == 'baseline'

  # baseline (passive, the default) or full (active). Read from the lane config.
  def mode = @config.fetch('mode', 'baseline').to_s

  private

  # Delegates to the config so the lane and `doctor`'s resolved-target report
  # can never disagree about what this scan is actually about to hit.
  def targets = @config.targets(@context.target_url)

  def strict? = @config.fetch('strict', false)

  def active_scan_allowed? = @context.respond_to?(:active_scan_allowed) && @context.active_scan_allowed == true

  def mode_refusal
    Finding.new(lane: 'zap', check: 'scan mode', target: targets.join(', '), status: 'fail', severity: 'high',
                detail: "zap lane refused mode '#{mode}': an active scan (mode: full) runs only from a schedule " \
                        'or a standalone zap --mode full run whose profile sets allow_active_scan: true')
  end

  def scan(target)
    Dir.mktmpdir('cf-change-zap') do |dir|
      report = 'report.json'
      out, status = execute(target, dir, report)
      @context.log("[zap] #{target} exit #{exit_code(status)}")
      alerts_findings(target, File.join(dir, report), status, out)
    end
  end

  def execute(target, dir, report)
    ChangeDocker.run(
      network: @context.network,
      image: ChangeDocker::ZAP_IMAGE,
      args: [ SCRIPTS.fetch(mode), '-t', target, '-J', report, '-r', 'report.html' ],
      mounts: { dir => '/zap/wrk' },
      name: "#{ChangeDocker::RESOURCE_PREFIX}zap-#{SecureRandom.hex(4)}",
      # The lane config sets no ZAP time limit (only mode and targets), so the
      # bound is the :eternal class, 3600 s per target; a longer scan is killed
      # and reported as INFRA_FAILURE.
      size: :eternal
    )
  end

  def alerts_findings(target, report, status, out)
    alerts = parse_alerts(report)
    findings = Array(alerts).map { |alert| alert_finding(target, alert) }
    # A scan killed at its deadline never finished: whatever report exists is
    # partial, so the lane fails, keeping any alerts it did record.
    return [ killed_finding(target, out) ] + findings if ChangeDocker.killed?(status)

    problem = scan_problem(status, alerts)
    return [ unfinished_finding(target, problem, out) ] + findings if problem
    return findings unless findings.empty?

    [ Finding.new(lane: 'zap', check: "#{mode} scan", target: target, status: 'pass', severity: 'info', detail: 'no alerts') ]
  end

  # Why this run cannot count as a finished scan, or nil when it can. "No
  # alerts" means something only when ZAP finished and left a report to read.
  def scan_problem(status, alerts)
    code = exit_code(status)
    return "ZAP did not finish (exit #{code || 'unknown'})" unless FINISHED_EXITS.include?(code)

    'ZAP left no readable report' if alerts.nil?
  end

  # Surfaces the tail of ZAP's own output rather than a generic string, since
  # the cause is usually actionable (the target is unreachable from inside the runner: a hostname the
  # ZAP container cannot resolve, or a TLS endpoint served by a proxy that is not
  # on this run's docker network). Configure boot.network so the runner shares
  # the network that can reach the target, or point the target at a
  # network-internal service url.
  def unfinished_finding(target, problem, out)
    Finding.new(lane: 'zap', check: "#{mode} scan", target: target, status: 'fail', severity: 'high',
                detail: "#{problem}, so the target was not scanned: #{output_tail(out)}")
  end

  def killed_finding(target, out)
    Finding.new(lane: 'zap', check: "#{mode} scan", target: target, status: 'fail', severity: 'high',
                detail: "ZAP scan did not finish: #{out.to_s.lines.first.to_s.strip}")
  end

  # The last few non-empty lines of ZAP's combined output, which name the real
  # failure (a resolution error, a connection refused, a TLS handshake failure).
  def output_tail(out)
    lines = out.to_s.lines.map(&:strip).reject(&:empty?)
    tail = lines.last(4).join(' | ')
    tail.empty? ? 'no output captured' : tail
  end

  def alert_finding(target, alert)
    risk = RISK.fetch(alert['riskcode'].to_s, 'unknown')
    Finding.new(lane: 'zap', check: alert['alert'].to_s, target: target,
                status: alert_status(alert['riskcode'].to_s), severity: risk,
                location: instance_url(alert), detail: alert['name'].to_s,
                help: alert['reference'].to_s.split.first.to_s)
  end

  # High risk always fails; low-and-above fails only under strict. Below the bar
  # is a warn.
  def alert_status(riskcode)
    return 'fail' if riskcode == '3'
    return 'fail' if strict? && riskcode.to_i >= 1

    'warn'
  end

  def instance_url(alert)
    alert['instances']&.first&.fetch('uri', '').to_s
  end

  # ZAP writes site[].alerts[] in the JSON report. Nil when there is no report
  # or it is not one, which is not the same as a report with no alerts.
  def parse_alerts(report)
    data = JSON.parse(File.read(report))
    return unless data.is_a?(Hash) && data['site'].is_a?(Array)

    data['site'].flat_map { |site| Array(site['alerts']) }
  rescue JSON::ParserError, SystemCallError
    nil
  end

  def exit_code(status) = status.respond_to?(:exitstatus) ? status.exitstatus : nil
end
