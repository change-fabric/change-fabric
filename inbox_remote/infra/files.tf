# The bucket for shared files. The clients encrypt every part before it is
# sent, so it holds only ciphertext under random ids. It always exists: tying
# it to files_enabled would delete it when files are switched off.
data "aws_caller_identity" "current" {}

# S3 bucket names stop at 63 characters, which leaves 38 for the prefix. The
# few longer prefixes get their first 29 characters and 8 of their hash, so
# two long prefixes still differ.
locals {
  files_prefix = length(var.prefix) <= 38 ? var.prefix : "${substr(var.prefix, 0, 29)}-${substr(sha256(var.prefix), 0, 8)}"
}

resource "aws_s3_bucket" "files" {
  bucket = "${local.files_prefix}-inbox-files-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_public_access_block" "files" {
  bucket                  = aws_s3_bucket.files.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "files" {
  bucket = aws_s3_bucket.files.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "files" {
  bucket = aws_s3_bucket.files.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

data "aws_iam_policy_document" "files_tls_only" {
  statement {
    sid       = "TlsOnly"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.files.arn, "${aws_s3_bucket.files.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "files" {
  bucket     = aws_s3_bucket.files.id
  policy     = data.aws_iam_policy_document.files_tls_only.json
  depends_on = [aws_s3_bucket_public_access_block.files]
}

# S3 dates a multipart object from the start of its upload, not the end. So
# each prefix keeps an object for the longest upload it allows plus the 7 days
# a finished file can be read: s/ is under 10 GB (1 day to upload), l/ is
# 10 GB or more (7 days). The server refuses a file after its 7 days whatever
# S3 has deleted by then. scripts/inbox_remote/files.rb holds the same windows.
resource "aws_s3_bucket_lifecycle_configuration" "files" {
  bucket = aws_s3_bucket.files.id

  rule {
    id     = "small"
    status = "Enabled"
    filter {
      prefix = "s/"
    }
    expiration {
      days = 8
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 2
    }
  }

  rule {
    id     = "large"
    status = "Enabled"
    filter {
      prefix = "l/"
    }
    expiration {
      days = 14
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 8
    }
  }
}
