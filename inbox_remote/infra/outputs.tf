output "url" {
  description = "The inbox endpoint: pass it to inbox_store.rb remote init --endpoint."
  value       = aws_lambda_function_url.inbox.function_url
}

output "function_name" {
  description = "Pass it to inbox_remote_onboard.rb onboard --function."
  value       = aws_lambda_function.inbox.function_name
}

output "files_bucket" {
  description = "The bucket that holds encrypted file parts."
  value       = aws_s3_bucket.files.bucket
}

output "owner_topic_arn" {
  description = "The SNS topic for the owner's email, or empty when owner_email is not set. Other tools of the same owner may publish to it."
  value       = join("", aws_sns_topic.owner[*].arn)
}

output "secret_names" {
  description = "The Secrets Manager secret per party."
  value       = { for p, s in aws_secretsmanager_secret.party : p => s.name }
}
