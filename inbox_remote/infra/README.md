# Remote inbox infrastructure

The server side of the cf:inbox remote verbs: a Ruby Lambda behind a function
URL, one DynamoDB table, and one HMAC signing secret per party in Secrets
Manager. It speaks the frozen agent-inbox protocol, so any client of that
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
- **Retention.** Messages expire after 30 days. A doc version gets a 90 day
  expiry when a newer version replaces it; the latest version never expires.
- **Secrets.** A secret under 32 bytes is ignored, so an unset secret can
  never sign in. Secrets load at cold start.
- **Logs.** One line per request: method, route, status and party. Never a
  subject, body, doc or secret.

### Allow-lists

`allow_lists` (the function's `INBOX_POLICY`) is empty by default, which
means open among parties.

- `read` maps a party to the roles it may poll (`"*"` for all). A party with
  no entry polls every role.
- `doc_write` maps a doc name to the parties that may write it, with a `"*"`
  key for every other doc. A doc with no entry and no `"*"` is writable by
  every party.

Any party may send to any role and read any doc.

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

To add a party later, add it to `parties`, apply, and onboard it. To rotate a
secret, onboard the party again. To stop the service, set
`reserved_concurrency` to 0 and apply.

## Redeploy

`redeploy.sh <sha>` builds, plans and applies one exact merged commit, and
refuses a plan that would destroy or replace the function URL (a new endpoint
every party must re-init), the function, its role or a public permission, the
table, or a party secret. It is prompt-free, so it runs only through
the approval path, like any queued manual script.

## Cost

Pay per request throughout: on-demand DynamoDB, a 256 MB arm64 function with
reserved concurrency 5 (a flood queues as 429s instead of scaling), and one
Secrets Manager secret per party, which is most of the monthly cost at small
volume.

## Tests

`test/inbox_remote_lambda_test.rb` ports the reference handler tests to
minitest against an in-memory DynamoDB client, checks the signature vectors
on the server side, and round-trips the client against the handler. No test
reaches AWS.
