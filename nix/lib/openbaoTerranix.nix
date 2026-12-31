{ lib, nixosConfigurations }:
let
  excluded = [
    "digitalocean-base"
    "nixos-netboot"
    "nixos-iso"
    "ca-node"
  ];

  hostEntries = lib.mapAttrsToList (
    _: cfg:
    let
      secrets = cfg.config.rv32ima.secrets;
      hostName = cfg.config.networking.hostName;
    in
    {
      inherit (secrets) authMethod certRole allowSharedSecrets;
      inherit hostName;
      fqdn = "${hostName}.${cfg.config.networking.domain}";
      tfName = lib.replaceStrings [ "-" ] [ "_" ] hostName;
    }
  ) (
    lib.filterAttrs (
      name: cfg:
      !(lib.hasSuffix "-installer" name)
      && !(builtins.elem name excluded)
      && (cfg.config.rv32ima.secrets.enable or false)
    ) nixosConfigurations
  );

  certFleetFqdns = lib.sort builtins.lessThan (
    lib.unique (
      map (h: h.fqdn) (
        builtins.filter (h: h.authMethod == "cert" && h.certRole == "fleet") hostEntries
      )
    )
  );

  approleHosts = builtins.filter (h: h.authMethod == "approle") hostEntries;

  mkApprolePolicy = h:
    ''
      path "kv/data/${h.fqdn}/*" {
        capabilities = ["read"]
      }
    ''
    + lib.optionalString h.allowSharedSecrets ''
      path "kv/data/shared/*" {
        capabilities = ["read"]
      }
    '';

  approlePolicies = builtins.listToAttrs (
    map (h: lib.nameValuePair h.tfName {
      name = h.hostName;
      policy = mkApprolePolicy h;
    }) approleHosts
  );

  approleRoles = builtins.listToAttrs (
    map (h: lib.nameValuePair h.tfName {
      backend = "\${vault_auth_backend.approle.path}";
      role_name = h.hostName;
      token_policies = [ "\${vault_policy.${h.tfName}.name}" ];
      token_ttl = 3600;
      token_max_ttl = 86400;
      secret_id_bound_cidrs = "\${lookup(var.approle_bound_cidrs, \"${h.hostName}\", null)}";
      token_bound_cidrs = "\${lookup(var.approle_bound_cidrs, \"${h.hostName}\", null)}";
      lifecycle = {
        prevent_destroy = true;
        ignore_changes = [ "role_id" ];
      };
    }) approleHosts
  );
in
{
  resource = {
    vault_cert_auth_backend_role.fleet = {
      backend = "\${vault_auth_backend.cert.path}";
      name = "fleet";
      display_name = "fleet";
      certificate = "\${file(var.root_ca_cert_path)}";
      allowed_common_names = certFleetFqdns;
      token_policies = [ "\${vault_policy.fleet_host.name}" ];
      token_ttl = 3600;
      token_max_ttl = 86400;
    };

    vault_policy = approlePolicies;
    vault_approle_auth_backend_role = approleRoles;
  };
}
