resource "vault_mount" "kv" {
  path        = "kv"
  type        = "kv"
  description = "Fleet KV v2 secrets store (shared/* and <fqdn>/*)"
  options = {
    version = "2"
  }

  lifecycle {
    prevent_destroy = true
  }
}
