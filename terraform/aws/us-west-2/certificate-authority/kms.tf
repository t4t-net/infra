locals {
  # cert-authority's public ip. th droplet has no public v6, so v4 is all it can reach kms from
  ca_source_ips = ["164.92.97.31/32"]
}

data "aws_iam_policy_document" "ssh-user-ca" {
  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    actions = ["*"]

    resources = [data.aws_kms_key.ssh-user-ca.arn]
  }

  statement {
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["${aws_iam_user.this.arn}"]
    }

    actions = [
      "kms:GetPublicKey",
      "kms:Sign"
    ]

    resources = [data.aws_kms_key.ssh-user-ca.arn]

    condition {
      test     = "IpAddress"
      variable = "aws:SourceIp"
      values   = local.ca_source_ips
    }
  }
}

data "aws_kms_key" "ssh-user-ca" {
  key_id = "a369ada2-91e7-40fa-a40d-97b4613585cd"
}

resource "aws_kms_key_policy" "ssh-user-ca" {
  key_id = data.aws_kms_key.ssh-user-ca.key_id
  policy = data.aws_iam_policy_document.ssh-user-ca.json
}

data "aws_kms_key" "root-ca" {
  key_id = "af471c40-bb92-415c-8f4f-e4048d779350"
}

# resource "aws_kms_key_policy" "root-ca" {
#   key_id = data.aws_kms_key.ssh-user-ca.key_id
#   policy = data.aws_iam_policy_document.ca-kms.json
# }

data "aws_iam_policy_document" "intermediate-ca" {
  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    actions = ["*"]

    resources = [data.aws_kms_key.intermediate-ca.arn]
  }

  statement {
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["${aws_iam_user.this.arn}"]
    }

    actions = [
      "kms:GetPublicKey",
      "kms:Sign"
    ]

    resources = [data.aws_kms_key.intermediate-ca.arn]

    condition {
      test     = "IpAddress"
      variable = "aws:SourceIp"
      values   = local.ca_source_ips
    }
  }
}

data "aws_kms_key" "intermediate-ca" {
  key_id = "e21f49a2-ef9f-4e87-9291-f5796f88727e"
}

resource "aws_kms_key_policy" "intermediate-ca" {
  key_id = data.aws_kms_key.intermediate-ca.key_id
  policy = data.aws_iam_policy_document.intermediate-ca.json
}

data "aws_iam_policy_document" "ssh-host-ca" {
  statement {
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    actions = ["*"]

    resources = [data.aws_kms_key.ssh-host-ca.arn]
  }

  statement {
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["${aws_iam_user.this.arn}"]
    }

    actions = [
      "kms:GetPublicKey",
      "kms:Sign"
    ]

    resources = [data.aws_kms_key.ssh-host-ca.arn]

    condition {
      test     = "IpAddress"
      variable = "aws:SourceIp"
      values   = local.ca_source_ips
    }
  }
}

data "aws_kms_key" "ssh-host-ca" {
  key_id = "f4f61975-422d-4f32-be56-33fe4a478b8e"
}

resource "aws_kms_key_policy" "ssh-host-ca" {
  key_id = data.aws_kms_key.ssh-host-ca.key_id
  policy = data.aws_iam_policy_document.ssh-host-ca.json
}

# --- PQC / post-P-256 transition keys (Phase 1: provisioned alongside legacy P-256 keys) ---
# X.509 root & intermediate move to CNSA 2.0 ML-DSA-87; SSH CAs move to ECDSA P-384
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
}

resource "aws_kms_alias" "root_ca_pqc" {
  name          = "alias/t4t-root-ca-mldsa87"
  target_key_id = aws_kms_key.root_ca_pqc.key_id
}

data "aws_iam_policy_document" "ca_online_signing_key" {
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
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = [aws_iam_user.this.arn]
    }
    actions = [
      "kms:GetPublicKey",
      "kms:Sign",
    ]
    resources = ["*"]

    condition {
      test     = "IpAddress"
      variable = "aws:SourceIp"
      values   = local.ca_source_ips
    }
  }
}

resource "aws_kms_key" "intermediate_ca_pqc" {
  description              = "t4t.net Intermediate CA (ML-DSA-87)"
  key_usage                = "SIGN_VERIFY"
  customer_master_key_spec = "ML_DSA_87"
  deletion_window_in_days  = 30
  policy                   = data.aws_iam_policy_document.ca_online_signing_key.json

  tags = {
    Name = "${var.prefix}-intermediate-ca-mldsa87"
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
  policy                   = data.aws_iam_policy_document.ca_online_signing_key.json

  tags = {
    Name = "${var.prefix}-ssh-host-ca-p384"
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
  policy                   = data.aws_iam_policy_document.ca_online_signing_key.json

  tags = {
    Name = "${var.prefix}-ssh-user-ca-p384"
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

