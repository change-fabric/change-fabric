#!/usr/bin/env bash
# Plans gate/infra into a saved plan bound to the current commit and the
# change-fabric account. No prompts. Writes <commit>.tfplan, .txt, .json and
# .sha256 under CF_REMOTE_PLAN_DIR (default ~/.claude/cf/remote/plans), prints
# the add, change and destroy counts and the sha256 that
# scripts/gate_infra_apply.sh needs.
#
# Needs CF_GATE_ALERT_EMAIL: the address budget and sweeper mail goes to.
# Exit codes: 2 usage, 3 wrong account, 4 uncommitted infra changes.
set -euo pipefail

PROFILE=change-fabric
ACCOUNT=554340864373

# Credentials come from the pinned profile only.
unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/gate/infra"
out="${CF_REMOTE_PLAN_DIR:-$HOME/.claude/cf/remote/plans}"

if [ -z "${CF_GATE_ALERT_EMAIL:-}" ]; then
  echo "refused: set CF_GATE_ALERT_EMAIL to the address that receives budget mail" >&2
  exit 2
fi

actual="$(aws sts get-caller-identity --profile "$PROFILE" --query Account --output text)"
if [ "$actual" != "$ACCOUNT" ]; then
  echo "refused: profile $PROFILE resolves to account $actual, expected $ACCOUNT" >&2
  exit 3
fi

if [ -n "$(git -C "$root" status --porcelain -- gate/infra compute/infra)" ]; then
  echo "refused: gate/infra or compute/infra has uncommitted changes; a saved plan must match a commit" >&2
  exit 4
fi

commit="$(git -C "$root" rev-parse HEAD)"
mkdir -p "$out"
plan="$out/$commit.tfplan"

terraform -chdir="$dir" init -input=false -no-color >/dev/null
terraform -chdir="$dir" plan -input=false -no-color -out="$plan" -var "alert_email=$CF_GATE_ALERT_EMAIL" >/dev/null
terraform -chdir="$dir" show -no-color "$plan" >"$out/$commit.txt"
terraform -chdir="$dir" show -json "$plan" >"$out/$commit.json"
sha="$(ruby -rdigest -e 'puts Digest::SHA256.file(ARGV[0]).hexdigest' "$plan")"
echo "$sha" >"$out/$commit.sha256"

ruby -rjson -e '
  changes = JSON.parse(File.read(ARGV[0])).fetch("resource_changes", [])
  count = ->(action) { changes.count { |c| c.dig("change", "actions").include?(action) } }
  puts "add #{count.call("create")} change #{count.call("update")} destroy #{count.call("delete")}"
' "$out/$commit.json"
echo "commit $commit"
echo "plan $out/$commit.txt"
echo "sha256 $sha"
