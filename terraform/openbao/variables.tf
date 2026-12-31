variable "openbao_address" {
  type        = string
  description = "OpenBao server URL"
  default     = "https://secrets.t4t.net"
}

variable "root_ca_cert_path" {
  type        = string
  description = "Absolute path to the legacy t4t.net root CA certificate PEM"
}

variable "root_ca_pqc_cert_path" {
  type        = string
  description = "Absolute path to the ML-DSA-87 t4t.net root CA certificate PEM"
}

variable "tsidp_discovery_url" {
  type        = string
  description = "tsidp OIDC issuer / discovery URL"
  default     = "https://tsidp.tail09d5b.ts.net"
}

variable "tsidp_oidc_client_id" {
  type        = string
  description = "OIDC client ID registered in tsidp for OpenBao (pass via TF_VAR_tsidp_oidc_client_id)"
}

variable "tsidp_oidc_client_secret" {
  type        = string
  sensitive   = true
  description = "OIDC client secret registered in tsidp for OpenBao (pass via TF_VAR_tsidp_oidc_client_secret)"
}

variable "admin_emails" {
  type        = list(string)
  description = "Email claims permitted to authenticate to the OpenBao OIDC admin role"
  default     = ["me@ellie.fm"]
}

variable "fleet_allowed_common_names" {
  type        = list(string)
  description = "Allowed certificate Common Names for the shared fleet auth/cert role"
  default = [
    "*.sea.t4t.net",
    "*.sfo.t4t.net",
  ]
}

variable "approle_bound_cidrs" {
  type        = map(list(string))
  description = "Tailscale v4/v6 CIDRs bound to AppRole hosts (experimental-skin, iris)"

  validation {
    condition = (
      length(lookup(var.approle_bound_cidrs, "experimental-skin", [])) > 0 &&
      length(lookup(var.approle_bound_cidrs, "iris", [])) > 0
    )
    error_message = "approle_bound_cidrs must provide non-empty CIDR lists for both experimental-skin and iris."
  }
}
