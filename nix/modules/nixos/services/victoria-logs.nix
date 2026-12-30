{
  config,
  lib,
  pkgs,
  ...
}:
let
  vmauthIngestConfig = (pkgs.formats.yaml { }).generate "vmauth-vlogs-ingest.yml" {
    # write-only ingest gate: hosts pushing logs can never query or read other hosts' logs
    unauthorized_user.url_map = [
      {
        src_paths = [
          "/health"
          "/insert/journald"
          "/insert/journald/upload"
          "/insert/jsonline"
        ];
        url_prefix = "http://127.0.0.1:9428";
      }
    ];
  };
in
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

    # write-only vmauth gate exposed over tailscale0 (:9427 stays firewalled off public eth0)
    systemd-nix.units."vmauth-vlogs-ingest.service" = {
      Unit = {
        Description = "VictoriaLogs write-only ingest proxy (vmauth)";
        After = [ "victorialogs.service" ];
        Wants = [ "victorialogs.service" ];
      };
      Service = {
        ExecStart = "${pkgs.victoriametrics}/bin/vmauth -httpListenAddr=:9427 -httpInternalListenAddr=127.0.0.1:9426 -auth.config=${vmauthIngestConfig}";
        DynamicUser = true;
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
        ];
        RestrictNamespaces = true;
        LockPersonality = true;
      };
      Install.WantedBy = [ "multi-user.target" ];
    };

    # monitoring ships its own journald straight over loopback
    rv32ima.machine.logShipper.url = "http://127.0.0.1:9428/insert/journald";
  };
}
