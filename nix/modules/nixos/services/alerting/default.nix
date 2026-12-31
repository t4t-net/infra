{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.rv32ima.services.alerting;
  kvPath = "kv/data/${config.networking.fqdn}/alertmanager";
  envFile = config.rv32ima.secrets.templates."alertmanager/env".path;
  heartbeatFile = config.rv32ima.secrets.templates."alertmanager/heartbeat-url".path;
in
{
  options.rv32ima.services.alerting = {
    enable = lib.mkEnableOption "vmalert + alertmanager alerting pipeline";

    enableHeartbeat = lib.mkEnableOption ''
      dead-man's-switch timer that pings `betterstack_heartbeat_url` every 5m while
      victoriametrics, vmalert-main, and alertmanager are healthy
    '';
  };

  config = lib.mkIf cfg.enable {
    rv32ima.secrets.templates."alertmanager/env" = {
      contents = ''
        {{- with secret "${kvPath}" -}}
        DISCORD_WEBHOOK_URL={{ .Data.data.discord_webhook_url }}
        BETTERSTACK_WEBHOOK_URL={{ .Data.data.betterstack_webhook_url }}
        {{- end -}}
      '';
      restartUnits = [ "alertmanager.service" ];
    };

    rv32ima.secrets.templates."alertmanager/heartbeat-url" = lib.mkIf cfg.enableHeartbeat {
      contents = ''{{- with secret "${kvPath}" -}}{{ .Data.data.betterstack_heartbeat_url }}{{- end -}}'';
    };

    services.prometheus.alertmanager = {
      enable = true;
      listenAddress = "127.0.0.1";
      port = 9093;
      # envsubst fills webhook URLs from environmentFile at service start
      checkConfig = false;
      environmentFile = envFile;
      configuration = {
        global = {
          resolve_timeout = "5m";
        };
        route = {
          receiver = "discord";
          group_by = [
            "alertname"
            "site"
          ];
          group_wait = "30s";
          group_interval = "5m";
          repeat_interval = "4h";
          routes = [
            {
              matchers = [ ''severity="page"'' ];
              receiver = "betterstack";
              # also mirror pages into discord 4 visibility
              continue = true;
            }
          ];
        };
        inhibit_rules = [
          # if ghostholding is down, suppress downstream KOMO alerts so one rack outage = one page
          {
            source_matchers = [
              ''alertname="HostDown"''
              ''tailscale_hostname="ghostholding"''
            ];
            target_matchers = [
              ''site="sea"''
              ''tailscale_hostname!="ghostholding"''
              ''service!="komo-uplink"''
            ];
            equal = [ "site" ];
          }
          # suppress low-disk warning when critical-disk page is already firing on th same mount
          {
            source_matchers = [ ''alertname="DiskSpaceCritical"'' ];
            target_matchers = [ ''alertname="DiskSpaceLow"'' ];
            equal = [
              "tailscale_hostname"
              "mountpoint"
            ];
          }
          {
            source_matchers = [ ''alertname="MediaPoolCritical"'' ];
            target_matchers = [ ''alertname="MediaPoolLow"'' ];
            equal = [
              "tailscale_hostname"
              "mountpoint"
            ];
          }
          # suppress 14d cert warning when 3d critical page is already firing
          {
            source_matchers = [ ''alertname="TlsCertExpiringCritical"'' ];
            target_matchers = [ ''alertname="TlsCertExpiringSoon"'' ];
            equal = [ "instance" ];
          }
          {
            source_matchers = [ ''alertname="MachineX509CertExpiringCritical"'' ];
            target_matchers = [ ''alertname="MachineX509CertExpiringSoon"'' ];
            equal = [ "host" ];
          }
          {
            source_matchers = [ ''alertname="MachineSSHCertExpiringCritical"'' ];
            target_matchers = [ ''alertname="MachineSSHCertExpiringSoon"'' ];
            equal = [ "host" ];
          }
        ];
        receivers = [
          {
            name = "discord";
            discord_configs = [
              {
                webhook_url = "$DISCORD_WEBHOOK_URL";
                send_resolved = true;
              }
            ];
          }
          {
            name = "betterstack";
            webhook_configs = [
              {
                url = "$BETTERSTACK_WEBHOOK_URL";
                send_resolved = true;
              }
            ];
          }
        ];
      };
    };

    systemd-nix =
      { systemd, ... }:
      {
        dropIns = {
          "alertmanager.service".openbao.Unit = {
            After = [ "openbao-agent.service" ];
            ConditionPathExists = envFile;
          };
          "vmalert-main.service".deps.Unit = {
            After = [
              "victoriametrics.service"
              "alertmanager.service"
            ];
            Wants = [
              "victoriametrics.service"
              "alertmanager.service"
            ];
          };
          "vmalert-logs.service" = lib.mkIf config.services.victorialogs.enable {
            deps.Unit = {
              After = [
                "victorialogs.service"
                "victoriametrics.service"
                "alertmanager.service"
              ];
              Wants = [
                "victorialogs.service"
                "victoriametrics.service"
                "alertmanager.service"
              ];
            };
          };
        };

        units = lib.mkIf cfg.enableHeartbeat {
          "monitoring-heartbeat.service" = {
            Unit = {
              Description = "ping Better Stack dead-man's-switch heartbeat while monitoring is healthy";
              After = [
                "network-online.target"
                "openbao-agent.service"
              ];
              Wants = [ "network-online.target" ];
              ConditionPathExists = heartbeatFile;
            };
            Service = {
              Type = "oneshot";
              ExecStart = systemd.script {
                inherit pkgs;
                name = "monitoring-heartbeat";
                runtimeInputs = [
                  config.systemd.package
                  pkgs.curl
                ];
                text = ''
                  systemctl is-active --quiet victoriametrics.service vmalert-main.service alertmanager.service${
                    lib.optionalString config.rv32ima.services.victoriaLogs.enable
                      " victorialogs.service vmalert-logs.service vmauth-vlogs-ingest.service"
                  }
                  url=$(<${heartbeatFile})
                  curl -fsS --max-time 10 "$url" >/dev/null
                '';
              };
            };
          };

          "monitoring-heartbeat.timer" = {
            Unit.Description = "Periodic Better Stack monitoring heartbeat";
            Timer = {
              OnBootSec = "2min";
              OnUnitActiveSec = "5min";
            };
            Install.WantedBy = [ "timers.target" ];
          };
        };
      };

    services.vmalert.instances.main = {
      enable = true;
      settings = {
        "datasource.url" = "http://127.0.0.1:8428";
        "notifier.url" = [ "http://127.0.0.1:9093" ];
        # vmalert automatically appends /api/v1/write
        "remoteWrite.url" = "http://127.0.0.1:8428";
        "remoteRead.url" = "http://127.0.0.1:8428";
        "external.url" = "https://grafana.tail09d5b.ts.net";
        "httpListenAddr" = "127.0.0.1:8880";
        "evaluationInterval" = "30s";
      };
      rules = import ./rules.nix;
    };

    services.vmalert.instances.logs = lib.mkIf config.services.victorialogs.enable {
      enable = true;
      settings = {
        "datasource.url" = "http://127.0.0.1:9428";
        "notifier.url" = [ "http://127.0.0.1:9093" ];
        "remoteWrite.url" = "http://127.0.0.1:8428";
        "remoteRead.url" = "http://127.0.0.1:8428";
        "external.url" = "https://grafana.tail09d5b.ts.net";
        "httpListenAddr" = "127.0.0.1:8881";
        "evaluationInterval" = "1m";
      };
      rules = import ./log-rules.nix;
    };
  };
}
