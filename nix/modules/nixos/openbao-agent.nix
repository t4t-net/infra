{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  cfg = config.rv32ima.secrets;
  fqdn = "${config.networking.hostName}.${config.networking.domain}";
  certDir = "/var/lib/acme/${fqdn}";
  secretsDir = "${cfg.stateDir}/secrets";

  mkPostRender =
    name: tmpl:
    let
      reloadCmds = map (
        u: "${pkgs.systemd}/bin/systemctl try-reload-or-restart ${lib.escapeShellArg u}"
      ) tmpl.reloadUnits;
      restartCmds = map (
        u: "${pkgs.systemd}/bin/systemctl try-restart ${lib.escapeShellArg u}"
      ) tmpl.restartUnits;
    in
    pkgs.writeShellScript "openbao-agent-post-${lib.strings.sanitizeDerivationName name}" (
      lib.concatStringsSep "\n" (
        [
          "set -euo pipefail"
          "${pkgs.coreutils}/bin/chmod 0711 ${lib.escapeShellArg cfg.stateDir} ${lib.escapeShellArg secretsDir}"
          ''
            d="$(${pkgs.coreutils}/bin/dirname ${lib.escapeShellArg tmpl.path})"
            while [ "$d" != ${lib.escapeShellArg secretsDir} ] && [ "$d" != "/" ]; do
              ${pkgs.coreutils}/bin/chmod 0711 "$d"
              d="$(${pkgs.coreutils}/bin/dirname "$d")"
            done
          ''
          "${pkgs.coreutils}/bin/chown ${lib.escapeShellArg "${tmpl.owner}:${tmpl.group}"} ${lib.escapeShellArg tmpl.path}"
          "${pkgs.coreutils}/bin/chmod ${lib.escapeShellArg tmpl.mode} ${lib.escapeShellArg tmpl.path}"
        ]
        ++ reloadCmds
        ++ restartCmds
      )
    );

  agentConfig = {
    vault = {
      address = cfg.address;
      ca_cert = "${cfg.caCert}";
      client_cert = "${certDir}/fullchain.pem";
      client_key = "${certDir}/key.pem";
    };

    auto_auth = {
      method = [
        {
          type = "cert";
          mount_path = "auth/cert";
          config = {
            name = cfg.certRole;
            client_cert = "${certDir}/fullchain.pem";
            client_key = "${certDir}/key.pem";
            ca_cert = "${cfg.caCert}";
            reload = true;
          };
        }
      ];
    };

    # keep retrying in th background if bao is unreachable on boot, leaving persisted
    # rendered files intact so services still start cleanly offline
    template_config = {
      static_secret_render_interval = cfg.renderInterval;
      exit_on_retry_failure = false;
    };

    template = lib.mapAttrsToList (name: tmpl: {
      contents = tmpl.contents;
      destination = tmpl.path;
      perms = tmpl.mode;
      create_dest_dirs = true;
      exec = {
        command = [ "${mkPostRender name tmpl}" ];
      };
    }) cfg.templates;
  };

  agentConfigFile = (pkgs.formats.json { }).generate "openbao-agent.json" agentConfig;
in
{
  options.rv32ima.secrets = {
    enable = lib.mkEnableOption "OpenBao Agent secret rendering with persisted offline cache";

    address = lib.mkOption {
      type = lib.types.str;
      default = "https://secrets.t4t.net";
      description = "OpenBao server URL";
    };

    caCert = lib.mkOption {
      type = lib.types.path;
      default = ../../../certificates/root-ca.crt;
      description = "CA certificate used to verify the OpenBao server";
    };

    certRole = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      description = "OpenBao auth/cert role name to authenticate against";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/openbao-agent";
      description = "Persisted directory where rendered templates live so boots survive OpenBao downtime";
    };

    renderInterval = lib.mkOption {
      type = lib.types.str;
      default = "5m";
      description = "How often OpenBao Agent polls static KV secrets for rotation";
    };

    templates = lib.mkOption {
      default = { };
      description = "OpenBao Agent templates rendered to persisted files on disk";
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            options = {
              contents = lib.mkOption {
                type = lib.types.str;
                description = "Go template content rendered by OpenBao Agent";
              };
              path = lib.mkOption {
                type = lib.types.str;
                default = "${secretsDir}/${name}";
                description = "Destination path for the rendered secret file";
              };
              owner = lib.mkOption {
                type = lib.types.str;
                default = "root";
              };
              group = lib.mkOption {
                type = lib.types.str;
                default = "root";
              };
              mode = lib.mkOption {
                type = lib.types.str;
                default = "0400";
              };
              reloadUnits = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                description = "Systemd units to try-reload-or-restart when this template changes";
              };
              restartUnits = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                description = "Systemd units to try-restart when this template changes";
              };
            };
          }
        )
      );
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (lib.optionalAttrs (options ? rv32ima && options.rv32ima ? machine && options.rv32ima.machine ? impermanence) {
        rv32ima.machine.impermanence.extraPersistDirectories = [
          {
            path = /. + cfg.stateDir;
            mode = "0711";
            owner = "root";
            group = "root";
          }
        ];
      })
      {
        systemd.tmpfiles.rules = [
          "d ${cfg.stateDir} 0711 root root -"
          "d ${secretsDir} 0711 root root -"
        ];

        systemd.services.openbao-agent = {
          description = "OpenBao Agent (persisted secret renderer)";
          wantedBy = [ "multi-user.target" ];
          after = [
            "network-online.target"
            "tailscaled.service"
            "acme-${fqdn}.service"
          ];
          wants = [
            "network-online.target"
            "tailscaled.service"
          ];
          path = [
            pkgs.bash
            pkgs.coreutils
          ];
          environment = {
            HOME = cfg.stateDir;
          };
          restartTriggers = [ agentConfigFile ];
          serviceConfig = {
            ExecStart = "${pkgs.openbao}/bin/bao agent -config=${agentConfigFile}";
            Restart = "always";
            RestartSec = "10s";
            UMask = "0077";
          };
        };
      }
    ]
  );
}
