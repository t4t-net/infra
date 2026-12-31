locals {
  # cert-authority's public ip. th droplet has no public v6, so v4 is all it can reach kms from
  ca_source_ips = ["164.92.97.31/32"]
}

# X.509 root & intermediate use CNSA 2.0 ML-DSA-87; SSH CAs use ECDSA P-384
# (step-ca 0.31 does not support ML-DSA SSH CAs yet, smallstep/certificates#2878).

data "aws_iam_policy_document" "root-ca-pqc" {
  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
    actions   = ["*"]
    resources = ["*"]
  }

  statement {
    effect = "Deny"
    principals {
      type        = "AWS"
      identifiers = [aws_iam_user.this.arn]
    }
    actions   = ["kms:*"]
    resources = ["*"]

    condition {
      test     = "NotIpAddress"
      variable = "aws:SourceIp"
      values   = local.ca_source_ips
    }
  }
}

resource "aws_kms_key" "root_ca_pqc" {
  description              = "t4t.net Root CA (ML-DSA-87)"
  key_usage                = "SIGN_VERIFY"
  customer_master_key_spec = "ML_DSA_87"
  deletion_window_in_days  = 30
  policy                   = data.aws_iam_policy_document.root-ca-pqc.json

  tags = {
    Name = "${var.prefix}-root-ca-mldsa87"
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "root_ca_pqc" {
  name          = "alias/t4t-root-ca-mldsa87"
  target_key_id = aws_kms_key.root_ca_pqc.key_id
}

data "aws_iam_policy_document" "ca_online_signing_key_mldsa" {
  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
    actions   = ["*"]
    resources = ["*"]
  }

  # explicit deny makes the source-ip boundary authoritative even if another Allow exists
  statement {
    effect = "Deny"
    principals {
      type        = "AWS"
      identifiers = [aws_iam_user.this.arn]
    }
    actions   = ["kms:*"]
    resources = ["*"]

    condition {
      test     = "NotIpAddress"
      variable = "aws:SourceIp"
      values   = local.ca_source_ips
    }
  }

  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = [aws_iam_user.this.arn]
    }
    actions   = ["kms:GetPublicKey"]
    resources = ["*"]

    condition {
      test     = "IpAddress"
      variable = "aws:SourceIp"
      values   = local.ca_source_ips
    }
  }

  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = [aws_iam_user.this.arn]
    }
    actions   = ["kms:Sign"]
    resources = ["*"]

    condition {
      test     = "IpAddress"
      variable = "aws:SourceIp"
      values   = local.ca_source_ips
    }

    condition {
      test     = "StringEquals"
      variable = "kms:SigningAlgorithm"
      values   = ["ML_DSA_SHAKE_256"]
    }
  }
}

data "aws_iam_policy_document" "ca_online_signing_key_p384" {
  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
    actions   = ["*"]
    resources = ["*"]
  }

  statement {
    effect = "Deny"
    principals {
      type        = "AWS"
      identifiers = [aws_iam_user.this.arn]
    }
    actions   = ["kms:*"]
    resources = ["*"]

    condition {
      test     = "NotIpAddress"
      variable = "aws:SourceIp"
      values   = local.ca_source_ips
    }
  }

  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = [aws_iam_user.this.arn]
    }
    actions   = ["kms:GetPublicKey"]
    resources = ["*"]

    condition {
      test     = "IpAddress"
      variable = "aws:SourceIp"
      values   = local.ca_source_ips
    }
  }

  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = [aws_iam_user.this.arn]
    }
    actions   = ["kms:Sign"]
    resources = ["*"]

    condition {
      test     = "IpAddress"
      variable = "aws:SourceIp"
      values   = local.ca_source_ips
    }

    condition {
      test     = "StringEquals"
      variable = "kms:SigningAlgorithm"
      values   = ["ECDSA_SHA_384"]
    }
  }
}

resource "aws_kms_key" "intermediate_ca_pqc" {
  description              = "t4t.net Intermediate CA (ML-DSA-87)"
  key_usage                = "SIGN_VERIFY"
  customer_master_key_spec = "ML_DSA_87"
  deletion_window_in_days  = 30
  policy                   = data.aws_iam_policy_document.ca_online_signing_key_mldsa.json

  tags = {
    Name = "${var.prefix}-intermediate-ca-mldsa87"
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "intermediate_ca_pqc" {
  name          = "alias/t4t-intermediate-ca-mldsa87"
  target_key_id = aws_kms_key.intermediate_ca_pqc.key_id
}

resource "aws_kms_key" "ssh_host_ca_p384" {
  description              = "t4t.net SSH Host CA (ECDSA P-384)"
  key_usage                = "SIGN_VERIFY"
  customer_master_key_spec = "ECC_NIST_P384"
  deletion_window_in_days  = 30
  policy                   = data.aws_iam_policy_document.ca_online_signing_key_p384.json

  tags = {
    Name = "${var.prefix}-ssh-host-ca-p384"
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "ssh_host_ca_p384" {
  name          = "alias/t4t-ssh-host-ca-p384"
  target_key_id = aws_kms_key.ssh_host_ca_p384.key_id
}

resource "aws_kms_key" "ssh_user_ca_p384" {
  description              = "t4t.net SSH User CA (ECDSA P-384)"
  key_usage                = "SIGN_VERIFY"
  customer_master_key_spec = "ECC_NIST_P384"
  deletion_window_in_days  = 30
  policy                   = data.aws_iam_policy_document.ca_online_signing_key_p384.json

  tags = {
    Name = "${var.prefix}-ssh-user-ca-p384"
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "ssh_user_ca_p384" {
  name          = "alias/t4t-ssh-user-ca-p384"
  target_key_id = aws_kms_key.ssh_user_ca_p384.key_id
}

output "root_ca_pqc_key_id" {
  value = aws_kms_key.root_ca_pqc.key_id
}

output "intermediate_ca_pqc_key_id" {
  value = aws_kms_key.intermediate_ca_pqc.key_id
}

output "ssh_host_ca_p384_key_id" {
  value = aws_kms_key.ssh_host_ca_p384.key_id
}

output "ssh_user_ca_p384_key_id" {
  value = aws_kms_key.ssh_user_ca_p384.key_id
}
