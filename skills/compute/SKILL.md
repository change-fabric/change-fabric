---
name: cf:compute
group: workflow
description: Runs work on remote AWS compute under a hard monthly cost cap. Covers gate runs, a full-suite run of one commit on CodeBuild or a launch-per-run EC2 instance, and reading its signed verdict. Refuses before any AWS write when the run could pass the month's cap.
---

# CF Compute

Remote compute for jobs the local machines should not carry. Every command
goes through `scripts/cf_remote.rb`, which uses only the `change-fabric`
profile in `us-east-1`, checks the account before any other call, and reads
its caps and rates from `config/remote.yml`.

## Gate runs

A gate run executes the full test suite for one commit on AWS, as a second
source of full-suite evidence when GitHub CI cannot run.

1. `ruby scripts/cf_remote.rb status` prints month-to-date spend against the
   target and the cap, and any live runs.
2. `ruby scripts/cf_remote.rb request <sha> --runner codebuild|ec2|both`
   starts the run. Omitting `--runner` uses `default_runner`. It refuses with
   exit 6 when spend plus the run's worst case (rate times hard timeout) would
   pass the cap, and with exit 7 when that runner already has a live run.
3. `ruby scripts/cf_remote.rb wait <run_ref>` polls to the end, charges the
   ledger and frees the lease. Always run it, even after a failure, or the
   lease holds until it expires.
4. `ruby scripts/cf_remote.rb verdict <sha> --policy-digest sha256:<hex>`
   verifies the signed receipts for the commit. Exit 0 means one verified; a
   run that only ended is not evidence.

Stop and tear down:

- `ruby scripts/cf_remote.rb teardown` stops running builds and sets the EC2
  group to 0.
- `ruby scripts/cf_remote.rb killswitch on|off` attaches or detaches the deny
  policy on the invoker role. Run it only as an approved script or after a
  phone tap.

Exit codes: 0 done, 1 run failed or no verified receipt, 2 usage, 3 refused
profile or account, 6 over cap, 7 lease held, 8 AWS call failed.

Never create AWS resources with the CLI; runners, buckets and budgets come
from Terraform. Never pass another profile; the script refuses it.
