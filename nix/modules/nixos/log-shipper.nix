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
      default = "https://monitoring.tail09d5b.ts.net:9427/insert/journald";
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
      # Leave NetworkTimeoutSec unset: systemd-journal-upload maps it to CURLOPT_TIMEOUT
      # (total request duration), which kills large initial backlog streams mid-upload
      # before VictoriaLogs sends its HTTP 200 response.
      settings.Upload = {
        URL = cfg.url;
      }
      // lib.optionalAttrs (lib.hasPrefix "https://" cfg.url) {
        # systemd-journal-upload tries to load /etc/ssl/{private,certs}/journal-upload.pem for
        # any https:// URL unless both ServerKeyFile and ServerCertificateFile are set to "-".
        # Peer auth is handled via Tailscale WireGuard whois on vlogs-ingest-proxy.
        ServerKeyFile = "-";
        ServerCertificateFile = "-";
        # verify monitoring's leaf against the system trust bundle (contains root-ca-pqc.crt)
        TrustedCertificateFile = "/etc/ssl/certs/ca-certificates.crt";
      };
    };

    systemd-nix.dropIns."systemd-journal-upload.service".log-shipper = {
      Unit = {
        After = [
          "network-online.target"
          "tailscaled.service"
        ];
        Wants = [
          "network-online.target"
          "tailscaled.service"
        ];
        StartLimitIntervalSec = 0;
      };
      # libcurl explicitly ignores uppercase HTTP_PROXY for http:// URLs (httpoxy mitigation),
      # so pass lowercase http_proxy/https_proxy alongside uppercase variants.
      Service = lib.mkIf (cfg.proxy != null) {
        Environment = {
          http_proxy = cfg.proxy;
          https_proxy = cfg.proxy;
          HTTP_PROXY = cfg.proxy;
          HTTPS_PROXY = cfg.proxy;
        };
      };
    };
  };
}
