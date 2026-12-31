{
  config,
  lib,
  pkgs,
  ...
}:
let
  state = "/var/lib/forever-ah";
  db = "${state}/forever-ah.sqlite";
  www = "${state}/www";
  port = 8471;

  forever-ah = "${lib.getExe pkgs.rv32ima.forever-ah} --db ${db}";

  # th ForeverScan addon's SavedVariables, pushed from ellie's gaming pc. th inbox isnt state: if it's wiped
  # th pc just sends th file again next time it changes
  inbox = "/var/lib/forever-ah-inbox";
  # generated on desktop-kdblba8 (2026-11-11), private half never left it
  foreverScanKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOAjP3Jprli7zWzo6zF5+oYBlbHrgo0pv+oAUpGbdOoJ forever-scan@desktop-kdblba8";
  # th only thing th pc's key can do: drop one file in th inbox. capped, written aside nd renamed into
  # place so th import never reads half an upload
  ingest = pkgs.writeShellApplication {
    name = "forever-ah-ingest";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      max=$((64 * 1024 * 1024))
      tmp=$(mktemp ${inbox}/.upload.XXXXXX)
      trap 'rm -f "$tmp"' EXIT
      head -c $((max + 1)) > "$tmp"
      size=$(stat -c %s "$tmp")
      if [ "$size" -gt "$max" ] || [ "$size" -eq 0 ]; then
        echo "$size bytes, not taking it (want 1 2 $max)" >&2
        exit 1
      fi
      chmod 0644 "$tmp"
      mv "$tmp" ${inbox}/ForeverScan.lua
      trap - EXIT
      echo "got $size bytes"
    '';
  };

  # sws's default sends max-age=86400 on index.html, so browsers kept a day-old page pointing at
  # an old bundle. html nd json change every deploy/hour; vite's hashed assets never change
  swsConfig = (pkgs.formats.toml { }).generate "forever-gold-sws.toml" {
    general = {
      host = "127.0.0.1";
      inherit port;
      root = www;
      cache-control-headers = false;
    };
    advanced.headers = [
      {
        source = "**/*.{html,json}";
        headers.Cache-Control = "no-cache";
      }
      {
        source = "**/assets/**";
        headers.Cache-Control = "public, max-age=31536000, immutable";
      }
    ];
  };

  # every unit runs as th same dynamic user so they can share th 0700 state dir
  sandbox = {
    DynamicUser = true;
    User = "forever-ah";
    StateDirectory = "forever-ah";
    StateDirectoryMode = "0700";
    UMask = "0077";
    ProtectHome = true;
    PrivateDevices = true;
    CapabilityBoundingSet = [ ];
    RestrictAddressFamilies = [
      "AF_INET"
      "AF_INET6"
    ];
  };

  job = description: commands: {
    Unit = {
      Description = description;
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
    };
    Service = sandbox // {
      Type = "oneshot";
      Environment = {
        # progress lines otherwise sit in python's buffer until exit nd th journal looks frozen
        PYTHONUNBUFFERED = "1";
        # client db2 tables come off blizzard's CDN; ~300mb of archive indexes th first time, reused after
        FOREVER_AH_CDN_CACHE = "${state}/cdn-cache";
      };
      ExecStart = map (c: "${forever-ah} ${c}") commands;
      EnvironmentFile = config.rv32ima.secrets.templates."forever-ah/env".path;
    };
  };
in
{
  options.rv32ima.services.foreverAh.enable = lib.mkEnableOption "WoW Forever auction house scanner and dashboard";

  config = lib.mkIf config.rv32ima.services.foreverAh.enable {
    rv32ima.secrets.templates."forever-ah/env" = {
      contents = ''
        {{- with secret "kv/data/${config.networking.fqdn}/forever-ah" -}}
        BNET_CLIENT_ID={{ .Data.data.client_id }}
        BNET_CLIENT_SECRET={{ .Data.data.client_secret }}
        {{- end -}}
      '';
    };

    rv32ima.secrets.templates."forever-ah/discord-webhook" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/forever-ah" -}}{{ .Data.data.discord_webhook }}{{- end -}}'';
    };

    systemd-nix =
      { systemd, ... }:
      {
        units = {
          # each scrape rewrites data.json, so th page is never more than an hour behind blizz, then
          # pings discord about any flip tht just opened
          "forever-ah-scrape.service" = lib.recursiveUpdate (job "snapshot every wow forever auction house" [
            "scrape"
            "export --out ${www}/data.json"
            "alert --data ${www}/data.json --state ${state}/alert-state.json --webhook-file %d/discord-webhook --site https://forever-gold.tail09d5b.ts.net/"
          ]) {
            # th dynamic user cant read a root-owned secret file, so systemd hands this unit its own copy
            Service.LoadCredential = [
              "discord-webhook:${config.rv32ima.secrets.templates."forever-ah/discord-webhook".path}"
            ];
          };
          # ~4k static api calls 4 all eight professions plus SkillLineAbility off th CDN 4 spell ids nd
          # skill ranges. recipes barely change so weekly is plenty.
          # th site's craft tables come from these, so kick it by hand on a fresh db
          # quests: questie's forever db (~4mb of lua off github) + every quest's rewards from th api (~7k calls)
          "forever-ah-recipes.service" = job "cache wow forever recipes nd quests" [
            "recipes"
            "quests"
          ];

          # blizz's us forever dumps carry Last-Modified ~:22:43 every hour (17:22:43, 18:22:43, 19:22:43 on
          # 2026-11-11; it was ~:13 on 11-09). at :20 we fetched 3 min early nd always got th PREVIOUS hour's dump, so
          # th site ran an hour stale: a rerun at 21:02 got 20:22:44 where th 20:20 run got 19:22:43. :30 leaves margin
          "forever-ah-scrape.timer" = {
            Unit.Description = "Hourly WoW Forever auction house scrape";
            Timer = {
              OnCalendar = "*-*-* *:30:00";
              RandomizedDelaySec = "2m";
              Persistent = true;
            };
            Install.WantedBy = [ "timers.target" ];
          };
          "forever-ah-recipes.timer" = {
            Unit.Description = "Weekly WoW Forever recipe and quest cache refresh";
            Timer = {
              OnCalendar = "weekly";
              RandomizedDelaySec = "1h";
              Persistent = true;
            };
            Install.WantedBy = [ "timers.target" ];
          };

          # th gold meta page, loopback only; tailscale serve is th way in
          "forever-gold.service" = {
            Unit.Description = "wow forever gold meta site";
            Service = sandbox // {
              # th site comes from th store, data.json from th hourly export. naming th site's store path here
              # means a new build restarts this unit on switch, so code changes go live without waiting 4 :30
              ExecStartPre = systemd.script {
                inherit pkgs;
                name = "forever-gold-site";
                text = ''
                  mkdir -p ${www}
                  rm -rf ${www}/assets ${www}/index.html ${www}/nyan.gif
                  cp -rT --no-preserve=mode ${pkgs.rv32ima.forever-ah-site} ${www}
                '';
              };
              ExecStart = "${lib.getExe pkgs.static-web-server} --config-file ${swsConfig}";
              Restart = "on-failure";
            };
            Install.WantedBy = [ "multi-user.target" ];
          };

          # a fresh upload gets imported nd th site re-exported right away, so "live" on th page means live
          "forever-ah-addon-import.path" = {
            Unit.Description = "Watch ForeverScan.lua uploads";
            Path.PathChanged = "${inbox}/ForeverScan.lua";
            Install.WantedBy = [ "paths.target" ];
          };
          "forever-ah-addon-import.service" =
            let
              addonImport = job "import th ForeverScan addon's dumps nd watch polls" [
                "addon-import ${inbox}/ForeverScan.lua --house 111 --neutral-house 117"
                "export --out ${www}/data.json"
              ];
            in
            addonImport // {
              # addon import only parses the uploaded lua; it never needs Blizzard API creds
              Service = removeAttrs addonImport.Service [ "EnvironmentFile" ];
            };
        };
      };
    rv32ima.machine.tailscale.services.forever-gold = {
      inherit port;
    };

    # th gaming pc ships ForeverScan.lua here w `ssh forever-ingest@psychoboost < file`. a plain key, not a
    # ca cert: certs expire fast, so th pc wud need a credential tht can mint them, nd its th least trusted
    # box around (third-party addons nd launchers). this key can only ever run ingest
    users.users.forever-ingest = {
      isSystemUser = true;
      group = "forever-ingest";
      # forced commands still go through th login shell's -c, nologin wud refuse them
      shell = pkgs.bashInteractive;
      openssh.authorizedKeys.keys = [
        ''restrict,command="${lib.getExe ingest}" ${foreverScanKey}''
      ];
    };
    users.groups.forever-ingest = { };
    systemd.tmpfiles.rules = [ "d ${inbox} 0755 forever-ingest forever-ingest -" ];

    # 4 poking at it over ssh: FOREVER_AH_DB is already set, so just `forever-ah analyze`
    environment.systemPackages = [ pkgs.rv32ima.forever-ah ];
    environment.variables.FOREVER_AH_DB = db;
  };
}
