include "root" {
  path = find_in_parent_folders("root.hcl")
}

terraform {
  source = "."
}

inputs = {
  prefix          = "openbao"
  root_ca_pem     = file("${get_terragrunt_dir()}/../../../../certificates/root-ca.crt")
  root_ca_pqc_pem = file("${get_terragrunt_dir()}/../../../../certificates/root-ca-pqc.crt")
}
