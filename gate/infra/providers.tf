# One provider, pinned to the change-fabric profile and account. A plan run
# with credentials for any other account fails before it reads a resource.
provider "aws" {
  region              = "us-east-1"
  profile             = "change-fabric"
  allowed_account_ids = [var.account_id]

  # Every resource carries the compute tags. The cap budget filters on Project,
  # and the sweeper only touches resources with this Project value.
  default_tags {
    tags = {
      Project   = "changefabric-compute"
      Channel   = "gate"
      Root      = "gate/infra"
      ManagedBy = "terraform"
    }
  }
}

data "aws_caller_identity" "current" {}
