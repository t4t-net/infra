{
  config,
  lib,
  ...
}:
let
  bareMetal = config.rv32ima.profiles.bareMetal;
  droplet = config.rv32ima.profiles.droplet;

  commonInitrdModules = [
    "ahci"
    "xhci_pci"
    "megaraid_sas"
    "usbhid"
    "usb_storage"
    "sd_mod"
    "sr_mod"
  ];
in
{
  options.rv32ima.profiles = {
    bareMetal.enable = lib.mkEnableOption "bare-metal ZFS + Limine + impermanence host defaults";
    droplet.enable = lib.mkEnableOption "DigitalOcean droplet defaults (zoomies auto-reboot, weekly GC, sfo.t4t.net)";
  };

  config = lib.mkMerge [
    (lib.mkIf bareMetal.enable {
      rv32ima.machine.impermanence = {
        enable = lib.mkDefault true;
        extraPersistDirectories = [
          {
            path = /var/lib/sbctl;
            mode = "0644";
            owner = "root";
            group = "root";
          }
        ];
      };
      rv32ima.machine.certificate.enable = lib.mkDefault true;
      rv32ima.machine.updateDotfiles.enable = lib.mkDefault true;
      rv32ima.machine.remote-builder.enable = lib.mkDefault true;
      rv32ima.secrets.enable = lib.mkDefault true;

      # LUKS without TPM2/initrd SSH cannot auto-reboot; hosts with TPM2 unlock override allowReboot = true.
      rv32ima.machine.hydraDeploy = {
        enable = lib.mkDefault true;
        source = lib.mkDefault "zoomies";
      };

      boot.loader.limine = {
        enable = lib.mkDefault true;
        secureBoot.enable = lib.mkDefault true;
        efiInstallAsRemovable = lib.mkDefault true;
      };
      boot.initrd.availableKernelModules = commonInitrdModules;

      services.prometheus.exporters.smartctl.enable = lib.mkDefault true;

      services.openssh = {
        enable = lib.mkDefault true;
        openFirewall = lib.mkDefault false;
      };

      networking.useNetworkd = lib.mkDefault true;
      networking.firewall.logRefusedConnections = lib.mkDefault false;
      networking.domain = lib.mkDefault "sea.t4t.net";

      services.zfs.autoScrub = {
        enable = lib.mkDefault true;
        interval = lib.mkDefault "weekly";
      };

      system.primaryUser = lib.mkDefault "ellie";
    })

    (lib.mkIf droplet.enable {
      boot.initrd.availableKernelModules = commonInitrdModules;

      rv32ima.secrets.enable = lib.mkDefault true;

      # No LUKS on droplets, so zoomies can reboot for kernel updates during the maintenance window.
      rv32ima.machine.hydraDeploy = {
        enable = lib.mkDefault true;
        source = lib.mkDefault "zoomies";
        allowReboot = lib.mkDefault true;
        rebootWindow = lib.mkDefault {
          lower = "05:00";
          upper = "06:00";
        };
      };

      # Zoomies deploys land often on 50G droplets, so prune old generations weekly.
      nix.gc = {
        automatic = lib.mkDefault true;
        dates = lib.mkDefault "weekly";
        options = lib.mkDefault "--delete-older-than 14d";
      };
      nix.settings = {
        min-free = lib.mkDefault (2 * 1024 * 1024 * 1024);
        max-free = lib.mkDefault (5 * 1024 * 1024 * 1024);
      };

      services.openssh = {
        enable = lib.mkDefault true;
        openFirewall = lib.mkDefault false;
      };

      networking.domain = lib.mkDefault "sfo.t4t.net";
    })
  ];
}
