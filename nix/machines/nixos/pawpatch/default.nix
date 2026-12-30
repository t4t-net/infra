{
  inputs,
  config,
  pkgs,
  self,
  ...
}:
{
  imports = [
    self.nixosModules.home-manager
    self.nixosModules.user-root
    self.nixosModules.user-ellie
    self.nixosModules.user-chloe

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
    rv32ima.machine.certificate.enable = true;
    rv32ima.machine.updateDotfiles.enable = true;
    rv32ima.machine.remote-builder.enable = true;
    rv32ima.secrets.enable = true;

    rv32ima.secrets.templates."cratehound/bandcamp-identity-cookie" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/cratehound" -}}{{ .Data.data.bandcamp_identity_cookie }}{{- end -}}'';
      owner = "lidarr";
      group = "lidarr";
      restartUnits = [ "cratehound.service" ];
    };

    rv32ima.services = {
      plex.enable = true;
      unpackerr.enable = true;
      prowlarr = {
        enable = true;
        tailscaleService = "pawpatch-prowlarr";
      };
      radarr = {
        enable = true;
        tailscaleService = "pawpatch-radarr";
      };
      lidarr = {
        enable = true;
        tailscaleService = "pawpatch-lidarr";
      };
      sonarr = {
        enable = true;
        tailscaleService = "pawpatch-sonarr";
      };
      overseerr = {
        enable = true;
        tailscaleService = "pawpatch-overseerr";
      };
      nzbget = {
        enable = true;
        tailscaleService = "pawpatch-nzbget";
        settings = { };
      };
      copyparty = {
        enable = true;
        tailscaleService = "pawpatch-fs";
        extraSettings.u2ow = 2;
        volumes = {
          "/media" = {
            path = "/media";
            access = {
              r = "*";
              rwmd = [
                "me@ellie.fm"
                "chloeshfr@gmail.com"
              ];
            };
            flags = {
              e2d = true;
              d2t = true;
              fk = 4;
              chmod_f = "755";
              chmod_d = "755";
            };
          };
          "/vintagestory" = {
            path = "/var/lib/vintagestory";
            access = {
              r = "*";
              rwmd = [
                "me@ellie.fm"
                "chloeshfr@gmail.com"
              ];
            };
            flags = {
              e2d = true;
              d2t = true;
              fk = 4;
              gid = config.users.groups.vintagestory.gid;
              chmod_f = "775";
              chmod_d = "775";
            };
          };
        };
      };
      soulseek = {
        enable = true;
        tailscaleService = "pawpatch-slskd";
        description = ''
          served to u with love from pawpatch

          TWO TRANS PEOPLE PEED HERE!!!
        '';
        pictureFile = null;
        enableChat = true;
      };
      vintagestory = {
        enable = true;
        eval.enable = true;
      };
      cratehound = {
        enable = true;
        bandcampCookieFile = config.rv32ima.secrets.templates."cratehound/bandcamp-identity-cookie".path;
        tailscaleServiceName = "pawpatch-cratehound";
      };
    };

    users.groups.vintagestory.members = [ "copyparty" ];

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
