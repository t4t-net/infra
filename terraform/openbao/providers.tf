terraform {
  required_providers {
    vault = {
      source  = "hashicorp/vault"
      version = "~> 5.0"
    }
  }
}

provider "vault" {
  address          = var.openbao_address
  ca_cert_file     = var.root_ca_cert_path
  skip_child_token = true
}
