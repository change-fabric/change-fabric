# The daily teardown at 03:00 America/Chicago, and the stop path from the
# budgets.
module "sweeper" {
  source = "../../compute/infra/modules/sweeper"

  name                = "cf-remote-sweeper"
  project_tag         = "changefabric-compute"
  channels            = ["deferred", "urgent", "gate"]
  schedule_expression = "cron(0 3 * * ? *)"
  schedule_timezone   = "America/Chicago"
  invoker_role_name   = module.budget_killswitch.invoker_role_name
  invoker_role_arn    = module.budget_killswitch.invoker_role_arn
  deny_policy_arn     = module.budget_killswitch.deny_policy_arn
  stop_topic_arn      = module.budget_killswitch.stop_topic_arn
}
