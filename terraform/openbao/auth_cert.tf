resource "vault_auth_backend" "cert" {
  type = "cert"
  path = "cert"

  lifecycle {
    prevent_destroy = true
  }
}

locals {
  # Dual-trust PEM bundle (legacy P-256 + ML-DSA-87 root CA) for zero-downtime CA rotation.
  # OpenBao auth/cert parsePEM loads every CERTIFICATE block in the bundle into the role's CertPool.
  root_ca_bundle = "${trimspace(file(var.root_ca_cert_path))}\n${trimspace(file(var.root_ca_pqc_cert_path))}\n"
}

resource "vault_cert_auth_backend_role" "fleet" {
  backend              = vault_auth_backend.cert.path
  name                 = "fleet"
  display_name         = "fleet"
  certificate          = local.root_ca_bundle
  allowed_common_names = var.fleet_allowed_common_names
  token_policies       = [vault_policy.fleet_host.name]
  token_ttl            = 3600
  token_max_ttl        = 86400
}

resource "vault_cert_auth_backend_role" "secrets" {
  backend          = vault_auth_backend.cert.path
  name             = "secrets"
  display_name     = "secrets"
  certificate      = local.root_ca_bundle
  allowed_dns_sans = ["secrets.tail09d5b.ts.net"]
  token_policies   = [vault_policy.secrets.name]
  token_ttl        = 900
  token_max_ttl    = 3600
}
