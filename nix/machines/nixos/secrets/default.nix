{
  config,
  pkgs,
  self,
  ...
}:
let
  fqdn = "${config.networking.hostName}.${config.networking.domain}";
  certDir = "/var/lib/acme/${fqdn}";
  rootCA = ../../../../certificates/root-ca.crt;
  snapshotDir = "/var/backup/openbao";
in
{
  imports = [
    (self.lib.nixosModule "nixos/digitalocean-image")
    (self.lib.nixosModule "nixos/home-manager")
    (self.lib.nixosModule "nixos/update-dotfiles")
    (self.lib.nixosModule "nixos/machine-certificate")
    (self.lib.nixosModule "nixos/impermanence")
    (self.lib.nixosModule "nixos/backup")
    (self.lib.nixosModule "nixos/services/tailscale")
    (self.lib.nixosModule "nixos/services/tailscale-acl-sync")
    (self.lib.nixosModule "nixos/services/openbao")

    (self.lib.nixosModule "users/root")
    (self.lib.nixosModule "users/ellie")
  ];

  config = {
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
    boot.kernelModules = [ ];
    boot.extraModulePackages = [ ];

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "abdc423d";

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [
        "tag:bao"
        "tag:infra"
      ];
      policy = {
        tagOwners = {
          "tag:bao" = [ "autogroup:admin" ];
          "tag:infra" = [ "autogroup:admin" ];
        };
        grants = [
          {
            src = [ "tag:infra" ];
            dst = [ "tag:bao" ];
            ip = [ "tcp:443" ];
          }
          {
            src = [ "tag:iris" ];
            dst = [ "tag:bao" ];
            ip = [ "tcp:443" ];
          }
        ];
      };
    };
    rv32ima.secrets.enable = true;
    # flip dryRun = false once kv/shared/tailscale-acl is populated in bao nd th diff looks right
    rv32ima.services.tailscaleAclSync = {
      enable = true;
      dryRun = true;
    };

    # no luks on th droplet, so it can reboot for kernels on its own
    rv32ima.machine.hydraDeploy = {
      enable = true;
      source = "zoomies";
      allowReboot = true;
      rebootWindow = {
        lower = "05:00";
        upper = "06:00";
      };
    };

    # zoomies deploys land often on a droplet, so prune old generations weekly
    nix.gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 14d";
    };
    nix.settings = {
      min-free = 2 * 1024 * 1024 * 1024;
      max-free = 5 * 1024 * 1024 * 1024;
    };

    services.prometheus.exporters.node.enable = true;

    # back up an authenticated raft snapshot (live /var/lib/openbao boltdb isn't safe 2 copy mid-write).
    # no timer of its own — restic-backups-openbao pulls it in right before each backup
    rv32ima.machine.backup = {
      enable = true;
      directories."openbao" = {
        path = snapshotDir;
        passwordSecret = "services/restic/persist/password";
        extraConfig.initialize = true;
      };
    };

    systemd.tmpfiles.rules = [
      "d ${snapshotDir} 0700 root root -"
    ];

    systemd.services.openbao-raft-snapshot = {
      description = "Snapshot OpenBao Raft storage for restic backup";
      after = [
        "openbao.service"
        "acme-${fqdn}.service"
      ];
      requires = [ "openbao.service" ];
      environment = {
        BAO_ADDR = "https://secrets.t4t.net";
        BAO_CACERT = "${rootCA}";
        HOME = "/tmp";
      };
      serviceConfig = {
        Type = "oneshot";
        UMask = "0077";
        ExecStart = pkgs.writeShellScript "openbao-raft-snapshot" ''
          set -euo pipefail
          export BAO_TOKEN="$(${pkgs.openbao}/bin/bao login \
            -method=cert \
            -client-cert=${certDir}/fullchain.pem \
            -client-key=${certDir}/key.pem \
            -token-only \
            name=${config.networking.hostName})"
          ${pkgs.openbao}/bin/bao operator raft snapshot save ${snapshotDir}/raft.snap.tmp
          ${pkgs.coreutils}/bin/mv ${snapshotDir}/raft.snap.tmp ${snapshotDir}/raft.snap
        '';
      };
    };

    systemd.services."restic-backups-openbao" = {
      requires = [ "openbao-raft-snapshot.service" ];
      after = [ "openbao-raft-snapshot.service" ];
      serviceConfig.AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
    };

    # tailscale only
    services.openssh.enable = true;
    services.openssh.openFirewall = false;

    programs.fish.enable = true;
    programs.fish.useBabelfish = true;

    networking.domain = "sfo.t4t.net";
    system.primaryUser = "ellie";
  };
}
