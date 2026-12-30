{
  inputs,
  config,
  pkgs,
  self,
  ...
}:
{
  imports = [
    (self.lib.nixosModule "nixos/impermanence")
    (self.lib.nixosModule "nixos/home-manager")
    (self.lib.nixosModule "nixos/update-dotfiles")
    (self.lib.nixosModule "nixos/remote-builder")
    (self.lib.nixosModule "nixos/machine-certificate")
    (self.lib.nixosModule "nixos/services/tailscale")
    (self.lib.nixosModule "nixos/services/hydra")
    (self.lib.nixosModule "nixos/services/zoomies")
    (self.lib.nixosModule "nixos/services/rex")
    (self.lib.nixosModule "nixos/services/forever-ah")

    (self.lib.nixosModule "users/root")
    (self.lib.nixosModule "users/ellie")

    ./network.nix
    ./disk-config.nix
  ];

  config = {
    rv32ima.machine.impermanence.enable = true;
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/sbctl;
        mode = "0644";
        owner = "root";
        group = "root";
      }
    ];

    boot.loader.limine.enable = true;
    boot.loader.limine.secureBoot.enable = true;
    boot.loader.limine.efiInstallAsRemovable = true;

    boot.initrd.availableKernelModules = [
      "ahci"
      "xhci_pci"
      "megaraid_sas"
      "usbhid"
      "usb_storage"
      "sd_mod"
      "sr_mod"
    ];
    boot.initrd.kernelModules = [ ];
    boot.kernelModules = [ "kvm-amd" ];
    boot.extraModulePackages = [ ];

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "6c0d5ca5";

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [
        "tag:auto-deploy"
        "tag:infra"
        "tag:nix-builder"
      ];
      policy = {
        tagOwners = {
          "tag:auto-deploy" = [ "autogroup:admin" ];
          "tag:hydra" = [ "autogroup:admin" ];
          "tag:infra" = [ "autogroup:admin" ];
          "tag:nix-builder" = [ "autogroup:admin" ];
          "tag:zoomies" = [ "autogroup:admin" ];
        };
        grants = [
          {
            src = [ "tag:infra" ];
            dst = [ "tag:hydra" ];
            ip = [ "tcp:443" ];
          }
          {
            src = [ "tag:infra" ];
            dst = [ "tag:zoomies" ];
            ip = [ "tcp:443" ];
          }
        ];
      };
    };
    rv32ima.secrets.enable = true;

    # runs next 2 hydra til th fleet moves over, both publish th same signed paths 2 th same bucket
    rv32ima.services.zoomies.enable = true;

    # luks w/o tpm2 or initrd ssh yet, so a reboot hangs at the password prompt. it still
    # switches on its own and logs "reboot pending", reboot it by hand for now
    # pulls its own system from th zoomies it runs, which is fine: zoomies is a oneshot nd its
    # unit has restartIfChanged = false, so a switch never kills a run halfway
    rv32ima.machine.hydraDeploy = {
      enable = true;
      source = "zoomies";
    };

    services.prometheus.exporters.node.enable = true;
    services.prometheus.exporters.smartctl.enable = true;

    services.openssh.enable = true;
    services.openssh.openFirewall = false;

    programs.fish.enable = true;
    programs.fish.useBabelfish = true;

    networking.useNetworkd = true;
    networking.firewall.allowedTCPPorts = [ ];
    networking.firewall.logRefusedConnections = false;

    nix.buildMachines = [
      (self.lib.machineAsBuilder "peer2peer")
    ];

    rv32ima.secrets.templates."nix/github-access-token" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/nix" -}}{{ .Data.data.github_access_token }}{{- end -}}'';
      # We want this world-readable, since it only provides read-only access to public
      # repositories and nothing more.
      mode = "0444";
    };

    nix.extraOptions = ''
      !include ${config.rv32ima.secrets.templates."nix/github-access-token".path}
    '';

    services.zfs.autoScrub.enable = true;
    services.zfs.autoScrub.interval = "weekly";

    networking.domain = "sea.t4t.net";
    system.primaryUser = "ellie";
  };
}
