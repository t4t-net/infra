include "root" {
  path = find_in_parent_folders("root.hcl")
}

terraform {
  source = "."

  before_hook "terranix" {
    commands = ["init", "plan", "apply", "validate", "refresh", "output"]
    execute = [
      "bash",
      "-euo",
      "pipefail",
      "-c",
      "out=$(nix build --no-link --print-out-paths '${get_repo_root()}/nix#openbao-terranix') && install -m 0644 \"$out\" nix-generated.tf.json",
    ]
  }
}

inputs = {
  openbao_address   = "https://secrets.t4t.net"
  root_ca_cert_path = "${get_repo_root()}/certificates/root-ca-pqc.crt"

  tsidp_discovery_url = "https://tsidp.tail09d5b.ts.net"
  admin_emails        = ["me@ellie.fm"]
}
