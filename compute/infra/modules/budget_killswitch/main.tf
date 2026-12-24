data "aws_caller_identity" "current" {}

locals {
  # The launch actions every runner channel uses. The deny policy blocks them
  # all; the invoker role is the only identity allowed to call them.
  launch_actions = ["codebuild:StartBuild", "autoscaling:SetDesiredCapacity", "ecs:RunTask"]
  first_month    = sort(keys(var.planned_limits_usd))[0]
}

# alerts: mail only. stop: mail, and the sweeper subscribes to it.
resource "aws_sns_topic" "alerts" {
  name = "${var.name_prefix}-alerts"
}

resource "aws_sns_topic" "stop" {
  name = "${var.name_prefix}-stop"
}

data "aws_iam_policy_document" "budgets_publish" {
  for_each = { alerts = aws_sns_topic.alerts.arn, stop = aws_sns_topic.stop.arn }

  statement {
    actions   = ["SNS:Publish"]
    resources = [each.value]
    principals {
      type        = "Service"
      identifiers = ["budgets.amazonaws.com", "cloudwatch.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.budgets_publish["alerts"].json
}

resource "aws_sns_topic_policy" "stop" {
  arn    = aws_sns_topic.stop.arn
  policy = data.aws_iam_policy_document.budgets_publish["stop"].json
}

resource "aws_sns_topic_subscription" "alerts_mail" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_sns_topic_subscription" "stop_mail" {
  topic_arn = aws_sns_topic.stop.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# The only identity that may launch compute, and only on resources carrying
# the project tag. The kill switch attaches the deny policy to it.
data "aws_iam_policy_document" "invoker_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }
}

resource "aws_iam_role" "invoker" {
  name               = "${var.name_prefix}-invoker"
  assume_role_policy = data.aws_iam_policy_document.invoker_trust.json
}

data "aws_iam_policy_document" "invoker" {
  statement {
    actions   = local.launch_actions
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Project"
      values   = [var.project_tag]
    }
  }
}

resource "aws_iam_role_policy" "invoker" {
  name   = "launch-tagged-compute"
  role   = aws_iam_role.invoker.id
  policy = data.aws_iam_policy_document.invoker.json
}

data "aws_iam_policy_document" "deny" {
  statement {
    sid       = "KillSwitch"
    effect    = "Deny"
    actions   = local.launch_actions
    resources = ["*"]
  }
}

resource "aws_iam_policy" "deny" {
  name        = "${var.name_prefix}-deny"
  description = "Kill switch: denies every compute launch. Attached by the budget action or the sweeper; detach to resume."
  policy      = data.aws_iam_policy_document.deny.json
}

# Budgets assumes this role to attach the deny policy, and may attach nothing else.
data "aws_iam_policy_document" "budget_action_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["budgets.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "budget_action" {
  name               = "${var.name_prefix}-budget-action"
  assume_role_policy = data.aws_iam_policy_document.budget_action_trust.json
}

data "aws_iam_policy_document" "budget_action" {
  statement {
    actions   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
    resources = [aws_iam_role.invoker.arn]
    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values   = [aws_iam_policy.deny.arn]
    }
  }
}

resource "aws_iam_role_policy" "budget_action" {
  name   = "attach-deny-only"
  role   = aws_iam_role.budget_action.id
  policy = data.aws_iam_policy_document.budget_action.json
}

# The hard cap, filtered to the project tag, with one planned limit per month.
resource "aws_budgets_budget" "cap" {
  name              = "${var.name_prefix}-monthly"
  budget_type       = "COST"
  time_unit         = "MONTHLY"
  time_period_start = "${local.first_month}_00:00"

  dynamic "planned_limit" {
    for_each = var.planned_limits_usd
    content {
      start_time = "${planned_limit.key}_00:00"
      amount     = tostring(planned_limit.value)
      unit       = "USD"
    }
  }

  cost_filter {
    name   = "TagKeyValue"
    values = ["user:Project$${var.project_tag}"]
  }

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = var.target_usd
    threshold_type            = "ABSOLUTE_VALUE"
    notification_type         = "ACTUAL"
    subscriber_sns_topic_arns = [aws_sns_topic.alerts.arn]
  }

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 100
    threshold_type            = "PERCENTAGE"
    notification_type         = "ACTUAL"
    subscriber_sns_topic_arns = [aws_sns_topic.stop.arn]
  }
}

resource "aws_budgets_budget_action" "cap" {
  budget_name        = aws_budgets_budget.cap.name
  action_type        = "APPLY_IAM_POLICY"
  approval_model     = "AUTOMATIC"
  notification_type  = "ACTUAL"
  execution_role_arn = aws_iam_role.budget_action.arn

  action_threshold {
    action_threshold_type  = "PERCENTAGE"
    action_threshold_value = 100
  }

  definition {
    iam_action_definition {
      policy_arn = aws_iam_policy.deny.arn
      roles      = [aws_iam_role.invoker.name]
    }
  }

  subscriber {
    address           = aws_sns_topic.stop.arn
    subscription_type = "SNS"
  }
}

# The operating stop. Account-wide, so untagged spend counts too.
resource "aws_budgets_budget" "operating_daily" {
  name         = "${var.name_prefix}-operating-daily"
  budget_type  = "COST"
  time_unit    = "DAILY"
  limit_amount = tostring(var.operating_daily_usd)
  limit_unit   = "USD"

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 100
    threshold_type            = "PERCENTAGE"
    notification_type         = "ACTUAL"
    subscriber_sns_topic_arns = [aws_sns_topic.stop.arn]
  }
}

resource "aws_budgets_budget" "operating_monthly" {
  name         = "${var.name_prefix}-operating-monthly"
  budget_type  = "COST"
  time_unit    = "MONTHLY"
  limit_amount = tostring(var.operating_monthly_usd)
  limit_unit   = "USD"

  notification {
    comparison_operator       = "GREATER_THAN"
    threshold                 = 100
    threshold_type            = "PERCENTAGE"
    notification_type         = "ACTUAL"
    subscriber_sns_topic_arns = [aws_sns_topic.stop.arn]
  }
}
