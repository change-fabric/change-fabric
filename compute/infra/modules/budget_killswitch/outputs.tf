output "alerts_topic_arn" {
  value = aws_sns_topic.alerts.arn
}

output "stop_topic_arn" {
  value = aws_sns_topic.stop.arn
}

output "invoker_role_name" {
  value = aws_iam_role.invoker.name
}

output "invoker_role_arn" {
  value = aws_iam_role.invoker.arn
}

output "deny_policy_arn" {
  value = aws_iam_policy.deny.arn
}
