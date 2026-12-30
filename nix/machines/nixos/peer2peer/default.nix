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
    (self.lib.nixosModule "home-manager/agy")
    (self.lib.nixosModule "nixos/update-dotfiles")
    (self.lib.nixosModule "nixos/remote-builder")
    (self.lib.nixosModule "nixos/bootstrapper")
    (self.lib.nixosModule "nixos/machine-certificate")
    (self.lib.nixosModule "nixos/backup")
    (self.lib.nixosModule "nixos/services/soulseek")
    (self.lib.nixosModule "nixos/services/plex")
    (self.lib.nixosModule "nixos/services/qbittorrent")
    (self.lib.nixosModule "nixos/services/radarr")
    (self.lib.nixosModule "nixos/services/lidarr")
    (self.lib.nixosModule "nixos/services/beets")
    (self.lib.nixosModule "nixos/services/sonarr")
    (self.lib.nixosModule "nixos/services/prowlarr")
    (self.lib.nixosModule "nixos/services/overseerr")
    (self.lib.nixosModule "nixos/services/unpackerr")
    (self.lib.nixosModule "nixos/services/tailscale")
    (self.lib.nixosModule "nixos/services/nzbget")
    (self.lib.nixosModule "nixos/services/copyparty")
    (self.lib.nixosModule "nixos/services/cratehound")
    (self.lib.nixosModule "nixos/services/nocturne-recorder")
    (self.lib.nixosModule "nixos/services/nocturne-brain")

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

    rv32ima.machine.bootstrapper.baseUrl = "http://peer2peer.sea.t4t.net:8787";
    rv32ima.machine.bootstrapper.source = "zoomies";
    rv32ima.machine.bootstrapper.clientInterface = "bond0";
    rv32ima.machine.bootstrapper.clientNetwork = "23.190.72.0/24";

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
    networking.hostId = "a41ae525";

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
          "tag:infra" = [ "autogroup:admin" ];
          "tag:media-services" = [ "autogroup:admin" ];
          "tag:nix-builder" = [ "autogroup:admin" ];
          "tag:nocturne" = [ "autogroup:admin" ];
          "tag:pod4" = [ "autogroup:admin" ];
        };
        hosts.peer2peer = "100.94.133.98";
        grants = [
          {
            src = [ "tag:infra" ];
            dst = [ "tag:nix-builder" ];
            ip = [ "tcp:22" ];
          }
          {
            src = [ "tag:ci" ];
            dst = [ "tag:nix-builder" ];
            ip = [ "tcp:22" ];
          }
          {
            src = [ "tag:ci" ];
            dst = [ "tag:auto-deploy" ];
            ip = [ "tcp:22" ];
          }
          {
            src = [ "group:media-access" ];
            dst = [ "tag:media-services" ];
            ip = [ "*" ];
          }
          {
            src = [ "group:nocturne-access" ];
            dst = [ "tag:nocturne" ];
            ip = [ "*" ];
          }
          {
            src = [ "peer2peer" ];
            dst = [ "tag:pod4" ];
            ip = [ "tcp:3000" ];
          }
        ];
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
    };

    services.samba = {
      enable = true;
      openFirewall = false;
      nmbd.enable = false;
      winbindd.enable = false;
      settings = {
        global = {
          "server string" = "peer2peer";
          "server min protocol" = "SMB3";
          "smb ports" = "445";
          # Note: Samba's `interfaces` skips POINTOPOINT TUN devices like tailscale0,
          # so listen on wildcard and restrict via NixOS firewall (openFirewall = false,
          # trustedInterfaces = [ "tailscale0" ]) + hosts allow/deny.
          "hosts allow" = "100.64.0.0/10 fd7a:115c:a1e0::/48 127.0.0.1 ::1";
          "hosts deny" = "0.0.0.0/0";
          security = "user";
          "map to guest" = "bad user";
          "guest account" = "lidarr";
          "load printers" = "no";
          "disable spoolss" = "yes";
          "vfs objects" = "catia fruit streams_xattr";
          "fruit:metadata" = "stream";
          "fruit:model" = "MacSamba";
          "fruit:posix_rename" = "yes";
          "fruit:veto_appledouble" = "yes";
          "fruit:nfs_aces" = "no";
          "fruit:wipe_intentionally_left_blank_rfork" = "yes";
          "fruit:delete_empty_adfiles" = "yes";
        };
        music = {
          path = "/media/music";
          browseable = "yes";
          "read only" = "no";
          "guest ok" = "yes";
          "force user" = "lidarr";
          "force group" = "lidarr";
          "create mask" = "0664";
          "directory mask" = "0775";
        };
      };
    };

    systemd.services.samba-smbd = {
      after = [ "tailscaled.service" ];
      wants = [ "tailscaled.service" ];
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

    rv32ima.machine.backup = {
      enable = true;
      directories."media" = {
        path = "/media";
        extraConfig.exclude = [
          "/media/downloads"
          "/media/movies"
          "/media/tv_shows"
        ];
      };
      persist.enable = true;
    };

    rv32ima.secrets.templates."msmtp/password" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/msmtp" -}}{{ .Data.data.password }}{{- end -}}'';
      mode = "0444";
    };

    services.mail.sendmailSetuidWrapper.enable = true;

    programs.msmtp = {
      enable = true;
      setSendmail = true;
      defaults = {
        aliases = "/etc/aliases";
        port = 587;
        auth = "plain";
        tls = "on";
        tls_starttls = "on";
      };
      accounts.default = {
        host = "smtp.fastmail.com";
        passwordeval = "cat ${config.rv32ima.secrets.templates."msmtp/password".path}";
        from = "admin@t4t.net";
        user = "me@ellie.fm";
      };
    };

    environment.etc.aliases.text = ''
      root: admin@t4t.net
    '';

    services.zfs.autoScrub.enable = true;
    services.zfs.autoScrub.interval = "weekly";

    networking.domain = "sea.t4t.net";
    system.primaryUser = "ellie";

    home-manager.users.ellie.home.packages = [
      pkgs.ffmpeg
    ];
  };
}
