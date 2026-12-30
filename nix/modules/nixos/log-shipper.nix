{
  config,
  lib,
  ...
}:
let
  cfg = config.rv32ima.machine.logShipper;
in
{
  options.rv32ima.machine.logShipper = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = config.rv32ima.secrets.enable;
      description = "Stream systemd journald logs to VictoriaLogs via systemd-journal-upload";
    };

    url = lib.mkOption {
      type = lib.types.str;
      default = "http://monitoring.tail09d5b.ts.net:9427/insert/journald";
      description = "VictoriaLogs journald ingestion endpoint";
    };

    proxy = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional HTTP_PROXY for hosts reaching monitoring through a userspace tailscale proxy";
    };
  };

  config = lib.mkIf cfg.enable {
    services.journald.upload = {
      enable = true;
      settings.Upload = {
        URL = cfg.url;
        NetworkTimeoutSec = "30s";
      };
    };

    systemd.services."systemd-journal-upload" = {
      after = [
        "network-online.target"
        "tailscaled.service"
      ];
      wants = [
        "network-online.target"
        "tailscaled.service"
      ];
      # libcurl explicitly ignores uppercase HTTP_PROXY for http:// URLs (httpoxy mitigation),
      # so pass lowercase http_proxy/https_proxy alongside uppercase variants.
      environment = lib.optionalAttrs (cfg.proxy != null) {
        http_proxy = cfg.proxy;
        https_proxy = cfg.proxy;
        HTTP_PROXY = cfg.proxy;
        HTTPS_PROXY = cfg.proxy;
      };
    };
  };
}
