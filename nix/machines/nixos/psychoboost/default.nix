{
  inputs,
  config,
  lib,
  pkgs,
  self,
  ...
}:
{
  imports = [
    self.nixosModules.home-manager
    self.nixosModules.user-root
    self.nixosModules.user-ellie

    ./network.nix
    ./disk-config.nix
  ];

  config = {
    rv32ima.profiles.bareMetal.enable = true;

    boot.kernelModules = [ "kvm-amd" ];

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "6c0d5ca5";

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [
        "tag:auto-deploy"
        "tag:infra"
      ];
      policy = {
        tagOwners = {
          "tag:auto-deploy" = [ "autogroup:admin" ];
          "tag:infra" = [ "autogroup:admin" ];
          "tag:zoomies" = [ "autogroup:admin" ];
        };
        grants = [
          {
            src = [ "tag:infra" ];
            dst = [ "tag:zoomies" ];
            ip = [ "tcp:443" ];
          }
        ];
      };
    };

    rv32ima.services = {
      zoomies.enable = true;
      rex.enable = true;
      foreverAh.enable = true;
    };

    # builds all run locally under nix-daemon.service; throttle before oom. zoomies signs whatever
    # gets built here w th key th whole fleet trusts, so no remote buildMachines go on this box
    systemd.services.nix-daemon.serviceConfig.MemoryHigh = "48G";

    # rex's ssh:// transport reaches psychoboost's rex server over an ssh streamlocal forward
    services.openssh.settings.AllowStreamLocalForwarding = lib.mkForce true;

    rv32ima.secrets.templates."nix/github-access-token" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/nix" -}}{{ .Data.data.github_access_token }}{{- end -}}'';
      # We want this world-readable, since it only provides read-only access to public
      # repositories and nothing more.
      mode = "0444";
    };

    nix.extraOptions = ''
      !include ${config.rv32ima.secrets.templates."nix/github-access-token".path}
    '';
  };
}
