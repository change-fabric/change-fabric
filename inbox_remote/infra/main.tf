# The remote inbox: one DynamoDB table, one arm64 Ruby Lambda behind a function
# URL, one HMAC signing secret per party, a bucket for encrypted files and an
# optional email topic for the owner. Secret values are never set here,
# so they never enter state: inbox_remote_onboard.rb queues the put.
#
# Build first: ./build.sh. Backend: copy backend.tf.example to backend.tf.
terraform {
  required_version = ">= 1.9" # a variable validation may read another variable

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    # Zips the staged package directory (build.sh) at plan time.
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

provider "aws" {
  region  = var.region
  profile = var.aws_profile

  default_tags {
    tags = {
      Project   = "${var.prefix}-agent-inbox"
      ManagedBy = "terraform"
      Root      = "inbox_remote/infra"
    }
  }
}

locals {
  name = "${var.prefix}-agent-inbox"
}
