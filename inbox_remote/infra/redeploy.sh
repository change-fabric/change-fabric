#!/usr/bin/env bash
# Redeploys the remote inbox from one exact, merged commit. Prompt-free:
# running it is the approval, so run it through the approval path
# (approval_console.rb request --type run-script, then cf_run_approved.rb).
#
#   CF_AWS_PROFILE=<profile> CF_EXPECTED_ACCOUNT=<12 digits> CF_INBOX_PREFIX=<prefix> \
#     CF_INBOX_PARTIES=<a,b> inbox_remote/infra/redeploy.sh <full 40-character commit sha>
#
# Refuses unless, after `git fetch origin main`, HEAD equals the sha, the sha
# is an ancestor of origin/main, the tree is clean, and the AWS account is
# CF_EXPECTED_ACCOUNT. A plan that would destroy the function URL (a new
# endpoint every party must re-init), the table, or a party secret is refused.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
want="${1:-}"

refuse() { echo "redeploy.sh: refusing: $*" >&2; exit 1; }

[[ "$want" =~ ^[0-9a-f]{40}$ ]] || refuse "pass the full 40-character commit sha to deploy as the only argument"
: "${CF_AWS_PROFILE:?set CF_AWS_PROFILE to your AWS profile name}"
: "${CF_EXPECTED_ACCOUNT:?set CF_EXPECTED_ACCOUNT to the account id to deploy into}"
: "${CF_INBOX_PREFIX:?set CF_INBOX_PREFIX to the name prefix}"
: "${CF_INBOX_PARTIES:?set CF_INBOX_PARTIES to a comma list of parties}"

cd "$repo"
git fetch --quiet origin main || refuse "git fetch origin main failed"
head="$(git rev-parse HEAD)"
[ "$head" = "$want" ] || refuse "HEAD is $head, not $want; check out that commit first"
git merge-base --is-ancestor "$want" origin/main || refuse "$want is not an ancestor of origin/main"
[ -z "$(git status --porcelain)" ] || refuse "the working tree is not clean"

export AWS_PROFILE="$CF_AWS_PROFILE"
account="$(aws sts get-caller-identity --query Account --output text)"
[ "$account" = "$CF_EXPECTED_ACCOUNT" ] || refuse "AWS account is $account, expected $CF_EXPECTED_ACCOUNT"
echo "deploying $want to account $account"

"$here/build.sh"

cd "$here"
IFS=, read -ra parties <<< "$CF_INBOX_PARTIES"
parties_hcl="[$(printf '"%s",' "${parties[@]}" | sed 's/,$//')]"
vars=(-var "aws_profile=$CF_AWS_PROFILE" -var "prefix=$CF_INBOX_PREFIX" -var "parties=$parties_hcl")
terraform init -input=false
terraform plan -input=false "${vars[@]}" -out=tfplan

# Never destroy the endpoint, its function, role or public permissions (the
# URL answers 403 or 5xx until the apply finishes), the messages, or a party's
# secret (deleting a secret locks that party out until it is onboarded again).
guarded='.resource_changes[] | select(.type=="aws_lambda_function_url" or .type=="aws_lambda_function" or .type=="aws_lambda_permission" or .type=="aws_iam_role" or .type=="aws_dynamodb_table" or .type=="aws_secretsmanager_secret") | select(.change.actions | index("delete")) | .address'
bad=$(terraform show -json tfplan | jq -r "$guarded")
if [ -n "$bad" ]; then
  rm -f tfplan
  refuse "the plan would replace or destroy: $bad"
fi

terraform apply -input=false tfplan
rm -f tfplan
echo "deployed $want"
