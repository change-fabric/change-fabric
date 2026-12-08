# frozen_string_literal: true

# The one round cap, in a file with no requires so that roast.rb and
# design_config.rb can both load it without a cycle.
module Roast
  # Set by the maintainer on 2026-12-08; change it here only.
  # DesignConfig::DEFAULT_ROAST['rounds'] reads it.
  DEFAULT_CAP = 12
end
