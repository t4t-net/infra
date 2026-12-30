{
  config,
  pkgs,
  lib,
  ...
}:
let
  certCfg = config.rv32ima.machine.certificate;
  rootCA = ../../../../../certificates/root-ca.crt;
in
{
  options.rv32ima.services.openbao.enable = lib.mkEnableOption "OpenBao secrets server";

  config = lib.mkIf config.rv32ima.services.openbao.enable {
    # piggyback on certd's machine cert so we don't race on :80
    rv32ima.machine.certificate = {
      extraDomainNames = [
        "secrets.t4t.net"
      ];
      reloadUnits = [
        "openbao.service"
      ];
    };

    services.openbao = {
      enable = true;
      plugins = [ pkgs.openbaoPlugins.kms-aws ];
      settings = {
        ui = true;
        cluster_addr = "https://secrets.tail09d5b.ts.net:8201";
        api_addr = "https://secrets.t4t.net";
        listener.default = {
          type = "tcp";
          address = "0.0.0.0:443";
          cluster_address = "0.0.0.0:8201";
          tls_cert_file = certCfg.certFile;
          tls_key_file = certCfg.keyFile;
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

        audit = [
          {
            file.stdout = {
              description = "Write structured audit logs to stdout (journald)";
              options = {
                file_path = "stdout";
              };
            };
          }
        ];
      };
    };

    systemd.services.openbao = {
      wantedBy = lib.mkForce [ certCfg.readyTarget ];
      after = [
        "certd.service"
        certCfg.readyTarget
      ];
      wants = [ "certd.service" ];
      unitConfig.ConditionPathExists = [
        certCfg.certFile
        certCfg.keyFile
      ];
      serviceConfig = {
        # purely local on th droplet (AWS KMS creds 4 auto-unseal), never committed 2 git
        EnvironmentFile = "/etc/openbao/environment";
        # PrivateUsers=true in upstream breaks CAP_NET_BIND_SERVICE on host netns :443
        PrivateUsers = lib.mkForce false;
        AmbientCapabilities = lib.mkForce [
          "CAP_IPC_LOCK"
          "CAP_NET_BIND_SERVICE"
        ];
        CapabilityBoundingSet = lib.mkForce [
          "CAP_IPC_LOCK"
          "CAP_NET_BIND_SERVICE"
        ];
        # static user so openbao can join th certd group nd read th machine cert
        DynamicUser = lib.mkForce false;
      };
    };

    users.users."openbao" = {
      home = "/var/lib/openbao";
      group = "openbao";
      extraGroups = [ certCfg.group ];
      isSystemUser = true;
    };

    users.groups."openbao" = { };

    # 443 nd 8201 stay tailscale-only (tailscale0 is already trusted in tailscale.nix);
    # port 80 is opened by machine-certificate.nix for ACME HTTP-01
  };
}
