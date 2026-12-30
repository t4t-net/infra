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
    rv32ima.profiles.bareMetal.enable = true;

    boot.kernelModules = [ "kvm-intel" ];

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

    systemd-nix.dropIns."restic-backups-music.service".caps.Service.AmbientCapabilities = [
      "CAP_DAC_READ_SEARCH"
    ];
  };
}
