output "bucket" {
  value = module.lease_ledger.bucket_name
}

output "invoker_role_arn" {
  value = module.budget_killswitch.invoker_role_arn
}

output "deny_policy_arn" {
  value = module.budget_killswitch.deny_policy_arn
}

output "sweeper_function" {
  value = module.sweeper.function_name
}
