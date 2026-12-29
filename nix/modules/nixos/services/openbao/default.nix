{
  config,
  pkgs,
  lib,
  ...
}:
let
  fqdn = "${config.networking.hostName}.${config.networking.domain}";
  certDir = "/var/lib/acme/${fqdn}";
  rootCA = ../../../../../certificates/root-ca.crt;
in
{
  config = {
    # piggyback on machine-certificate's ACME cert so we don't race on :80
    security.acme.certs.${fqdn} = {
      extraDomainNames = [
        "secrets.t4t.net"
        "secrets-cluster.tail09d5b.ts.net"
      ];
      reloadServices = [
        "openbao.service"
      ];
    };

    services.openbao = {
      enable = true;
      settings = {
        ui = true;
        cluster_addr = "https://secrets-cluster.tail09d5b.ts.net:8201";
        api_addr = "https://secrets.t4t.net";
        listener.default = {
          type = "tcp";
          address = "0.0.0.0:443";
          cluster_address = "0.0.0.0:8201";
          tls_cert_file = "${certDir}/fullchain.pem";
          tls_key_file = "${certDir}/key.pem";
          tls_client_ca_file = "${rootCA}";
        };

        seal.awskms = {
          region = "us-west-2";
          kms_key_id = "029a91af-8083-4680-a76f-28735b60221a";
        };

        storage.raft = {
          path = "/var/lib/openbao";
          node_id = "${config.networking.hostName}";
        };
      };
    };

    systemd.services.openbao = {
      after = [ "acme-${fqdn}.service" ];
      wants = [ "acme-${fqdn}.service" ];
      serviceConfig = {
        # purely local on th droplet (AWS KMS creds 4 auto-unseal), never committed 2 git
        EnvironmentFile = "/etc/openbao/environment";
        AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
        CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
        # static user so openbao can join th acme group nd read th machine cert
        DynamicUser = lib.mkForce false;
      };
    };

    users.users."openbao" = {
      home = "/var/lib/openbao";
      group = "openbao";
      extraGroups = [ "acme" ];
      isSystemUser = true;
    };

    users.groups."openbao" = { };

    rv32ima.machine.tailscale.services.secrets = {
      targetUnit = "openbao.service";
      listenTypes = [
        {
          type = "http";
          port = 80;
          targetPort = 80;
        }
        {
          type = "tcp";
          port = 443;
          targetPort = 443;
        }
      ];
    };

    rv32ima.machine.tailscale.services.secrets-cluster = {
      targetUnit = "openbao.service";
      listenTypes = [
        {
          type = "http";
          port = 80;
          targetPort = 80;
        }
        {
          type = "tcp";
          port = 8201;
          targetPort = 8201;
        }
      ];
    };

    # 443 nd 8201 stay tailscale-only (tailscale0 is already trusted in tailscale.nix);
    # port 80 is opened by machine-certificate.nix for ACME HTTP-01
  };
}
