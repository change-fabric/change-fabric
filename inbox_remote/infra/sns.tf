# The owner's email about large transfers. AWS sends the address a link to
# confirm, and nothing arrives until it is clicked. A message names a party, a
# size and an id. It never holds a file name or message text.
resource "aws_sns_topic" "owner" {
  count = var.owner_email == "" ? 0 : 1
  name  = "${local.name}-owner"
}

resource "aws_sns_topic_subscription" "owner_email" {
  count     = var.owner_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.owner[0].arn
  protocol  = "email"
  endpoint  = var.owner_email
}
