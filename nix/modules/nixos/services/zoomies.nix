{
  config,
  lib,
  pkgs,
  ...
}:

# zoomies: a tiny ci tht builds infra's main, uploads it 2 cache.t4t.net nd publishes
# latest/<job>.json 4 th fleet. see nix/packages/zoomies/DESIGN.md 4 th contract
let
  cfg = config.rv32ima.services.zoomies;
  stateDir = "/var/lib/zoomies";
  publicDir = "${stateDir}/public";
  # th web server's only way in2 th state dir. it can traverse /var/lib/zoomies nd read public/,
  # but state/ nd gcroots/ keep zoomies' own group, so 2 it they're just "other" nd closed
  publicGroup = "zoomies-public";
  # on a switch tmpfiles, zoomies nd zoomies-web all start at once, so tmpfiles alone lost th race on
  # 2026-11-25: zoomies mkdir'd public/ as zoomies:zoomies nd th web server cudnt read it. both units
  # make sure of it themselves 1st, as root ("+") cuz th group nd setgid need it
  ensurePublic = "+${pkgs.coreutils}/bin/install -d -m 2750 -o zoomies -g ${publicGroup} ${publicDir}";

  # sws guesses types from th extension nd .log isnt one it knows, so th types r spelled out.
  # these r inserted in order, so th no-cache 4 latest/ wins over th runs/ one
  swsConfig = (pkgs.formats.toml { }).generate "zoomies-sws.toml" {
    general = {
      host = "127.0.0.1";
      inherit (cfg) port;
      root = publicDir;
      directory-listing = false;
      cache-control-headers = false;
    };
    advanced.headers = [
      {
        source = "**/*.json";
        headers.Content-Type = "application/json";
      }
      {
        source = "**/*.log";
        headers.Content-Type = "text/plain; charset=utf-8";
      }
      # run.json changes while a run is going
      {
        source = "/runs/**";
        headers.Cache-Control = "max-age=10";
      }
      # th agent polls these every 2 min, a cached one is a deploy tht shows up late
      {
        source = "/latest/**";
        headers.Cache-Control = "no-cache";
      }
    ];
  };

  configFile = pkgs.writeText "zoomies.json" (
    builtins.toJSON {
      repo = "https://github.com/t4t-net/infra";
      branch = "main";
      flake_dir = "nix";
      flake_attr = "hydraJobs";
      state_dir = stateDir;
      # same bucket, key nd settings as hydra's store_uri, so during cutover both upload identical
      # signed paths nd it doesnt matter which one got there first
      store_uri = "s3://rv32ima-nix-store?secret-key=${
        config.rv32ima.secrets.templates."zoomies/nix-signing-key".path
      }&endpoint=359f72dd5610ef51b6f186e0818ab188.r2.cloudflarestorage.com&region=auto&compression=zstd";
      # 16G soft GC cap (matches old 4x4G nix-eval-jobs budget); keeps fix from swapping on 62G box
      eval_max_memory_mb = 16384;
      discord_webhook_file =
        if cfg.discord.enable then config.rv32ima.secrets.templates."zoomies/discord-webhook".path else null;
      public_url = cfg.publicUrl;
      keep_runs = 50;
    }
  );
in
{
  options.rv32ima.services.zoomies = {
    enable = lib.mkEnableOption "zoomies, th tiny ci tht replaces hydra";

    package = lib.mkPackageOption pkgs.rv32ima "zoomies" { pkgsText = "pkgs.rv32ima"; };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8472;
      description = "Loopback port the public dir is served on; tailscale serve is the way in.";
    };

    interval = lib.mkOption {
      type = lib.types.str;
      # a tick w nothing new is just a `git ls-remote`, so this can b short
      default = "30s";
      description = "How long to wait after a tick finishes before polling main again (systemd time span).";
    };

    publicUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://zoomies.tail09d5b.ts.net";
      description = "Where the public dir ends up, used for links in discord pings.";
    };

    discord.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Ping discord once per run, using the fleet's hydra-deploy webhook.";
    };
  };

  config = lib.mkIf cfg.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/zoomies;
        mode = "0710";
        owner = "zoomies";
        group = publicGroup;
      }
    ];

    users.users.zoomies = {
      isSystemUser = true;
      group = "zoomies";
      # git nd nix both want a writable $HOME 4 their caches
      home = stateDir;
    };
    users.groups.zoomies = { };
    users.groups.${publicGroup} = { };

    # without impermanence nobody else makes these, nd th web server shud have a root b4 th first
    # run. setgid on public/ so everything zoomies writes in there lands in th public group, zoomies
    # itself doesnt need 2 b in it
    systemd.tmpfiles.rules = [
      "d ${stateDir} 0710 zoomies ${publicGroup} -"
      "d ${publicDir} 2750 zoomies ${publicGroup} -"
    ];

    # th same secrets hydra uses, under their own names so zoomies can own its copies. th signing key
    # is wat makes cache.t4t.net trust th paths, so its only readable by zoomies
    rv32ima.secrets.templates."zoomies/r2" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/zoomies" -}}{{ .Data.data.r2 }}{{- end -}}'';
      owner = "zoomies";
      group = "zoomies";
    };
    rv32ima.secrets.templates."zoomies/nix-signing-key" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/zoomies" -}}{{ .Data.data.nix_signing_key }}{{- end -}}'';
      owner = "zoomies";
      group = "zoomies";
    };
    rv32ima.secrets.templates."zoomies/discord-webhook" = lib.mkIf cfg.discord.enable {
      contents = ''{{- with secret "kv/data/shared/hydra-deploy" -}}{{ .Data.data.discord_webhook }}{{- end -}}'';
      owner = "zoomies";
      group = "zoomies";
    };

    # no nix.settings.trusted-users: building drvs, `nix copy` out of th local store (th signing
    # happens client side w th key in store_uri) nd indirect gc roots all work 4 plain users.
    # trusted wud make a bug in zoomies root on th box, hydra-queue-runner only needs it 4 its own
    # remote builder protocol
    systemd-nix.units = {
      "zoomies.service" = {
        Unit = {
          Description = "build infra's main nd publish it 4 th fleet";
          Wants = [ "network-online.target" ];
          After = [ "network-online.target" ];
        };
        Service = {
          Type = "oneshot";
          # a deploy of psychoboost itself shudnt kill a run halfway thru its builds. th next tick
          # picks up th new unit
          X-RestartIfChanged = false;
          ExecStartPre = "${ensurePublic}";
          ExecStart = "${lib.getExe cfg.package} run --config ${configFile}";
          # AWS_* 4 th s3 store
          EnvironmentFile = config.rv32ima.secrets.templates."zoomies/r2".path;
          Environment = {
            PATH = lib.makeBinPath [
              config.nix.package
              pkgs.git
              pkgs.fix
              pkgs.coreutils
              pkgs.findutils
              pkgs.gnugrep
              pkgs.gnused
              pkgs.gnutar
              pkgs.gzip
              pkgs.openssh
            ];
            # progress lines otherwise sit in python's buffer until exit nd th journal looks frozen
            PYTHONUNBUFFERED = "1";
            XDG_CACHE_HOME = "/var/cache/zoomies";
          };
          User = "zoomies";
          Group = "zoomies";
          # th flake fetcher cache. fine 2 lose on reboot
          CacheDirectory = "zoomies";
          # group read 4 th web server (via public/'s setgid group), nothing 4 anyone else
          UMask = "0027";

          # /nix stays reachable (ProtectSystem=full leaves it alone) cuz everything goes thru th
          # daemon socket, nd no PrivateNetwork cuz of github nd R2
          ProtectSystem = "full";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet = [ ];
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectKernelLogs = true;
          ProtectControlGroups = true;
          ProtectClock = true;
          ProtectHostname = true;
          RestrictSUIDSGID = true;
          RestrictRealtime = true;
          RestrictNamespaces = true;
          LockPersonality = true;
          SystemCallArchitectures = "native";
          RestrictAddressFamilies = [
            "AF_UNIX"
            "AF_INET"
            "AF_INET6"
          ];
        };
      };

      # inactive nd not active: a build can take way longer than 2 min, nd this way th next poll is
      # always a full interval after th last run ended instead of piling up behind it
      "zoomies.timer" = {
        Unit.Description = "Periodic zoomies CI build trigger";
        Timer = {
          OnBootSec = "2min";
          OnUnitInactiveSec = cfg.interval;
        };
        Install.WantedBy = [ "timers.target" ];
      };

      # only public/ is served, as plain static files. loopback only; tailscale serve is th way in.
      # sws nd not nginx: enabling nginx on a box moves its acme http-01 listener (machine-certificate)
      "zoomies-web.service" = {
        Unit.Description = "serve zoomies' public dir";
        Service = {
          ExecStartPre = "${ensurePublic}";
          ExecStart = "${lib.getExe pkgs.static-web-server} --config-file ${swsConfig}";
          Restart = "on-failure";
          DynamicUser = true;
          SupplementaryGroups = [ publicGroup ];
          ProtectHome = true;
          PrivateDevices = true;
          CapabilityBoundingSet = [ ];
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
          ];
        };
        Install.WantedBy = [ "multi-user.target" ];
      };
    };

    rv32ima.machine.tailscale.services.zoomies = {
      inherit (cfg) port;
      # zoomies.service is a oneshot thts inactive most of th time, th serve unit wud go down w it
      targetUnit = "zoomies-web.service";
    };
  };
}
