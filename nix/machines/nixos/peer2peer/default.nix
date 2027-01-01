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
    self.nixosModules.home-manager-agy
    self.nixosModules.user-root
    self.nixosModules.user-ellie

    ./network.nix
    ./disk-config.nix
  ];

  config = {
    rv32ima.profiles.bareMetal.enable = true;

    rv32ima.machine.bootstrapper = {
      enable = true;
      baseUrl = "http://peer2peer.sea.t4t.net:8787";
      source = "zoomies";
      clientInterface = "br0";
      clientNetwork = "23.190.72.0/24";
      listenAddress = "23.190.72.45";
    };

    boot.kernelModules = [ "kvm-intel" ];

    rv32ima.microvmHost = {
      enable = true;
      vms.canary = {
        vcpu = 1;
        mem = 512;
        modules = [
          {
            rv32ima.machine.tailscale.tags = [ "tag:microvm" ];
          }
        ];
      };
      vms.nix-builder = {
        vcpu = 12;
        mem = 16384;
        modules = [
          ./nix-builder.nix
        ];
      };
      vms.luna-compute = {
        vcpu = 16;
        mem = 32768;
        extraPersistDirs = [
          {
            path = /home/luna;
            mode = "0700";
            owner = "luna";
            group = "users";
          }
        ];
        modules = [
          ./luna-compute.nix
        ];
      };
    };

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "a41ae525";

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
          "tag:luna-compute" = [ "autogroup:admin" ];
          "tag:media-services" = [ "autogroup:admin" ];
          "tag:microvm" = [ "autogroup:admin" ];
          "tag:nix-builder" = [ "autogroup:admin" ];
          "tag:nocturne" = [ "autogroup:admin" ];
          "tag:pod4" = [ "autogroup:admin" ];
        };
        hosts.peer2peer = "100.94.133.98";
        grants = [
          # nix-builder only accepts builds from autogroup:admin (base policy);
          # no fleet tag has a grant to it.
          {
            src = [ "tag:ci" ];
            dst = [ "tag:auto-deploy" ];
            ip = [ "tcp:22" ];
          }
          {
            src = [ "group:media-access" ];
            dst = [ "tag:media-services" ];
            ip = [ "tcp:443" ];
          }
          {
            src = [ "group:nocturne-access" ];
            dst = [ "tag:nocturne" ];
            ip = [ "tcp:443" ];
          }
          {
            src = [ "peer2peer" ];
            dst = [ "tag:pod4" ];
            ip = [ "tcp:3000" ];
          }
        ];
        tests = [
          {
            src = "tag:nix-builder";
            deny = [
              "tag:bao:443"
              "tag:bao:8201"
              "tag:infra:22"
              "tag:monitoring:22"
              "tag:monitoring:9427"
              "tag:idp:443"
            ];
          }
          {
            src = "tag:microvm";
            deny = [
              "tag:bao:443"
              "tag:bao:8201"
              "tag:infra:22"
              "tag:monitoring:22"
              "tag:monitoring:9427"
              "tag:idp:443"
            ];
          }
          {
            src = "tag:luna-compute";
            deny = [
              "tag:bao:443"
              "tag:bao:8201"
              "tag:ca:80"
              "tag:ca:443"
              "tag:infra:22"
              "tag:monitoring:22"
              "tag:monitoring:9427"
              "tag:idp:443"
              "tag:nix-builder:22"
              "tag:zoomies:443"
              "tag:media-services:443"
              "tag:nocturne:443"
              "tag:pod4:3000"
              "tag:llm:443"
            ];
          }
        ];
      };
    };
    rv32ima.secrets.templates."cratehound/bandcamp-identity-cookie" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/cratehound" -}}{{ .Data.data.bandcamp_identity_cookie }}{{- end -}}'';
      owner = "lidarr";
      group = "lidarr";
      restartUnits = [ "cratehound.service" ];
    };

    rv32ima.services = {
      soulseek.enable = true;
      plex.enable = true;
      qbittorrent.enable = true;
      radarr.enable = true;
      lidarr.enable = true;
      beets.enable = true;
      sonarr.enable = true;
      prowlarr.enable = true;
      overseerr.enable = true;
      unpackerr.enable = true;
      nzbget.enable = true;
      copyparty.enable = true;
      nocturneRecorder.enable = true;
      nocturneBrain.enable = true;
      ynabBackup.enable = true;
      cratehound = {
        enable = true;
        bandcampCookieFile = config.rv32ima.secrets.templates."cratehound/bandcamp-identity-cookie".path;
      };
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
          "read only" = "yes";
          "guest ok" = "yes";
          "force user" = "lidarr";
          "force group" = "lidarr";
        };
      };
    };

    systemd-nix.dropIns = {
      "samba-smbd.service".tailscale.Unit = {
        After = [ "tailscaled.service" ];
        Wants = [ "tailscaled.service" ];
      };
      # keep peer2peer host services (plex, nocturne) and nix-builder responsive under heavy compute load
      "microvm@luna-compute.service".compute-qos.Service = {
        CPUWeight = 20;
        IOWeight = 20;
      };
    };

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
      # sendmailSetuidWrapper is installed root:root without setuid/setgid, so only root
      # callers can read this; root always can, other local users never should.
      mode = "0400";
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

    home-manager.users.ellie.home.packages = [
      pkgs.ffmpeg
    ];
  };
}
