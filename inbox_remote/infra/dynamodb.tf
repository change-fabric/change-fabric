# One table. pk is inbox#ROLE, doc#NAME or nonce#KEY; sk is a 20-digit
# nanosecond time plus 8 hex, so sk order is time order and a message's sk is
# its cursor. The team inbox adds key#PARTY, file#ID, grant#ID,
# usage#DIRECTION and transfer. ttl expires messages after 7 days, replaced
# doc versions after 90, and replay-cache entries after 5 minutes. The latest
# doc version and every public key have no ttl. No point in time recovery: the inbox is a transport, not a record.
resource "aws_dynamodb_table" "inbox" {
  name         = local.name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"
  range_key    = "sk"

  attribute {
    name = "pk"
    type = "S"
  }
  attribute {
    name = "sk"
    type = "S"
  }

  ttl {
    attribute_name = "ttl"
    enabled        = true
  }

  server_side_encryption {
    enabled = true
  }

  point_in_time_recovery {
    enabled = false
  }
}
