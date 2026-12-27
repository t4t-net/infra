{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
# self-refining bayesian thermal preference + workout + weekday/weekend bedtime learner for nocturne pod 4.
# streams /ws/raw + feedback events from eight-pod over tailscale, syncs google health v4 workouts/sleep
# in the background, serves self-service OAuth + status over tailscale HTTPS (svc:nocturne-brain), nd pushes
# TTL-bounded nudges back to POST /api/side/{side}/autopilot. DynamicUser + StateDirectory puts model JSON
# + 0600 OAuth token in /var/lib/private/nocturne-brain, which impermanence persists nd restic backs up 4 free :3
let
  port = 8765;
  publicUrl = "https://nocturne-brain.tail09d5b.ts.net";
  brainPython = pkgs.python3.withPackages (
    ps: with ps; [
      numpy
      scipy
    ]
  );
  stagerPython = pkgs.python3.withPackages (
    ps: with ps; [
      numpy
      scipy
      torch
    ]
  );
  stagerBin = pkgs.writeShellScript "nocturne-train-stager" ''
    exec ${lib.getExe stagerPython} ${inputs.nocturne}/companion/train_stager.py "$@"
  '';
in
{
  config = {
    sops.secrets = lib.genAttrs [ "nocturne-brain/client_id" "nocturne-brain/client_secret" ] (name: {
      sopsFile = ../../../machines/nixos/peer2peer/secrets/nocturne-brain.yaml;
      key = lib.removePrefix "nocturne-brain/" name;
    });

    sops.templates."nocturne-brain/env" = {
      content = ''
        GOOGLE_HEALTH_CLIENT_ID=${config.sops.placeholder."nocturne-brain/client_id"}
        GOOGLE_HEALTH_CLIENT_SECRET=${config.sops.placeholder."nocturne-brain/client_secret"}
      '';
      restartUnits = [ "nocturne-brain.service" ];
    };

    systemd.services.nocturne-brain = {
      description = "nocturne pod 4 self-refining companion ml brain";
      after = [
        "network-online.target"
        "tailscaled.service"
        "nocturne-recorder.service"
      ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      environment = {
        TZ = "America/Los_Angeles";
      };
      serviceConfig = {
        ExecStart = "${lib.getExe brainPython} ${inputs.nocturne}/companion/nocturne_brain.py --url http://eight-pod:3000 --data-dir /var/lib/nocturne-brain --raw-dir /run/nocturne-recorder --trainer-bin ${stagerBin} --http-bind 127.0.0.1:${toString port} --public-url ${publicUrl}";
        EnvironmentFile = config.sops.templates."nocturne-brain/env".path;
        Restart = "always";
        RestartSec = "5s";
        DynamicUser = true;
        StateDirectory = "nocturne-brain";
        StateDirectoryMode = "0700";
        BindReadOnlyPaths = [
          "-/var/lib/private/nocturne-recorder:/run/nocturne-recorder"
        ];
        UMask = "0077";
        ProtectHome = true;
        PrivateDevices = true;
        CapabilityBoundingSet = "";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ];
      };
    };

    rv32ima.machine.tailscale.services.nocturne-brain = {
      inherit port;
    };
  };
}
