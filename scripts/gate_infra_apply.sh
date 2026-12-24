#!/usr/bin/env bash
# Applies the saved gate/infra plan for the current commit, and only that plan.
# No prompts. Usage: scripts/gate_infra_apply.sh <sha256 printed by the plan>
#
# Refuses when the account is not change-fabric, when no plan exists for HEAD,
# when the sha256 does not match the plan file, or when the plan destroys
# anything (CF_GATE_ALLOW_DESTROY=1 permits a destroy plan, for rollback).
# Exit codes: 2 usage, 3 wrong account, 5 plan or sha mismatch, 6 destroy.
set -euo pipefail

PROFILE=change-fabric
ACCOUNT=554340864373

unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  echo "usage: $0 <sha256>" >&2
  exit 2
fi
want="$1"

root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/gate/infra"
out="${CF_REMOTE_PLAN_DIR:-$HOME/.claude/cf/remote/plans}"

actual="$(aws sts get-caller-identity --profile "$PROFILE" --query Account --output text)"
if [ "$actual" != "$ACCOUNT" ]; then
  echo "refused: profile $PROFILE resolves to account $actual, expected $ACCOUNT" >&2
  exit 3
fi

commit="$(git -C "$root" rev-parse HEAD)"
plan="$out/$commit.tfplan"
if [ ! -f "$plan" ] || [ ! -f "$out/$commit.json" ]; then
  echo "refused: no saved plan for commit $commit; run scripts/gate_infra_plan.sh" >&2
  exit 5
fi

sha="$(ruby -rdigest -e 'puts Digest::SHA256.file(ARGV[0]).hexdigest' "$plan")"
if [ "$sha" != "$want" ] || [ "$sha" != "$(cat "$out/$commit.sha256")" ]; then
  echo "refused: plan sha256 $sha does not match $want" >&2
  exit 5
fi

deletes="$(ruby -rjson -e '
  changes = JSON.parse(File.read(ARGV[0])).fetch("resource_changes", [])
  puts changes.count { |c| c.dig("change", "actions").include?("delete") }
' "$out/$commit.json")"
if [ "$deletes" != "0" ] && [ "${CF_GATE_ALLOW_DESTROY:-}" != "1" ]; then
  echo "refused: the plan destroys $deletes resource(s); set CF_GATE_ALLOW_DESTROY=1 only for a rollback" >&2
  exit 6
fi

terraform -chdir="$dir" apply -input=false -no-color "$plan"
mkdir -p "$out/applied"
mv "$plan" "$out/applied/$commit.tfplan"
echo "applied $commit sha256 $sha"
