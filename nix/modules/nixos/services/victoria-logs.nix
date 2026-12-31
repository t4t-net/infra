{
  config,
  lib,
  pkgs,
  ...
}:
{
  options.rv32ima.services.victoriaLogs.enable = lib.mkEnableOption "VictoriaLogs SIEM log storage and ingest proxy";

  config = lib.mkIf config.rv32ima.services.victoriaLogs.enable {
    services.victorialogs = {
      enable = true;
      listenAddress = "127.0.0.1:9428";
      extraOptions = [
        "-retentionPeriod=30d"
        "-retention.maxDiskSpaceUsageBytes=10GiB"
      ];
    };

    # authenticated TLS 1.3 write-only ingest gate exposed over tailscale0
    # (:9427 stays firewalled off public eth0). Unit keeps the historic
    # vmauth-vlogs-ingest name so the heartbeat watchdog monitors it unchanged.
    systemd-nix.units."vmauth-vlogs-ingest.service" = {
      Unit = {
        Description = "VictoriaLogs authenticated write-only ingest proxy";
        After = [
          "victorialogs.service"
          "tailscaled.service"
          "certd.service"
        ];
        Wants = [
          "victorialogs.service"
          "tailscaled.service"
          "certd.service"
        ];
      };
      Service = {
        ExecStart = "${lib.getExe pkgs.rv32ima.vlogs-ingest-proxy} -listen=:9427 -upstream=http://127.0.0.1:9428 -cert=${config.rv32ima.machine.certificate.stateDir}/fullchain.pem -key=${config.rv32ima.machine.certificate.stateDir}/key.pem -tailscale-sock=/run/tailscale/tailscaled.sock";
        DynamicUser = true;
        SupplementaryGroups = [ config.rv32ima.machine.certificate.group ];
        ReadOnlyPaths = [
          config.rv32ima.machine.certificate.stateDir
          "/run/tailscale"
        ];
        Restart = "always";
        RestartSec = "2s";
        NoNewPrivileges = true;
        CapabilityBoundingSet = [ ];
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        RestrictNamespaces = true;
        LockPersonality = true;
      };
      Install.WantedBy = [ "multi-user.target" ];
    };

    # monitoring ships its own journald straight over loopback, stamped with its
    # verified_host so its local logs match the same alerting queries as the fleet
    rv32ima.machine.logShipper.url = "http://127.0.0.1:9428/insert/journald?extra_fields=verified_host=monitoring";
  };
}
