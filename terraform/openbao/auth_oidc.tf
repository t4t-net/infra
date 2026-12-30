resource "vault_jwt_auth_backend" "oidc" {
  path               = "oidc"
  type               = "oidc"
  oidc_discovery_url = var.tsidp_discovery_url
  oidc_client_id     = var.tsidp_oidc_client_id
  oidc_client_secret = var.tsidp_oidc_client_secret
  default_role       = "admin"

  lifecycle {
    prevent_destroy = true
  }
}

resource "vault_jwt_auth_backend_role" "admin" {
  backend        = vault_jwt_auth_backend.oidc.path
  role_name      = "admin"
  role_type      = "oidc"
  user_claim     = "email"
  oidc_scopes    = ["openid", "profile", "email"]
  token_policies = [vault_policy.admin.name]
  token_ttl      = 28800
  token_max_ttl  = 86400

  allowed_redirect_uris = [
    "http://localhost:8250/oidc/callback",
    "${var.openbao_address}/ui/vault/auth/oidc/oidc/callback",
  ]

  bound_claims = {
    email = join(",", var.admin_emails)
  }
}
