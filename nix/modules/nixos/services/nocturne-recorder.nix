{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
# archives nocturne's 50hz raw piezo + 6-zone cap + ambient + tap stream from eight-pod over
# tailscale into daily-rotated .jsonl.gz files. DynamicUser + StateDirectory puts data in
# /var/lib/private/nocturne-recorder, which impermanence persists nd restic backs up 4 free :3
{
  options.rv32ima.services.nocturneRecorder.enable = lib.mkEnableOption "Nocturne Pod 4 telemetry recorder";

  config = lib.mkIf config.rv32ima.services.nocturneRecorder.enable {
    users.groups.nocturne = { };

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
        ExecStartPre = toString (
          pkgs.writeShellScript "nocturne-recorder-perms" ''
            ${pkgs.coreutils}/bin/chgrp -R nocturne /var/lib/nocturne-recorder/
            ${pkgs.coreutils}/bin/chmod -R g+rX /var/lib/nocturne-recorder/
            ${pkgs.coreutils}/bin/chmod g+s /var/lib/nocturne-recorder/
          ''
        );
        ExecStart = "${lib.getExe pkgs.python3} ${inputs.nocturne}/scripts/record_raw.py --url ws://eight-pod:3000/ws/raw --out /var/lib/nocturne-recorder";
        Restart = "always";
        RestartSec = "5s";
        DynamicUser = true;
        Group = "nocturne";
        StateDirectory = "nocturne-recorder";
        StateDirectoryMode = "0750";
        UMask = "0027";
        ProtectHome = true;
        PrivateDevices = true;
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
