# OpenBao Terraform Configuration

Declarative configuration for OpenBao mounts, ACL policies, and auth backends (`cert`, `approle`, `oidc`) using the `hashicorp/vault` provider.

## Auth & Variables

Authenticate via OIDC (no root token needed) and supply the tsidp OIDC client credentials via environment variables:

```bash
bao login -method=oidc
export VAULT_TOKEN="$(bao print token)"
export TF_VAR_tsidp_oidc_client_id="<client-id>"
export TF_VAR_tsidp_oidc_client_secret="<client-secret>"
export TF_VAR_approle_bound_cidrs="$(tailscale status --json | python3 -c '
import ipaddress, json, sys
peers = {p["HostName"]: p["TailscaleIPs"] for p in json.load(sys.stdin)["Peer"].values()}
print(json.dumps({
    h: [f"{ip}/{32 if ipaddress.ip_address(ip).version == 4 else 128}" for ip in peers[h]]
    for h in ("experimental-skin", "iris")
}))
')"
```

You can also hardcode `approle_bound_cidrs` in `terragrunt.hcl` once confirmed.

## One-time Import (Existing OpenBao Instance)

Run these once from `terraform/openbao/` so Terraform adopts existing mounts, policies, and roles without recreating them (preserving `kv/` data, `auth/cert`'s accessor, and existing AppRole `role_id`s):

```bash
terragrunt import vault_mount.kv kv
terragrunt import vault_auth_backend.cert cert
terragrunt import vault_auth_backend.approle approle
terragrunt import vault_jwt_auth_backend.oidc oidc

terragrunt import vault_policy.admin admin
terragrunt import vault_policy.fleet_host fleet-host
terragrunt import vault_policy.secrets secrets
terragrunt import vault_policy.experimental_skin experimental-skin
terragrunt import vault_policy.iris iris

terragrunt import vault_cert_auth_backend_role.fleet auth/cert/certs/fleet
terragrunt import vault_cert_auth_backend_role.secrets auth/cert/certs/secrets

terragrunt import vault_approle_auth_backend_role.experimental_skin auth/approle/role/experimental-skin
terragrunt import vault_approle_auth_backend_role.iris auth/approle/role/iris

terragrunt import vault_jwt_auth_backend_role.admin auth/oidc/role/admin

terragrunt plan
```
