data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  age_metric = "OldestResourceAgeHours"
  account    = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region
}

data "archive_file" "handler" {
  type        = "zip"
  source_file = "${path.module}/lambda/sweeper.rb"
  output_path = "${path.root}/.build/${var.name}.zip"
}

resource "aws_cloudwatch_log_group" "this" {
  name              = "/aws/lambda/${var.name}"
  retention_in_days = 30
}

data "aws_iam_policy_document" "trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  name               = var.name
  assume_role_policy = data.aws_iam_policy_document.trust.json
}

data "aws_iam_policy_document" "this" {
  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.this.arn}:*"]
  }

  statement {
    sid = "Discover"
    actions = [
      "codebuild:ListProjects",
      "codebuild:BatchGetProjects",
      "codebuild:ListBuildsForProject",
      "codebuild:BatchGetBuilds",
      "ec2:DescribeInstances",
      "autoscaling:DescribeAutoScalingGroups",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "StopBuilds"
    actions   = ["codebuild:StopBuild"]
    resources = ["arn:aws:codebuild:${local.region}:${local.account}:project/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Project"
      values   = [var.project_tag]
    }
  }

  statement {
    sid       = "TerminateTagged"
    actions   = ["ec2:TerminateInstances"]
    resources = ["arn:aws:ec2:${local.region}:${local.account}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Project"
      values   = [var.project_tag]
    }
  }

  statement {
    sid       = "ZeroTaggedGroups"
    actions   = ["autoscaling:UpdateAutoScalingGroup"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "autoscaling:ResourceTag/Project"
      values   = [var.project_tag]
    }
  }

  statement {
    sid       = "AgeMetric"
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = [var.metric_namespace]
    }
  }

  statement {
    sid       = "KillSwitch"
    actions   = ["iam:AttachRolePolicy"]
    resources = [var.invoker_role_arn]
    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values   = [var.deny_policy_arn]
    }
  }
}

resource "aws_iam_role_policy" "this" {
  name   = "sweep"
  role   = aws_iam_role.this.id
  policy = data.aws_iam_policy_document.this.json
}

resource "aws_lambda_function" "this" {
  function_name    = var.name
  role             = aws_iam_role.this.arn
  runtime          = "ruby3.4"
  handler          = "sweeper.CfRemoteSweeper::Handler.process"
  filename         = data.archive_file.handler.output_path
  source_code_hash = data.archive_file.handler.output_base64sha256
  timeout          = 300
  memory_size      = 256

  environment {
    variables = {
      PROJECT_TAG       = var.project_tag
      INVOKER_ROLE_NAME = var.invoker_role_name
      DENY_POLICY_ARN   = var.deny_policy_arn
      METRIC_NAMESPACE  = var.metric_namespace
      AGE_METRIC_NAME   = local.age_metric
    }
  }

  depends_on = [aws_cloudwatch_log_group.this, aws_iam_role_policy.this]
}

# Daily teardown.
data "aws_iam_policy_document" "scheduler_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account]
    }
  }
}

resource "aws_iam_role" "scheduler" {
  name               = "${var.name}-schedule"
  assume_role_policy = data.aws_iam_policy_document.scheduler_trust.json
}

resource "aws_iam_role_policy" "scheduler" {
  name = "invoke-sweeper"
  role = aws_iam_role.scheduler.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "lambda:InvokeFunction", Resource = aws_lambda_function.this.arn }]
  })
}

resource "aws_scheduler_schedule" "daily" {
  name                         = "${var.name}-daily"
  schedule_expression          = var.schedule_expression
  schedule_expression_timezone = var.schedule_timezone

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_lambda_function.this.arn
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({ source = "schedule" })
  }
}

# Budget stop path.
resource "aws_lambda_permission" "stop_topic" {
  statement_id  = "AllowStopTopic"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.this.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = var.stop_topic_arn
}

resource "aws_sns_topic_subscription" "stop" {
  topic_arn  = var.stop_topic_arn
  protocol   = "lambda"
  endpoint   = aws_lambda_function.this.arn
  depends_on = [aws_lambda_permission.stop_topic]
}

output "function_name" {
  value = aws_lambda_function.this.function_name
}

output "metric_namespace" {
  value = var.metric_namespace
}

output "age_metric_name" {
  value = local.age_metric
}
