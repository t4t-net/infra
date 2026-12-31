locals {
  # secrets' public ip. th droplet has no public v6, so v4 is all it can reach kms from
  openbao_source_ips = ["134.199.237.1/32"]
}

data "aws_iam_policy_document" "this" {
  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    actions = ["*"]

    resources = [aws_kms_key.this.arn]
  }

  statement {
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.this.arn]
    }

    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:DescribeKey",
    ]

    resources = [aws_kms_key.this.arn]

    condition {
      test     = "IpAddress"
      variable = "aws:SourceIp"
      values   = local.openbao_source_ips
    }
  }

  # explicit deny makes the source-ip boundary authoritative: an Allow granted elsewhere
  # (role inline policy or IAM delegation) cannot bypass it, and cannot be loosened by accident
  statement {
    effect = "Deny"

    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.this.arn]
    }

    actions = ["kms:*"]

    resources = [aws_kms_key.this.arn]

    condition {
      test     = "NotIpAddress"
      variable = "aws:SourceIp"
      values   = local.openbao_source_ips
    }
  }
}

resource "aws_kms_key" "this" {
  description             = "OpenBao sealing key"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_key_policy" "this" {
  key_id = aws_kms_key.this.key_id
  policy = data.aws_iam_policy_document.this.json
}

output "kms_key_id" {
  value = aws_kms_key.this.key_id
}

