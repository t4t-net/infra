{
  inputs,
  pkgs,
  lib,
  config,
  ...
}:
let
  cfg = config.rv32ima.services.cratehound;
  useBao = config.rv32ima.secrets.enable or false;
  host = config.networking.hostName;
  lidarrKeyPath =
    if useBao then
      config.rv32ima.secrets.templates."cratehound/lidarr-api-key".path
    else
      config.sops.secrets."services/soularr/lidarr-api-key".path;
  soulseekKeyPath =
    if useBao then
      config.rv32ima.secrets.templates."cratehound/soulseek-api-key".path
    else
      config.sops.secrets."services/soularr/soulseek-api-key".path;
  discordWebhookPath =
    if cfg.discordWebhookUrlFile != null then
      cfg.discordWebhookUrlFile
    else if useBao then
      config.rv32ima.secrets.templates."cratehound/discord-webhook-url".path
    else
      config.sops.secrets."services/soularr/discord-webhook-url".path;
in
{
  imports = [
    inputs.cratehound.nixosModules.cratehound
  ];

  options.rv32ima.services.cratehound = {
    enable = lib.mkEnableOption "cratehound Lidarr <-> slskd + tiddl bridge";

    port = lib.mkOption {
      type = lib.types.port;
      default = 8265;
      description = "Port for the cratehound web UI.";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/cratehound";
      description = "Persistent state directory for SQLite index and tiddl auth.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "lidarr";
      description = "User account under which cratehound runs.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "lidarr";
      description = "Group under which cratehound runs.";
    };

    secretsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to the sops YAML file containing lidarr-api-key and soulseek-api-key (when not using OpenBao).";
    };

    tailscaleServiceName = lib.mkOption {
      type = lib.types.str;
      default = "cratehound";
      description = "Tailscale service name to expose the web UI under.";
    };

    tidalDownloadDir = lib.mkOption {
      type = lib.types.str;
      default = "/media/downloads/tiddl";
      description = "Staging directory where tiddl downloads albums before Lidarr imports them.";
    };

    bandcampCookieFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional path to a file containing the Bandcamp identity cookie for collection sync.";
    };

    bandcampDownloadDir = lib.mkOption {
      type = lib.types.str;
      default = "/media/downloads/bandcamp";
      description = "Staging directory where Bandcamp FLAC zips are extracted before Lidarr imports them.";
    };

    discordWebhookUrlFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional path to a file containing a Discord webhook URL for error alerts.";
    };
  };

  config = lib.mkIf cfg.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/cratehound;
        mode = "0700";
        owner = cfg.user;
        inherit (cfg) group;
      }
    ];

    sops.secrets = lib.mkIf (!useBao) {
      "services/soularr/lidarr-api-key" = {
        sopsFile = cfg.secretsFile;
        owner = cfg.user;
        group = cfg.group;
      };
      "services/soularr/soulseek-api-key" = {
        sopsFile = cfg.secretsFile;
        owner = cfg.user;
        group = cfg.group;
      };
      "services/soularr/discord-webhook-url" = {
        sopsFile = cfg.secretsFile;
        owner = cfg.user;
        group = cfg.group;
      };
    };

    rv32ima.secrets.templates = lib.mkIf useBao (
      {
        "cratehound/lidarr-api-key" = {
          contents = ''{{- with secret "kv/data/${host}/cratehound" -}}{{ .Data.data.lidarr_api_key }}{{- end -}}'';
          owner = cfg.user;
          group = cfg.group;
          restartUnits = [ "cratehound.service" ];
        };
        "cratehound/soulseek-api-key" = {
          contents = ''{{- with secret "kv/data/${host}/cratehound" -}}{{ .Data.data.soulseek_api_key }}{{- end -}}'';
          owner = cfg.user;
          group = cfg.group;
          restartUnits = [ "cratehound.service" ];
        };
      }
      // lib.optionalAttrs (cfg.discordWebhookUrlFile == null) {
        "cratehound/discord-webhook-url" = {
          contents = ''{{- with secret "kv/data/${host}/cratehound" -}}{{ .Data.data.discord_webhook_url }}{{- end -}}'';
          owner = cfg.user;
          group = cfg.group;
          restartUnits = [ "cratehound.service" ];
        };
      }
    );

    systemd.tmpfiles.settings."10-cratehound-downloads" = {
      "${cfg.tidalDownloadDir}".d = {
        inherit (cfg) user group;
        mode = "0775";
      };
      "${cfg.bandcampDownloadDir}".d = {
        inherit (cfg) user group;
        mode = "0775";
      };
    };

    services.cratehound = {
      enable = true;
      inherit (cfg) user group dataDir;
      settings = {
        sources =
          (lib.optionals (cfg.bandcampCookieFile != null) [ "bandcamp" ])
          ++ [
            "tidal"
            "slskd"
          ];
        server.listen = "127.0.0.1:${toString cfg.port}";
        lidarr = {
          url = "http://127.0.0.1:8686";
          api_key_file = lidarrKeyPath;
          slskd_download_dir = "/media/downloads/slskd/complete";
          tidal_download_dir = cfg.tidalDownloadDir;
          bandcamp_download_dir = cfg.bandcampDownloadDir;
          sync_interval_secs = 300;
          include_cutoff_unmet = false;
        };
        slskd = {
          enabled = true;
          url = "http://127.0.0.1:5030";
          api_key_file = soulseekKeyPath;
          download_dir = "/media/downloads/slskd/complete";
          search_timeout_ms = 15000;
          delete_searches = true;
          stalled_timeout_secs = 1800;
          remote_queue_timeout_secs = 600;
        };
        tidal = {
          enabled = true;
          tiddl_bin = "${pkgs.rv32ima.tiddl}/bin/tiddl";
          download_dir = cfg.tidalDownloadDir;
          quality = "high";
          country_code = "US";
          min_search_interval_secs = 30;
          jitter_secs = 15;
          max_downloads_per_hour = 20;
          max_downloads_per_day = 150;
          max_concurrent_downloads = 1;
          circuit_breaker_failures = 3;
          circuit_breaker_cooldown_secs = 1800;
          min_match_score = 0.80;
        };
        bandcamp = {
          enabled = cfg.bandcampCookieFile != null;
          download_dir = cfg.bandcampDownloadDir;
          music_dir = "/media/music";
          format = "flac";
          sync_interval_secs = 900;
          min_match_score = 0.80;
        }
        // lib.optionalAttrs (cfg.bandcampCookieFile != null) {
          identity_cookie_file = cfg.bandcampCookieFile;
        };
        rate_limit = {
          min_search_interval_secs = 150;
          jitter_secs = 60;
          max_searches_per_hour = 15;
          max_searches_per_day = 200;
          circuit_breaker_failures = 3;
          circuit_breaker_cooldown_secs = 1800;
          backoff_hours = [
            24
            72
            168
            336
            720
          ];
        };
        matching = {
          allowed_extensions = [
            "flac"
            "wav"
            "mp3"
            "m4a"
          ];
          preferred_extensions = [
            "flac"
            "wav"
            "mp3"
            "m4a"
          ];
          min_track_match_ratio = 0.55;
          min_peer_upload_speed = 1000000;
          max_peer_queue = 50;
          max_concurrent_downloads = 4;
          ignored_users = [ "uniqueslskd7" ];
        };
        notifications = {
          hostname = config.networking.hostName;
          cooldown_secs = 900;
          discord_webhook_url_file = discordWebhookPath;
        };
      };
    };

    rv32ima.machine.tailscale.services.${cfg.tailscaleServiceName} = {
      targetUnit = "cratehound.service";
      inherit (cfg) port;
    };
  };
}
