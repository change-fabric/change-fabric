# The package is staged by build.sh (handler, the shared signer, gems) and
# zipped here at plan time. output_base64sha256 drives source_code_hash so a
# rebuilt package redeploys.
data "archive_file" "inbox" {
  type        = "zip"
  source_dir  = "${path.module}/${var.package_dir}"
  output_path = "${path.module}/build/inbox.zip"
}

resource "aws_cloudwatch_log_group" "inbox" {
  name              = "/aws/lambda/${local.name}"
  retention_in_days = var.log_retention_days
}

resource "aws_lambda_function" "inbox" {
  function_name    = local.name
  role             = aws_iam_role.inbox.arn
  runtime          = "ruby3.4"
  architectures    = ["arm64"]
  handler          = "handler.handler"
  filename         = data.archive_file.inbox.output_path
  source_code_hash = data.archive_file.inbox.output_base64sha256
  memory_size      = 512
  timeout          = 60 # completing a large upload is one slow S3 call

  reserved_concurrent_executions = var.reserved_concurrency

  environment {
    variables = {
      INBOX_TABLE  = aws_dynamodb_table.inbox.name
      INBOX_POLICY = jsonencode(var.allow_lists)
      # Names, not ARNs: the whole environment is limited to 4 KB.
      INBOX_TOKEN_SECRETS = join(",", [for p, s in aws_secretsmanager_secret.party : "${p}=${s.name}"])
      INBOX_PROJECT       = var.project
      INBOX_OWNER         = var.owner
      INBOX_SCOPED_READS  = tostring(var.scoped_reads)
      INBOX_FILES         = tostring(var.files_enabled)
      INBOX_BUCKET        = aws_s3_bucket.files.bucket
      INBOX_TOPIC_ARN     = join("", aws_sns_topic.owner[*].arn)
      INBOX_ALERT_BYTES   = format("%.0f", var.alert_gb * 1000000000)
      INBOX_HOLD_BYTES    = format("%.0f", var.hold_gb * 1000000000)
    }
  }

  depends_on = [aws_cloudwatch_log_group.inbox, aws_iam_role_policy.inbox]
}

# Auth NONE: the handler authenticates every request with the party's HMAC.
# Function URLs are HTTPS only.
resource "aws_lambda_function_url" "inbox" {
  function_name      = aws_lambda_function.inbox.function_name
  authorization_type = "NONE"
}

# A public function URL needs both permissions. The second is scoped to URL
# calls, so a direct lambda:Invoke from an arbitrary principal stays denied.
# The statement ids are the reference implementation's: a new id replaces the
# statement, and the URL answers 403 between the delete and the create.
resource "aws_lambda_permission" "url" {
  statement_id           = "FunctionURLAllowPublicAccess"
  action                 = "lambda:InvokeFunctionUrl"
  function_name          = aws_lambda_function.inbox.function_name
  principal              = "*"
  function_url_auth_type = "NONE"
}

resource "aws_lambda_permission" "url_invoke" {
  statement_id             = "FunctionURLAllowInvokeViaUrl"
  action                   = "lambda:InvokeFunction"
  function_name            = aws_lambda_function.inbox.function_name
  principal                = "*"
  invoked_via_function_url = true
}
