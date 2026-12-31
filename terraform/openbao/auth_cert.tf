# The fleet cert role (with allowed_common_names from NixOS host configs) is generated
# into nix-generated.tf.json by terranix (see nix/lib/openbaoTerranix.nix).

resource "vault_auth_backend" "cert" {
  type = "cert"
  path = "cert"

  lifecycle {
    prevent_destroy = true
  }
}

resource "vault_cert_auth_backend_role" "secrets" {
  backend          = vault_auth_backend.cert.path
  name             = "secrets"
  display_name     = "secrets"
  certificate      = file(var.root_ca_cert_path)
  allowed_dns_sans = ["secrets.tail09d5b.ts.net"]
  token_policies   = [vault_policy.secrets.name]
  token_ttl        = 900
  token_max_ttl    = 3600
}
