# Remote inbox infrastructure

The server side of the cf:inbox remote verbs: a Ruby Lambda behind a function
URL, one DynamoDB table, one HMAC signing secret per party in Secrets
Manager, and, for the team inbox, an S3 bucket of encrypted files and an SNS
topic for the owner's email. It speaks the frozen agent-inbox protocol, so any client of that
protocol works against it, and this repo's client works against any server
of it.

## Protocol

Every request carries `X-Inbox-Party`, `X-Inbox-Timestamp` (unix seconds,
within 5 minutes of the server clock) and `X-Inbox-Signature`:
hex HMAC-SHA256 of `METHOD|TARGET|TS|hex(sha256(body))` under the party's
secret. TARGET is the path, plus `?` and the query re-encoded with keys
sorted (Go `url.Values.Encode`: `#` is `%23`, a space is `+`). The signer is
`scripts/inbox_remote/signer.rb`, shared by the client and this handler, and
`test/fixtures/inbox_remote/vectors.json` holds the published vectors.

| Route | Result |
|---|---|
| `POST /messages/{role}` | 201, the message with its `cursor`. Body `{"subject":"...","body":"..."}` |
| `GET /messages/{role}?since=&limit=` | 200 `{"messages":[...],"cursor":...}`, oldest first, at most 100 (default 50) |
| `PUT /docs/{name}` | 200, the new version. Every put is a new version |
| `GET /docs/{name}` | 200, the latest body as text, with `X-Doc-Version`, `X-Doc-Updated-By`, `X-Doc-Updated` |
| `GET /whoami` | 200 `{"party":...}` |

Roles and doc names match `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$` and are kept as
sent. Errors are JSON `{"error":...}`: `bad_role`, `bad_name`, `bad_message`
(with a `hint`), `bad_limit`, `bad_body` (400); `unauthorized` (401);
`forbidden` (403); `not_found` (404); `replay` (409); `too_large` with
`max_bytes` (413); `internal` (500).

- **Size.** Every body is capped at 64 KB. A declared `Content-Length` over
  the cap is refused before the body is read or the request authenticated.
- **Replay.** The sha256 of each accepted signature is claimed with a
  conditional put for 5 minutes. A second use, GET included, gets 409.
- **Polls.** Reads are strongly consistent, and a poll holds back messages
  younger than 2 seconds, so two senders that commit out of cursor order
  cannot make a reader skip one.
- **Retention.** A message can be read for 7 days. DynamoDB deletes the row
  some time after that, typically within a few days, and a poll skips it until
  then. A message stored before this rule keeps its 30 days. A doc version gets a 90 day
  expiry when a newer version replaces it; the latest version never expires.
- **Secrets.** A secret under 32 bytes is ignored, so an unset secret can
  never sign in. Secrets load at cold start.
- **Logs.** One line per request: method, route, status and party. Never a
  subject, body, doc or secret.

### Team routes

Added for the team inbox. They use the same signature and error shapes. An
older server answers them 404. `test/fixtures/inbox_remote/team_contract.json`
holds one request and response for each, used by both sides.

| Route | Who | Body and result |
|---|---|---|
| `GET /team` | any party | `{project, owner, scoped, files, limits, parties:[{party, person, public_key, key_created}]}`. Only parties with a live secret |
| `PUT /keys` | any party, for itself | `{public_key}` (base64, 32 bytes). A new version each time |
| `POST /files` | any party | `{id, size, recipients:[wrap]}`. 201 `{id, state, part_bytes, parts, object_bytes, upload_until}` or state `held` with `hold` |
| `GET /files/{id}` | sender or recipient | state, size, part layout, `expires_at`, the caller's own wrap, manifest |
| `POST /files/{id}/parts` | sender | `{parts:[{n, sha256}]}`, at most 10. Returns a URL and its headers per part |
| `GET /files/{id}/parts?after=` | sender | parts S3 holds: `n`, size, sha256. At most 1,000 |
| `POST /files/{id}/complete` | sender | `{manifest}`. Idempotent |
| `POST /files/{id}/wraps` | sender | adds recipients |
| `POST /files/{id}/downloads` | recipient or sender | `{id, parts: count}`. A download grant, or state `held` |
| `POST /downloads/{id}/parts` | the grant's party | `{parts:[n]}`, at most 10. Returns range-signed URLs |
| `POST /files/{id}/cancel`, `POST /downloads/{id}/cancel` | the party that started it, or the inbox owner | stops it |
| `GET /transfers` | inbox owner sees all, others their own | open alerts and holds |
| `POST /transfers/{id}/ack` | inbox owner | the owner has seen it; stops the retries |

New error codes: `no_files` (404, files are switched off), `not_recipient`
(403), `expired` (410), `held` (423), `size_mismatch` (409), `grant_used`
(409), `too_big` (413 with `max_bytes`), `upload_closed` (410), `busy` (503,
ask again). A bad request body is `bad_body` (400) with a `hint`. `held`
carries the transfer id as `hold`.

How the routes behave:

- **Waiting for approval.** Repeat `POST /files` with the same id, or
  `GET /files/{id}`: the first call after the approval starts the upload. For
  a download, repeat the same `POST /files/{id}/downloads`.
- **Download ids.** `id` is required: 32 hex characters chosen by the client.
  Repeating the request with the same id returns the same grant and counts
  nothing again. The same id with another file or part count, or after the
  grant is used up, is `grant_used`; pick a new id. Another party's id is
  `forbidden`, and an ended grant is `expired`.
- **Retries.** A repeated `POST /files` keeps the wraps it stored first. A
  repeated `complete` keeps the first manifest and may first answer `busy`
  while S3 is still joining a large file.
- **Faults.** `busy` on a start means nothing is lost: repeat it with the same
  id. An approval already given stays with it, and its bytes count once.
- **Ended uploads.** A cancelled or failed upload answers `upload_closed`.
  Start again with a new id. A part of the wrong size at completion fails the
  upload.
- **Transfers.** A `GET /transfers` row also has `acknowledged` and `file`,
  and `download` when it is a download. Those ids are what the owner cancels.
  An acknowledged alert is no longer listed. A hold is listed until decided.
- **Owner messages.** `inbox-system` writes to `<project>.<owner>` in plain
  text: subject `transfer <id>`, body `{"transfer","kind","bytes"}`. Trust
  the row from `GET /transfers`, not the message.

`id` is 32 hex characters chosen by the client, put with
`attribute_not_exists(pk)`, so a retried create is safe. The S3 key is `s/<id>`
or `l/<id>`: no person, no name. Stored part lengths are the plaintext length
plus 28 bytes; `scripts/inbox_remote/team.rb` computes the layout for both
sides.

### Allow-lists

`allow_lists` (the function's `INBOX_POLICY`) is empty by default, which
means open among parties.

- `read` maps a party to the roles it may poll (`"*"` for all). A party with
  no entry polls every role.
- `doc_write` maps a doc name to the parties that may write it, with a `"*"`
  key for every other doc. A doc with no entry and no `"*"` is writable by
  every party.

Any party may send to any role and read any doc.

With `scoped_reads` on, a party polls only `<project>.ALL`,
`<project>.<person>` and `<project>.<person>.<agent>`, plus whatever its
`read` entry lists. A party named `alice.mbp` is agent `mbp` of person
`alice`. It can claim (`remote bind`) only a role it may poll.

Roles are full names, project included. In a tfvars file, for a project `demo`
in which `alice.mbp` also polls the older role `QA` and only `bob.mbp` may write
the doc `demo.handoff`:

```hcl
allow_lists = {
  read      = { "alice.mbp" = ["demo.QA"] }
  doc_write = { "demo.handoff" = ["bob.mbp"] }
}
```

### Size and approval

- The client declares a file's size once. Every part length, byte range and
  total after that is the server's own number, and each presigned URL is
  signed for one exact length and SHA-256, or one exact range.
- Uploads and downloads are counted apart, for the whole inbox, over a rolling
  24 hours. Reaching `alert_gb` tells the owner and the transfer goes on.
  Reaching `hold_gb` holds that one transfer. Smaller ones still pass.
- No route approves a hold. The owner approves on a phone, and the client
  then changes the row with the owner's own AWS session.
- The owner's email and message are stored as pending and retried, at 1 to 30
  minute steps, until sent or acknowledged, for at most 7 days. Any signed
  request drives the retry, so there is no scheduler. A request sends at most
  one, after its own work is stored, and waits at most about 2 seconds for it.
- What the AWS account can see: who sent a file to whom, its size and times.
  It cannot see the name or the contents.

### Expiry of files

A file can be read for 7 days after it completes. S3 deletes by the age of the
upload, at a midnight UTC after these times:

| Prefix | Declared size | Time to upload | Deleted after | Unfinished upload dropped after |
|---|---|---|---|---|
| `s/` | under 10 GB | 1 day | 8 days | 2 days |
| `l/` | 10 GB or more | 7 days | 14 days | 8 days |

## Host your own

Everything below runs in your own AWS account; nothing points at anyone
else's.

1. **Build.** `./build.sh` stages `build/package` in a Docker Lambda build
   image (Docker and network for the gems, no AWS access).
2. **Backend.** Copy `backend.tf.example` to `backend.tf` with your own state
   bucket, or leave it out to keep state in a local file.
3. **Apply.** Pick a prefix and your parties:

   ```
   terraform init
   terraform apply -var aws_profile=<profile> -var prefix=<prefix> \
     -var 'parties=["alice","bob"]'
   ```

   Outputs: `url` (the endpoint), `function_name`, and `secret_names`. Each
   party secret starts empty, so nobody can sign in yet.
4. **Onboard each party.** From the operator's machine:

   ```
   ruby ~/.claude/cf/bin/inbox_remote_onboard.rb onboard --party alice \
     --prefix <prefix> --function <prefix>-agent-inbox --profile <sso profile> \
     --endpoint <https url> --notify <party>/<project>.<ROLE> [--party-profile P] [--region R]
   ```

   It mints a 48-byte secret into the operator's cf secret store and queues
   `~/.claude/cf/manual/queue/inbox-onboard-alice.sh`, which puts the secret
   into `<prefix>/agent-inbox/secret/alice` by `file://` and touches the
   function so warm instances reload. Run the script through the approval
   path (`approval_console.rb request --type run-script`, then
   `scripts/cf_run_approved.rb`). The secret is never printed, never on argv,
   never in chat.
5. **Hand the secret over** through a private channel such as a password
   manager share. On the party's machine:

   ```
   ruby ~/.claude/cf/bin/secret_intake.rb intake --name CF_INBOX_SECRET
   ruby ~/.claude/cf/bin/inbox_store.rb remote init --party alice --endpoint <url>
   ruby ~/.claude/cf/bin/secret_intake.rb push CF_INBOX_SECRET --to inbox-remote:alice
   ```

   The push prints `whoami: party alice` when the inbox accepts the secret.

## Team inbox

All of these default to off, and an inbox without them behaves as before.

| Variable | Default | Use |
|---|---|---|
| `project` | empty | names the mailboxes, for example `demo.alice.mbp` |
| `owner` | empty | the person who owns the inbox, for example `carol` |
| `owner_email` | empty | makes the SNS topic and its email subscription |
| `scoped_reads` | `false` | a party polls only its own mailboxes |
| `files_enabled` | `false` | the file routes |
| `alert_gb`, `hold_gb` | 50, 250 | thresholds, in units of 10^9 bytes |

Switch them on in this order:

1. List every role each existing party polls today in `allow_lists.read`. A
   role left out is refused from the next step on.
2. Set `project`, `owner`, `owner_email` and `scoped_reads`, and apply. Check
   that one person's poll of another person's mailbox gets 403.
3. Click the link in the confirmation email. The topic is the
   `owner_topic_arn` output.
4. Prove on real S3, in your region, that a presigned part URL refuses a
   longer part, a wrong checksum and a different range. Only then set
   `files_enabled`.

On the owner's machine, releasing a held transfer needs
`~/.claude/cf/secrets/inbox_remote/profiles/<name>/owner.json`, mode 0600:

| Field | Value |
|---|---|
| `aws_profile` | the owner's AWS profile |
| `table` | `<prefix>-agent-inbox` |
| `region` | the inbox's region |
| `console` | the host of the owner's approval console, from the consoles `approval_console.rb status` lists. Only a tap there opens a hold. Run the hold commands in a repo whose CHANGE.md lists it |

About 40 agents fit: their names and secret names share the function's 4 KB
of environment.

### Runbook

- **Add an agent.** Add `<person>.<agent>` to `parties`, apply, and onboard it.
- **Rotate a secret.** Onboard the party again.
- **Revoke an agent.** Put the value `revoked` in its secret and touch the
  function so warm instances reload. A value under 32 bytes cannot sign in, and
  the agent leaves `GET /team`. Keep it in `parties`: removing it deletes the
  secret, which `redeploy.sh` refuses. A URL it already holds lasts at most 15
  minutes.
- **Stop files.** Set `files_enabled` to `false` and apply. Messages go on.
- **Stop everything.** Set `reserved_concurrency` to 0 and apply.

## Redeploy

`redeploy.sh <sha>` builds, plans and applies one exact merged commit, and
refuses a plan that would destroy or replace the function URL (a new endpoint
every party must re-init), the function, its role or a public permission, the
table, a party secret, the file bucket, or the owner's topic. It is prompt-free, so it runs only through
the approval path, like any queued manual script.

### Two stacks from one checkout

Keep one variables file and one backend file per stack, outside the repo, and
an empty `backend "s3" {}` block in `backend.tf`:

```
CF_AWS_PROFILE=<profile> CF_EXPECTED_ACCOUNT=<12 digits> CF_INBOX_PREFIX=<prefix> \
  CF_INBOX_VAR_FILE=/abs/demo.tfvars CF_INBOX_BACKEND_CONFIG=/abs/demo.backend \
  ./redeploy.sh <sha>
```

`parties` then goes in the variables file. The prefix and profile always come
from the environment. Terraform's working data is kept apart per prefix.
Without a backend file, state is one local file for the whole checkout, so use
that for a single stack only.

## Cost

Pay per request throughout: on-demand DynamoDB, a 512 MB arm64 function with
reserved concurrency 5 (a flood queues as 429s instead of scaling), and one
Secrets Manager secret per party ($0.40 a month), which is most of the monthly
cost at small volume. With files, 100 GB held for a week is about $0.54, and
downloads are $0.09 per GB. Downloads are the real cost, which is why they are
counted. Prices are us-east-1 list prices.

## Tests

`test/inbox_remote_lambda_test.rb` ports the reference handler tests to
minitest against an in-memory DynamoDB client, checks the signature vectors
on the server side, and round-trips the client against the handler.
`test/inbox_team_server_test.rb` covers scoped reads, keys and expiry, and
`test/inbox_files_server_test.rb` files, thresholds and owner notices. No test
reaches AWS.
