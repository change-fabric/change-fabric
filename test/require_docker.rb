# frozen_string_literal: true

require "minitest"
require_relative "../scripts/change_docker"

# For a test that needs containers. In CI (ENV has CI, as the Rakefile reads
# it) Docker is always provisioned, so a missing daemon or one that cannot
# start containers is an infrastructure failure and the test fails. Locally
# the test skips with the usual text. The availability answer is cached per
# process, so the start probe runs once per run.
module RequireDocker
  REASONS = {
    no_daemon: "docker not available",
    cannot_start: "docker daemon answers but cannot start containers"
  }.freeze

  def require_docker!(ci: ENV.key?("CI"), status: ChangeDocker.docker_status)
    return if status == :ok

    flunk "INFRA_FAILURE: #{REASONS.fetch(status, status.to_s)}" if ci
    skip "docker not available"
  end
end

Minitest::Test.include(RequireDocker)
