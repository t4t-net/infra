{
  config,
  lib,
  pkgs,
  ...
}:
let
  vmauthConfig = (pkgs.formats.yaml { }).generate "vmauth.yml" {
    unauthorized_user.url_map = [
      {
        src_paths = [
          "/health"
          "/api/v1/query"
          "/api/v1/query_range"
          "/api/v1/series"
          "/api/v1/labels"
          "/api/v1/label/[A-Za-z0-9_]+/values"
          "/api/v1/metadata"
          "/api/v1/status/(tsdb|top_queries|active_queries|metric_names_stats)"
          "/api/v1/export"
          "/api/v1/rules"
          "/api/v1/alerts"
          "/prometheus/api/v1/query"
          "/prometheus/api/v1/query_range"
          "/prometheus/api/v1/series"
          "/prometheus/api/v1/labels"
          "/prometheus/api/v1/label/[A-Za-z0-9_]+/values"
          "/prometheus/api/v1/metadata"
          "/prometheus/api/v1/status/(tsdb|top_queries|active_queries|metric_names_stats)"
          "/prometheus/api/v1/export"
          "/prometheus/api/v1/rules"
          "/prometheus/api/v1/alerts"
        ];
        url_prefix = "http://127.0.0.1:8428";
      }
    ];
  };

  blackboxConfig = (pkgs.formats.yaml { }).generate "blackbox.yml" {
    modules = {
      http_2xx = {
        prober = "http";
        timeout = "10s";
        http = {
          valid_http_versions = [
            "HTTP/1.1"
            "HTTP/2.0"
          ];
          method = "GET";
          follow_redirects = true;
          preferred_ip_protocol = "ip4";
        };
      };
      icmp = {
        prober = "icmp";
        timeout = "5s";
        icmp = {
          preferred_ip_protocol = "ip4";
        };
      };
    };
  };

  mkBlackboxJob =
    {
      name,
      module,
      targets,
      interval ? "30s",
    }:
    {
      job_name = name;
      metrics_path = "/probe";
      scrape_interval = interval;
      params.module = [ module ];
      static_configs = targets;
      relabel_configs = [
        {
          source_labels = [ "__address__" ];
          target_label = "__param_target";
        }
        {
          source_labels = [ "__param_target" ];
          target_label = "instance";
        }
        {
          target_label = "__address__";
          replacement = "127.0.0.1:9115";
        }
      ];
    };
in
{
  options.rv32ima.services.victoriaMetrics.enable = lib.mkEnableOption "VictoriaMetrics time-series store and vmauth proxy";

  config = lib.mkIf config.rv32ima.services.victoriaMetrics.enable {
    services.victoriametrics = {
      enable = true;
      retentionPeriod = "90d";
      listenAddress = "127.0.0.1:8428";
      # proxy /api/v1/{rules,alerts} 2 vmalert so Grafana Alerting UI shows all vmalert rules natively
      extraOptions = [
        "-vmalert.proxyURL=http://127.0.0.1:8880"
      ];
    };

    # read-only vmauth gate 4 tailscale exposure (no nginx so machine-certificate keeps :80 4 ACME;
    # internal API like /flags nd /-/reload stays on :8426 loopback only)
    systemd-nix.units."vmauth.service" = {
      Unit = {
        Description = "VictoriaMetrics read-only query proxy (vmauth)";
        After = [ "victoriametrics.service" ];
        Wants = [ "victoriametrics.service" ];
      };
      Service = {
        ExecStart = "${pkgs.victoriametrics}/bin/vmauth -httpListenAddr=127.0.0.1:8427 -httpInternalListenAddr=127.0.0.1:8426 -auth.config=${vmauthConfig}";
        DynamicUser = true;
        Restart = "always";
        RestartSec = "2s";
        NoNewPrivileges = true;
        CapabilityBoundingSet = [ ];
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [ "AF_INET" ];
        RestrictNamespaces = true;
        LockPersonality = true;
      };
      Install.WantedBy = [ "multi-user.target" ];
    };

    rv32ima.machine.tailscale.services.vm = {
      port = 8427;
      targetUnit = "vmauth.service";
    };

    services.prometheus.exporters.blackbox = {
      enable = true;
      listenAddress = "127.0.0.1";
      configFile = blackboxConfig;
    };

    # Go caches /etc/ssl/certs/ca-bundle.crt once at process startup (sync.Once), so restart
    # blackbox_exporter whenever security.pki.certificates rotates
    systemd.services.prometheus-blackbox-exporter.restartTriggers = [
      config.environment.etc."ssl/certs/ca-bundle.crt".source
    ];

    services.vmagent.enable = true;
    services.vmagent.remoteWrite.url = "http://127.0.0.1:8428/api/v1/write";
    services.vmagent.prometheusConfig = {
      global = {
        scrape_interval = "15s";
        scrape_timeout = "10s";
      };
      scrape_configs = [
        {
          job_name = "monitoring-self";
          static_configs = [
            {
              targets = [ "127.0.0.1:8428" ];
              labels.component = "victoriametrics";
            }
            {
              targets = [ "127.0.0.1:8429" ];
              labels.component = "vmagent";
            }
            {
              targets = [ "127.0.0.1:8880" ];
              labels.component = "vmalert";
            }
            {
              targets = [ "127.0.0.1:8881" ];
              labels.component = "vmalert-logs";
            }
            {
              targets = [ "127.0.0.1:9428" ];
              labels.component = "victorialogs";
            }
            {
              targets = [ "127.0.0.1:9093" ];
              labels.component = "alertmanager";
            }
            {
              targets = [ "127.0.0.1:3000" ];
              labels.component = "grafana";
            }
          ];
        }
        {
          job_name = "bird";
          static_configs = [
            {
              targets = [ "ghostholding.tail09d5b.ts.net:9324" ];
              labels = {
                host = "ghostholding";
                site = "sea";
              };
            }
          ];
        }
        {
          job_name = "routinator";
          scrape_interval = "30s";
          static_configs = [
            {
              targets = [ "ghostholding.tail09d5b.ts.net:8323" ];
              labels = {
                host = "ghostholding";
                site = "sea";
              };
            }
          ];
        }
        {
          job_name = "certd";
          scrape_interval = "30s";
          static_configs = [
            {
              targets = [ "cert-authority.tail09d5b.ts.net:9402" ];
              labels = {
                host = "cert-authority";
                site = "sfo";
              };
            }
            {
              targets = [ "secrets.tail09d5b.ts.net:9402" ];
              labels = {
                host = "secrets";
                site = "sfo";
              };
            }
            {
              targets = [ "monitoring.tail09d5b.ts.net:9402" ];
              labels = {
                host = "monitoring";
                site = "sfo";
              };
            }
            {
              targets = [ "ghostholding.tail09d5b.ts.net:9402" ];
              labels = {
                host = "ghostholding";
                site = "sea";
              };
            }
            {
              targets = [ "peer2peer.tail09d5b.ts.net:9402" ];
              labels = {
                host = "peer2peer";
                site = "sea";
              };
            }
            {
              targets = [ "pawpatch.tail09d5b.ts.net:9402" ];
              labels = {
                host = "pawpatch";
                site = "sea";
              };
            }
            {
              targets = [ "psychoboost.tail09d5b.ts.net:9402" ];
              labels = {
                host = "psychoboost";
                site = "sea";
              };
            }
          ];
        }
        {
          job_name = "smartctl";
          scrape_interval = "60s";
          static_configs = [
            {
              targets = [ "peer2peer.tail09d5b.ts.net:9633" ];
              labels = {
                host = "peer2peer";
                site = "sea";
              };
            }
            {
              targets = [ "pawpatch.tail09d5b.ts.net:9633" ];
              labels = {
                host = "pawpatch";
                site = "sea";
              };
            }
            {
              targets = [ "psychoboost.tail09d5b.ts.net:9633" ];
              labels = {
                host = "psychoboost";
                site = "sea";
              };
            }
          ];
        }
        {
          job_name = "pawsoul";
          scheme = "https";
          static_configs = [
            {
              targets = [ "slskd.tail09d5b.ts.net" ];
              labels = {
                host = "peer2peer";
                site = "sea";
              };
            }
            {
              targets = [ "pawpatch-slskd.tail09d5b.ts.net" ];
              labels = {
                host = "pawpatch";
                site = "sea";
              };
            }
          ];
        }
        {
          job_name = "cratehound";
          scheme = "https";
          static_configs = [
            {
              targets = [ "cratehound.tail09d5b.ts.net" ];
              labels = {
                host = "peer2peer";
                site = "sea";
              };
            }
            {
              targets = [ "pawpatch-cratehound.tail09d5b.ts.net" ];
              labels = {
                host = "pawpatch";
                site = "sea";
              };
            }
          ];
        }
        {
          job_name = "nocturne";
          scrape_interval = "15s";
          static_configs = [
            {
              targets = [ "eight-pod.tail09d5b.ts.net:3000" ];
              labels = {
                host = "eight-pod";
                site = "home";
              };
            }
          ];
        }
        {
          job_name = "nocturne-brain";
          scheme = "https";
          scrape_interval = "15s";
          static_configs = [
            {
              targets = [ "nocturne-brain.tail09d5b.ts.net" ];
              labels = {
                host = "peer2peer";
                site = "sea";
              };
            }
          ];
        }
        (mkBlackboxJob {
          name = "blackbox-http";
          module = "http_2xx";
          targets = [
            {
              targets = [ "https://cert-authority.tail09d5b.ts.net/health" ];
              labels = {
                service = "step-ca";
                site = "sfo";
                critical = "true";
              };
            }
            {
              targets = [ "https://secrets.t4t.net/v1/sys/health" ];
              labels = {
                service = "openbao";
                site = "sfo";
                critical = "true";
              };
            }
            {
              targets = [ "https://cache.t4t.net/nix-cache-info" ];
              labels = {
                service = "nix-cache";
                site = "external";
              };
            }
            {
              targets = [ "https://tsidp.tail09d5b.ts.net/.well-known/openid-configuration" ];
              labels = {
                service = "tsidp";
                site = "sfo";
              };
            }
            {
              targets = [ "https://grafana.tail09d5b.ts.net/api/health" ];
              labels = {
                service = "grafana";
                site = "sfo";
              };
            }
            {
              targets = [ "https://zoomies.tail09d5b.ts.net/latest/nixos.monitoring.json" ];
              labels = {
                service = "zoomies";
                site = "sea";
              };
            }
            {
              targets = [ "https://cratehound.tail09d5b.ts.net/" ];
              labels = {
                service = "cratehound";
                site = "sea";
              };
            }
            {
              targets = [ "https://pawpatch-cratehound.tail09d5b.ts.net/" ];
              labels = {
                service = "pawpatch-cratehound";
                site = "sea";
              };
            }
            {
              targets = [ "https://nocturne-brain.tail09d5b.ts.net/" ];
              labels = {
                service = "nocturne-brain";
                site = "sea";
              };
            }
          ];
        })
        (mkBlackboxJob {
          name = "blackbox-icmp";
          module = "icmp";
          targets = [
            {
              targets = [ "199.255.18.181" ];
              labels = {
                service = "komo-uplink";
                host = "ghostholding";
                site = "sea";
              };
            }
          ];
        })
      ];
    };
  };
}
