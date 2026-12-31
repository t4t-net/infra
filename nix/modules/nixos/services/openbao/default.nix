{
  config,
  pkgs,
  lib,
  ...
}:
let
  certCfg = config.rv32ima.machine.certificate;
  rootCA = ../../../../../certificates/root-ca-pqc.crt;
  intermediateCA = ../../../../../certificates/intermediate-ca-pqc.crt;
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
        "openbao-aws-signing-helper.service"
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
          cluster_address = "127.0.0.1:8201";
          tls_cert_file = certCfg.certFile;
          tls_key_file = certCfg.keyFile;
          tls_client_ca_file = "${rootCA}";
          tls_min_version = "tls13";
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

    # local IMDSv2-compatible credential server backed by certd's machine X.509 cert via
    # AWS IAM Roles Anywhere, so openbao auto-unseals w/o static AWS keys on disk
    systemd-nix.units."openbao-aws-signing-helper.service" = {
      Unit = {
        Description = "AWS IAM Roles Anywhere credential server for OpenBao KMS auto-unseal";
        After = [
          "network-online.target"
          "certd.service"
          certCfg.readyTarget
        ];
        Wants = [
          "network-online.target"
          "certd.service"
        ];
        ConditionPathExists = [
          certCfg.certFile
          certCfg.keyFile
        ];
      };
      Service = {
        ExecStart = lib.concatStringsSep " " [
          "${lib.getExe pkgs.aws-signing-helper} serve"
          "--certificate ${certCfg.certDir}/cert.pem"
          "--intermediates ${intermediateCA}"
          "--private-key ${certCfg.keyFile}"
          "--trust-anchor-arn arn:aws:rolesanywhere:us-west-2:950051656333:trust-anchor/29966e5b-2b90-4549-bf72-60b2a126252b"
          "--profile-arn arn:aws:rolesanywhere:us-west-2:950051656333:profile/f204394b-11b7-4b48-a584-73c11a7cfc17"
          "--role-arn arn:aws:iam::950051656333:role/system/openbao-instance"
          "--port 9911"
          "--hop-limit 1"
        ];
        User = "openbao";
        Group = "openbao";
        Restart = "always";
        RestartSec = "5s";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = [ ];
        LockPersonality = true;
        SystemCallArchitectures = "native";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ];
      };
      Install.WantedBy = [ certCfg.readyTarget ];
    };

    systemd.services.openbao = {
      wantedBy = lib.mkForce [ certCfg.readyTarget ];
      after = [
        "certd.service"
        certCfg.readyTarget
        "openbao-aws-signing-helper.service"
      ];
      wants = [ "certd.service" ];
      requires = [ "openbao-aws-signing-helper.service" ];
      environment = {
        AWS_EC2_METADATA_SERVICE_ENDPOINT = "http://127.0.0.1:9911";
      };
      unitConfig.ConditionPathExists = [
        certCfg.certFile
        certCfg.keyFile
      ];
      serviceConfig = {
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

    # Only openbao itself (plus root for maintenance) may connect 2 th local AWS Roles Anywhere
    # signing helper on 127.0.0.1:9911; any other local user/service must be dropped.
    networking.firewall.extraCommands = ''
      iptables -D OUTPUT -o lo -p tcp --dport 9911 -j DROP 2>/dev/null || true
      iptables -D OUTPUT -o lo -p tcp --dport 9911 -m owner --uid-owner root -j ACCEPT 2>/dev/null || true
      iptables -D OUTPUT -o lo -p tcp --dport 9911 -m owner --uid-owner openbao -j ACCEPT 2>/dev/null || true
      iptables -I OUTPUT 1 -o lo -p tcp --dport 9911 -m owner --uid-owner openbao -j ACCEPT
      iptables -I OUTPUT 2 -o lo -p tcp --dport 9911 -m owner --uid-owner root -j ACCEPT
      iptables -I OUTPUT 3 -o lo -p tcp --dport 9911 -j DROP
    '';
    networking.firewall.extraStopCommands = ''
      iptables -D OUTPUT -o lo -p tcp --dport 9911 -j DROP 2>/dev/null || true
      iptables -D OUTPUT -o lo -p tcp --dport 9911 -m owner --uid-owner root -j ACCEPT 2>/dev/null || true
      iptables -D OUTPUT -o lo -p tcp --dport 9911 -m owner --uid-owner openbao -j ACCEPT 2>/dev/null || true
    '';

    # 443 nd 8201 stay tailscale-only (tailscale0 is already trusted in tailscale.nix);
    # port 80 is opened by machine-certificate.nix for ACME HTTP-01
  };
}
