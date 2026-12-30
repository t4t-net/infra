include "root" {
  path = find_in_parent_folders("root.hcl")
}

terraform {
  source = "."
}

inputs = {
  openbao_address   = "https://secrets.t4t.net"
  root_ca_cert_path = "${get_repo_root()}/certificates/root-ca.crt"

  tsidp_discovery_url = "https://tsidp.tail09d5b.ts.net"
  admin_emails        = ["me@ellie.fm"]

  fleet_allowed_common_names = [
    "*.sea.t4t.net",
    "*.sfo.t4t.net",
  ]
}
