# Run reports, verdicts, the monthly ledger and the per-channel leases.
module "lease_ledger" {
  source = "../../compute/infra/modules/lease_ledger"

  bucket_name        = "changefabric-gate-${data.aws_caller_identity.current.account_id}"
  report_expiry_days = 30
}
