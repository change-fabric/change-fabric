# frozen_string_literal: true

require "minitest"
require_relative "../scripts/change_docker"

# For a test that needs containers. In CI (ENV has CI, as the Rakefile reads
# it) Docker is always provisioned, so a missing daemon or one that cannot
# start containers is an infrastructure failure and the test fails. Locally
# the test skips, and the skip text says which: LOCAL_SKIPS holds exactly
# the two texts it may use. :unverified (local, no probe image present, never
# pulled) counts as usable; container_start_status prints a one-time notice
# to stderr naming the image to pull. A Docker test that fails after that
# notice is the expected local signal of a daemon that cannot start containers.
module RequireDocker
  LOCAL_SKIPS = {
    no_daemon: "docker not available",
    cannot_start: "docker cannot start containers"
  }.freeze
  USABLE = %i[ok unverified].freeze

  def require_docker!(ci: ENV.key?("CI"), status: ChangeDocker.container_start_status)
    return if USABLE.include?(status)

    reason = LOCAL_SKIPS.fetch(status, "docker status #{status}")
    flunk "INFRA_FAILURE: #{reason}" if ci
    skip reason
  end
end

Minitest::Test.include(RequireDocker)
