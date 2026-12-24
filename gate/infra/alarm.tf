# Two alarms, both mailed through the alerts topic: a compute resource that
# outlived a day (the sweeper reports the oldest age it found before teardown),
# and any sweeper error.
resource "aws_cloudwatch_metric_alarm" "resource_age" {
  alarm_name          = "cf-remote-resource-older-than-24h"
  alarm_description   = "A Project=changefabric-compute build or instance was older than 24 hours when the sweeper ran."
  namespace           = module.sweeper.metric_namespace
  metric_name         = module.sweeper.age_metric_name
  statistic           = "Maximum"
  period              = 86400
  evaluation_periods  = 1
  threshold           = 24
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [module.budget_killswitch.alerts_topic_arn]
}

resource "aws_cloudwatch_metric_alarm" "sweeper_errors" {
  alarm_name          = "cf-remote-sweeper-errors"
  alarm_description   = "The compute sweeper raised an error, so a teardown or a kill switch may not have happened."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = module.sweeper.function_name }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [module.budget_killswitch.alerts_topic_arn]
}
