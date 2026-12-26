{
  inputs,
  lib,
  pkgs,
  ...
}:
# self-refining bayesian thermal preference + weekday/weekend bedtime learner for nocturne pod 4.
# streams /ws/raw + feedback events from eight-pod over tailscale nd pushes TTL-bounded nudges back
# to POST /api/side/{side}/autopilot. DynamicUser + StateDirectory puts model JSON in
# /var/lib/private/nocturne-brain, which impermanence persists nd restic backs up 4 free :3
let
  brainPython = pkgs.python3.withPackages (
    ps: with ps; [
      numpy
      scipy
    ]
  );
in
{
  config = {
    systemd.services.nocturne-brain = {
      description = "nocturne pod 4 self-refining companion ml brain";
      after = [
        "network-online.target"
        "tailscaled.service"
      ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      environment = {
        TZ = "America/Los_Angeles";
      };
      serviceConfig = {
        ExecStart = "${lib.getExe brainPython} ${inputs.nocturne}/companion/nocturne_brain.py --url http://eight-pod:3000 --data-dir /var/lib/nocturne-brain";
        Restart = "always";
        RestartSec = "5s";
        DynamicUser = true;
        StateDirectory = "nocturne-brain";
        ProtectHome = true;
        PrivateDevices = true;
        CapabilityBoundingSet = "";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ];
      };
    };
  };
}
