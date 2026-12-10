# frozen_string_literal: true

require_relative "../../scripts/change_pr_facts"

# Answers the merge guard's GitHub CI reads as gh does for a branch with no
# protection (404 "Branch not protected"), so a base CHANGE.md that pins no
# required_checks requires no CI and the guard tests that are not about CI
# never reach GitHub. Include it in a ChangeMergeGuard test subclass.
module UnprotectedCiApi
  private

  def ci_target
    [ ->(*_args) { raise ChangePrFacts::Unreadable, "gh api repos/x/y failed: gh: Branch not protected (HTTP 404)" }, "acme/widgets" ]
  end
end
