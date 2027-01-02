{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
# archives nocturne's 50hz raw piezo + 6-zone cap + ambient + tap stream from eight-pod over
# tailscale into daily-rotated .jsonl.gz files. uses a static nocturne-recorder:nocturne user
# (not DynamicUser, whose idmapped mount writes 65534:65534 on disk nd breaks group-shared
# BindReadOnlyPaths into nocturne-brain) w /var/lib/nocturne-recorder persisted by impermanence :3
{
  options.rv32ima.services.nocturneRecorder.enable = lib.mkEnableOption "Nocturne Pod 4 telemetry recorder";

  config = lib.mkIf config.rv32ima.services.nocturneRecorder.enable {
    users.users.nocturne-recorder = {
      isSystemUser = true;
      group = "nocturne";
    };
    users.groups.nocturne = { };

    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/nocturne-recorder;
        mode = "0750";
        owner = "nocturne-recorder";
        group = "nocturne";
      }
    ];

    systemd-nix.units."nocturne-recorder.service" = {
      Unit = {
        Description = "nocturne pod 4 raw telemetry archiver";
        After = [
          "network-online.target"
          "tailscaled.service"
        ];
        Wants = [ "network-online.target" ];
      };
      Service = {
        ExecStart = "${lib.getExe pkgs.python3} ${inputs.nocturne}/scripts/record_raw.py --url ws://eight-pod:3000/ws/raw --out /var/lib/nocturne-recorder";
        Restart = "always";
        RestartSec = "5s";
        User = "nocturne-recorder";
        Group = "nocturne";
        StateDirectory = "nocturne-recorder";
        StateDirectoryMode = "0750";
        UMask = "0027";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        RestrictNamespaces = true;
        LockPersonality = true;
        CapabilityBoundingSet = [ ];
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ];
      };
      Install.WantedBy = [ "multi-user.target" ];
    };
  };
}
