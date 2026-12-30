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
    (self.lib.nixosModule "nixos/backup")
    (self.lib.nixosModule "nixos/services/tailscale")
    (self.lib.nixosModule "nixos/services/plex")
    (self.lib.nixosModule "nixos/services/pawpatch/copyparty")
    (self.lib.nixosModule "nixos/services/pawpatch/soulseek")
    (self.lib.nixosModule "nixos/services/pawpatch/vintagestory")
    (self.lib.nixosModule "nixos/services/pawpatch/vintagestory-eval")
    (self.lib.nixosModule "nixos/services/pawpatch/prowlarr")
    (self.lib.nixosModule "nixos/services/pawpatch/radarr")
    (self.lib.nixosModule "nixos/services/pawpatch/lidarr")
    (self.lib.nixosModule "nixos/services/pawpatch/sonarr")
    (self.lib.nixosModule "nixos/services/pawpatch/overseerr")
    (self.lib.nixosModule "nixos/services/pawpatch/nzbget")
    (self.lib.nixosModule "nixos/services/pawpatch/unpackerr")
    (self.lib.nixosModule "nixos/services/cratehound")

    (self.lib.nixosModule "users/root")
    (self.lib.nixosModule "users/ellie")
    (self.lib.nixosModule "users/chloe")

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
    boot.kernelModules = [ "kvm-intel" ];
    boot.extraModulePackages = [ ];

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "93db2077";

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [
        "tag:auto-deploy"
        "tag:infra"
        "tag:pawpatch"
      ];
      policy = {
        tagOwners = {
          "tag:auto-deploy" = [ "autogroup:admin" ];
          "tag:infra" = [ "autogroup:admin" ];
          "tag:pawpatch" = [ "autogroup:admin" ];
        };
        hosts.pawpatch = "100.122.142.89";
      };
    };
    rv32ima.secrets.enable = true;

    rv32ima.secrets.templates."cratehound/bandcamp-identity-cookie" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/cratehound" -}}{{ .Data.data.bandcamp_identity_cookie }}{{- end -}}'';
      owner = "lidarr";
      group = "lidarr";
      restartUnits = [ "cratehound.service" ];
    };

    rv32ima.services.cratehound = {
      enable = true;
      bandcampCookieFile = config.rv32ima.secrets.templates."cratehound/bandcamp-identity-cookie".path;
      tailscaleServiceName = "pawpatch-cratehound";
    };

    rv32ima.machine.backup = {
      enable = true;
      directories."music" = {
        path = "/media/music";
      };
      persist.enable = true;
    };

    systemd.services."restic-backups-music" = {
      serviceConfig.AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
    };

    # luks w/o tpm2 or initrd ssh yet, so a reboot hangs at the password prompt. it still
    # switches on its own and logs "reboot pending", reboot it by hand for now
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

    services.zfs.autoScrub.enable = true;
    services.zfs.autoScrub.interval = "weekly";

    networking.domain = "sea.t4t.net";
    system.primaryUser = "ellie";
  };
}
