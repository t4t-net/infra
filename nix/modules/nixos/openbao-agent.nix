{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  cfg = config.rv32ima.secrets;
  certCfg =
    if options ? rv32ima && options.rv32ima ? machine && options.rv32ima.machine ? certificate then
      config.rv32ima.machine.certificate
    else
      null;
  certFile = if certCfg != null then certCfg.certFile else "/var/lib/certd/fullchain.pem";
  keyFile = if certCfg != null then certCfg.keyFile else "/var/lib/certd/key.pem";
  readyTarget = if certCfg != null then certCfg.readyTarget else "certd-certificates-valid.target";
  secretsDir = "${cfg.stateDir}/secrets";

  mkPostRender =
    name: tmpl:
    let
      reloadCmds = map (
        u: "${pkgs.systemd}/bin/systemctl try-reload-or-restart ${lib.escapeShellArg u}"
      ) tmpl.reloadUnits;
      restartCmds = map (
        u:
        "${pkgs.systemd}/bin/systemctl reset-failed ${lib.escapeShellArg u} 2>/dev/null || true\n${pkgs.systemd}/bin/systemctl restart ${lib.escapeShellArg u}"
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
        ++ tmpl.postCommands
        ++ reloadCmds
        ++ restartCmds
      )
    );

  agentConfig = {
    vault =
      {
        address = cfg.address;
        ca_cert = "${cfg.caCert}";
      }
      // lib.optionalAttrs (cfg.authMethod == "cert") {
        client_cert = certFile;
        client_key = keyFile;
      };

    auto_auth = {
      method = [
        (
          if cfg.authMethod == "cert" then
            {
              type = "cert";
              mount_path = "auth/cert";
              config = {
                name = cfg.certRole;
                client_cert = certFile;
                client_key = keyFile;
                ca_cert = "${cfg.caCert}";
                reload = true;
              };
            }
          else
            {
              type = "approle";
              mount_path = "auth/approle";
              config = {
                role_id_file_path = cfg.roleIdFile;
                secret_id_file_path = cfg.secretIdFile;
                remove_secret_id_file_after_reading = false;
              };
            }
        )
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

    authMethod = lib.mkOption {
      type = lib.types.enum [
        "cert"
        "approle"
      ];
      default = "cert";
      description = "OpenBao auto_auth method (cert uses certd machine certificate; approle uses local role/secret id files)";
    };

    certRole = lib.mkOption {
      type = lib.types.str;
      default = "fleet";
      description = "OpenBao auth/cert role name to authenticate against";
    };

    roleIdFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/openbao-agent/role-id";
      description = "Path to local AppRole role_id file (when authMethod = \"approle\")";
    };

    secretIdFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/openbao-agent/secret-id";
      description = "Path to local AppRole secret_id file (when authMethod = \"approle\")";
    };

    proxy = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional HTTPS_PROXY for hosts reaching OpenBao through a userspace tailscale proxy";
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
              postCommands = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                description = "Extra shell commands to run as root after the template is rendered and chowned";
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
        rv32ima.machine.impermanence.extraPersistDirectories =
          [
            {
              path = /. + cfg.stateDir;
              mode = "0711";
              owner = "root";
              group = "root";
            }
          ]
          ++ lib.optional (cfg.authMethod == "approle") {
            path = /etc/openbao-agent;
            mode = "0700";
            owner = "root";
            group = "root";
          };
      })
      {
        assertions = [
          {
            assertion = cfg.authMethod != "cert" || (certCfg != null && certCfg.enable);
            message = "rv32ima.secrets with authMethod = \"cert\" requires nixos/machine-certificate";
          }
        ];

        systemd.tmpfiles.rules = [
          "d ${cfg.stateDir} 0711 root root -"
          "d ${secretsDir} 0711 root root -"
        ];

        systemd.services.openbao-agent = {
          description = "OpenBao Agent (persisted secret renderer)";
          wantedBy =
            if cfg.authMethod == "cert" then
              [ readyTarget ]
            else
              [ "multi-user.target" ];
          after = [
            "network-online.target"
            "tailscaled.service"
          ]
          ++ lib.optionals (cfg.authMethod == "cert") [
            "certd.service"
            readyTarget
          ];
          wants = [
            "network-online.target"
            "tailscaled.service"
          ]
          ++ lib.optional (cfg.authMethod == "cert") "certd.service";
          unitConfig = lib.mkIf (cfg.authMethod == "cert") {
            ConditionPathExists = [
              certFile
              keyFile
            ];
          };
          path = [
            pkgs.bash
            pkgs.coreutils
          ];
          environment = {
            HOME = cfg.stateDir;
          }
          // lib.optionalAttrs (cfg.proxy != null) {
            HTTPS_PROXY = cfg.proxy;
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
