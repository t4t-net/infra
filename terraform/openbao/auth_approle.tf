resource "vault_auth_backend" "approle" {
  type = "approle"
  path = "approle"

  lifecycle {
    prevent_destroy = true
  }
}

resource "vault_approle_auth_backend_role" "experimental_skin" {
  backend               = vault_auth_backend.approle.path
  role_name             = "experimental-skin"
  token_policies        = [vault_policy.experimental_skin.name]
  token_ttl             = 3600
  token_max_ttl         = 86400
  secret_id_bound_cidrs = lookup(var.approle_bound_cidrs, "experimental-skin", null)
  token_bound_cidrs     = lookup(var.approle_bound_cidrs, "experimental-skin", null)

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [role_id]
  }
}

resource "vault_approle_auth_backend_role" "iris" {
  backend               = vault_auth_backend.approle.path
  role_name             = "iris"
  token_policies        = [vault_policy.iris.name]
  token_ttl             = 3600
  token_max_ttl         = 86400
  secret_id_bound_cidrs = lookup(var.approle_bound_cidrs, "iris", null)
  token_bound_cidrs     = lookup(var.approle_bound_cidrs, "iris", null)

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [role_id]
  }
}
