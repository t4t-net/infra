include "root" {
  path = find_in_parent_folders("root.hcl")
}

terraform {
  source = "."
}

inputs = {
  openbao_address       = "https://secrets.t4t.net"
  root_ca_cert_path     = "${get_repo_root()}/certificates/root-ca.crt"
  root_ca_pqc_cert_path = "${get_repo_root()}/certificates/root-ca-pqc.crt"

  tsidp_discovery_url = "https://tsidp.tail09d5b.ts.net"
  admin_emails        = ["me@ellie.fm"]

  # explicit host list instead of *.sfo.t4t.net so untrusted hosts like iris.sfo.t4t.net
  # cant mint an ACME leaf nd auth 2 th fleet cert role 4 kv/data/shared/*
  fleet_allowed_common_names = [
    "canary.sea.t4t.net",
    "cert-authority.sfo.t4t.net",
    "ghostholding.sea.t4t.net",
    "monitoring.sfo.t4t.net",
    "pawpatch.sea.t4t.net",
    "peer2peer.sea.t4t.net",
    "psychoboost.sea.t4t.net",
    "secrets.sfo.t4t.net",
  ]
}
