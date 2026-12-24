# The cap, the target notice, the operating stop and the kill switch. A budget
# alert on the stop topic wakes the sweeper, which attaches the deny policy to
# the invoker role and tears every compute resource down.
module "budget_killswitch" {
  source = "../../compute/infra/modules/budget_killswitch"

  name_prefix           = "cf-remote"
  project_tag           = "changefabric-compute"
  planned_limits_usd    = var.planned_limits_usd
  target_usd            = var.target_usd
  operating_daily_usd   = var.operating_daily_usd
  operating_monthly_usd = var.operating_monthly_usd
  alert_email           = var.alert_email
}
