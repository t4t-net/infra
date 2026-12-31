resource "aws_rolesanywhere_trust_anchor" "t4t_net" {
  name    = "${var.prefix}-t4t-net-root-ca"
  enabled = true

  source {
    source_type = "CERTIFICATE_BUNDLE"
    source_data {
      x509_certificate_data = var.root_ca_pem
    }
  }
}

resource "aws_rolesanywhere_trust_anchor" "t4t_net_pqc" {
  name    = "${var.prefix}-t4t-net-root-ca-mldsa87"
  enabled = true

  source {
    source_type = "CERTIFICATE_BUNDLE"
    source_data {
      x509_certificate_data = var.root_ca_pqc_pem
    }
  }
}

data "aws_iam_policy_document" "rolesanywhere_assume" {
  statement {
    effect = "Allow"
    actions = [
      "sts:AssumeRole",
      "sts:TagSession",
      "sts:SetSourceIdentity",
    ]

    principals {
      type        = "Service"
      identifiers = ["rolesanywhere.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values = [
        aws_rolesanywhere_trust_anchor.t4t_net.arn,
        aws_rolesanywhere_trust_anchor.t4t_net_pqc.arn,
      ]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:PrincipalTag/x509Subject/CN"
      values   = ["secrets.sfo.t4t.net"]
    }
  }
}

resource "aws_iam_role" "this" {
  name               = "${var.prefix}-instance"
  path               = "/system/"
  assume_role_policy = data.aws_iam_policy_document.rolesanywhere_assume.json

  tags = {
    Name = "${var.prefix}-instance"
  }
}

data "aws_iam_policy_document" "role_kms" {
  statement {
    effect = "Allow"
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:DescribeKey",
    ]
    resources = [aws_kms_key.this.arn]
  }
}

resource "aws_iam_role_policy" "kms" {
  name   = "${var.prefix}-kms-unseal"
  role   = aws_iam_role.this.id
  policy = data.aws_iam_policy_document.role_kms.json
}

resource "aws_rolesanywhere_profile" "this" {
  name             = "${var.prefix}-instance"
  enabled          = true
  role_arns        = [aws_iam_role.this.arn]
  duration_seconds = 3600
}

output "rolesanywhere_trust_anchor_arn" {
  value = aws_rolesanywhere_trust_anchor.t4t_net.arn
}

output "rolesanywhere_trust_anchor_pqc_arn" {
  value = aws_rolesanywhere_trust_anchor.t4t_net_pqc.arn
}

output "rolesanywhere_profile_arn" {
  value = aws_rolesanywhere_profile.this.arn
}

output "rolesanywhere_role_arn" {
  value = aws_iam_role.this.arn
}
