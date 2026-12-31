# Host AppRole roles (experimental-skin, iris) are generated from NixOS host configs
# into nix-generated.tf.json by terranix (see nix/lib/openbaoTerranix.nix).

resource "vault_auth_backend" "approle" {
  type = "approle"
  path = "approle"

  lifecycle {
    prevent_destroy = true
  }
}
