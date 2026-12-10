# The change-fabric account's own state bucket, under this root's key. The
# bucket is bootstrapped once outside Terraform and shared with the other roots
# in that account.
terraform {
  backend "s3" {
    bucket       = "changefabric-tfstate-554340864373"
    key          = "gate/terraform.tfstate"
    region       = "us-east-1"
    profile      = "change-fabric"
    use_lockfile = true
  }
}
