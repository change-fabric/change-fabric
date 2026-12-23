#!/usr/bin/env bash
# Redeploys the remote inbox from one exact, merged commit. Prompt-free:
# running it is the approval, so run it through the approval path
# (approval_console.rb request --type run-script, then cf_run_approved.rb).
#
#   CF_AWS_PROFILE=<profile> CF_EXPECTED_ACCOUNT=<12 digits> CF_INBOX_PREFIX=<prefix> \
#     CF_INBOX_PARTIES=<a,b> inbox_remote/infra/redeploy.sh <full 40-character commit sha>
#
# For a team inbox, or for more than one stack from one checkout, add:
#
#   CF_INBOX_VAR_FILE=<absolute path>        a tfvars file. It must then hold `parties`,
#                                            and CF_INBOX_PARTIES must be unset
#   CF_INBOX_BACKEND_CONFIG=<absolute path>  that stack's backend settings
#
# Terraform's working data is kept per prefix, so stacks never share a backend.
#
# Refuses unless, after `git fetch origin main`, HEAD equals the sha, the sha
# is an ancestor of origin/main, the tree is clean, and the AWS account is
# CF_EXPECTED_ACCOUNT. A plan that would destroy the function URL (a new
# endpoint every party must re-init), the table, a party secret, the file bucket
# or the owner's topic is refused. So is one that turns scoped reads off, which
# opens every mailbox to every party; to do that on purpose, set
# CF_INBOX_ALLOW_OPEN_READS=1.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
want="${1:-}"

refuse() { echo "redeploy.sh: refusing: $*" >&2; exit 1; }

[[ "$want" =~ ^[0-9a-f]{40}$ ]] || refuse "pass the full 40-character commit sha to deploy as the only argument"
: "${CF_AWS_PROFILE:?set CF_AWS_PROFILE to your AWS profile name}"
: "${CF_EXPECTED_ACCOUNT:?set CF_EXPECTED_ACCOUNT to the account id to deploy into}"
: "${CF_INBOX_PREFIX:?set CF_INBOX_PREFIX to the name prefix}"
# It names a directory below.
[[ "$CF_INBOX_PREFIX" =~ ^[a-z0-9][a-z0-9-]{0,40}$ ]] || refuse "CF_INBOX_PREFIX must be lower case letters, digits and dashes"
var_file="${CF_INBOX_VAR_FILE:-}"
backend_config="${CF_INBOX_BACKEND_CONFIG:-}"
if [ -n "$var_file" ]; then
  [[ "$var_file" = /* && -f "$var_file" ]] || refuse "CF_INBOX_VAR_FILE must be the absolute path of a file"
  # Two party lists could disagree, and the shorter one deletes secrets.
  [ -z "${CF_INBOX_PARTIES:-}" ] || refuse "set parties in CF_INBOX_VAR_FILE or in CF_INBOX_PARTIES, not both"
else
  : "${CF_INBOX_PARTIES:?set CF_INBOX_PARTIES to a comma list of parties}"
fi
if [ -n "$backend_config" ]; then
  [[ "$backend_config" = /* && -f "$backend_config" ]] || refuse "CF_INBOX_BACKEND_CONFIG must be the absolute path of a file"
  # Without a backend block Terraform only warns, then plans from empty state.
  grep -qE '^[[:space:]]*backend[[:space:]]+"' "$here"/*.tf || refuse "CF_INBOX_BACKEND_CONFIG needs a backend block; copy backend.tf.example to backend.tf"
fi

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
export TF_DATA_DIR="$here/.terraform/stacks/$CF_INBOX_PREFIX"
mkdir -p "$TF_DATA_DIR"
# After the file, so the profile and prefix checked above always win.
vars=(-var "aws_profile=$CF_AWS_PROFILE" -var "prefix=$CF_INBOX_PREFIX")
if [ -n "$var_file" ]; then
  vars=(-var-file "$var_file" "${vars[@]}")
else
  IFS=, read -ra parties <<< "$CF_INBOX_PARTIES"
  vars+=(-var "parties=[$(printf '"%s",' "${parties[@]}" | sed 's/,$//')]")
fi
init=(-input=false)
[ -z "$backend_config" ] || init+=(-reconfigure "-backend-config=$backend_config")
terraform init "${init[@]}"
terraform plan -input=false "${vars[@]}" -out=tfplan

# Never destroy the endpoint, its function, role or public permissions (the
# URL answers 403 or 5xx until the apply finishes), the messages, a party's
# secret (deleting a secret locks that party out until it is onboarded again),
# the files, or the owner's topic (a new one must be confirmed again).
guarded='.resource_changes[] | select(.type=="aws_lambda_function_url" or .type=="aws_lambda_function" or .type=="aws_lambda_permission" or .type=="aws_iam_role" or .type=="aws_dynamodb_table" or .type=="aws_secretsmanager_secret" or .type=="aws_s3_bucket" or .type=="aws_sns_topic" or .type=="aws_sns_topic_subscription") | select(.change.actions | index("delete")) | .address'
bad=$(terraform show -json tfplan | jq -r "$guarded")
if [ -n "$bad" ]; then
  rm -f tfplan
  refuse "the plan would replace or destroy: $bad"
fi

# A run without the stack's var file plans scoped_reads back to its default.
opened=$(terraform show -json tfplan | jq -r '.resource_changes[] | select(.type=="aws_lambda_function")
  | select(.change.before.environment[0].variables.INBOX_SCOPED_READS == "true" and .change.after.environment[0].variables.INBOX_SCOPED_READS != "true") | .address')
if [ -n "$opened" ] && [ "${CF_INBOX_ALLOW_OPEN_READS:-}" != 1 ]; then
  rm -f tfplan
  refuse "the plan turns scoped reads off, so any party could poll any mailbox. Pass the stack's CF_INBOX_VAR_FILE, or set CF_INBOX_ALLOW_OPEN_READS=1 if you mean it"
fi

terraform apply -input=false tfplan
rm -f tfplan
echo "deployed $want"
