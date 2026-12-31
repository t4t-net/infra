{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.rv32ima.secrets;
  certCfg = config.rv32ima.machine.certificate;
  certFile = certCfg.certFile;
  keyFile = certCfg.keyFile;
  readyTarget = certCfg.readyTarget;
  secretsDir = "${cfg.stateDir}/secrets";

  # On impermanent hosts (bare-metal ZFS rollback + microvms), /persist is mounted in initrd
  # (neededForBoot = true) while the bind mount for stateDir happens later under systemd.
  # Pointing hashedPasswordFile at the /persist backing path lets stage-2 activationScripts.users
  # populate /etc/shadow immediately on boot (even offline or in emergency mode).
  stateDirMount = config.fileSystems.${cfg.stateDir} or null;
  bootSecretsDir =
    if
      stateDirMount != null
      && (config.fileSystems."/persist".neededForBoot or false)
      && lib.hasPrefix "/persist/" (toString stateDirMount.device)
    then
      "${toString stateDirMount.device}/secrets"
    else
      secretsDir;

  sharedPasswordViolations = lib.mapAttrsToList (
    user: pw: "userPasswords.${user}.secretPath (${pw.secretPath})"
  ) (lib.filterAttrs (_: pw: lib.hasPrefix "kv/data/shared/" pw.secretPath) cfg.userPasswords);

  sharedTemplateViolations = lib.mapAttrsToList (
    name: _: "templates.${name} (references kv/data/shared/*)"
  ) (lib.filterAttrs (_: tmpl: lib.hasInfix "kv/data/shared/" tmpl.contents) cfg.templates);

  sharedDiscordViolations = lib.optionals (
    (config.rv32ima.machine.hydraDeploy.enable or false)
    && (config.rv32ima.machine.hydraDeploy.discord.enable or false)
    && (lib.hasPrefix "kv/data/shared/" config.rv32ima.machine.hydraDeploy.discord.secretPath)
  ) [ "hydraDeploy.discord.secretPath (${config.rv32ima.machine.hydraDeploy.discord.secretPath})" ];

  sharedSecretViolations =
    sharedPasswordViolations ++ sharedTemplateViolations ++ sharedDiscordViolations;

  # Serialized with flock so concurrent OpenBao template renders (root/ellie/chloe all reading
  # kv/data/shared/users at once) never collide on /etc/shadow's lock and silently drop updates.
  syncUserPasswords = pkgs.writeShellScript "sync-user-passwords" ''
    set -euo pipefail
    exec 9>/run/sync-user-passwords.lock
    ${pkgs.util-linux}/bin/flock 9

    input=""
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        user: _:
        let
          pwPath = "${secretsDir}/users/${user}/password";
        in
        ''
          if [ -s ${lib.escapeShellArg pwPath} ]; then
            hash="$(${pkgs.coreutils}/bin/head -n 1 ${lib.escapeShellArg pwPath} | ${pkgs.coreutils}/bin/tr -d '\r\n')"
            if [[ "$hash" == \$* ]]; then
              input+=${lib.escapeShellArg "${user}:"}"$hash"$'\n'
            else
              echo "sync-user-passwords: skipping ${user}: invalid hash in ${pwPath}" >&2
            fi
          fi
        ''
      ) cfg.userPasswords
    )}

    if [ -n "$input" ]; then
      printf '%s' "$input" | ${pkgs.shadow}/bin/chpasswd -e
    fi
  '';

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
            tmpl_path=${lib.escapeShellArg tmpl.path}
            secrets_dir=${lib.escapeShellArg secretsDir}
            if [[ "$tmpl_path" == "$secrets_dir"/* && "$tmpl_path" != *"/../"* ]]; then
              d="$(${pkgs.coreutils}/bin/dirname "$tmpl_path")"
              while [ "$d" != "$secrets_dir" ] && [ "$d" != "/" ]; do
                ${pkgs.coreutils}/bin/chmod 0711 "$d"
                d="$(${pkgs.coreutils}/bin/dirname "$d")"
              done
            fi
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
    # Only auto_auth needs mTLS (and it reloads the cert); template requests authenticate
    # via the agent's X-Vault-Token, so a static top-level client cert goes stale after 48h.
    vault = {
      address = cfg.address;
      ca_cert = "${cfg.caCert}";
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
      type = lib.types.oneOf [
        lib.types.path
        lib.types.package
      ];
      default = ../../../certificates/root-ca-pqc.crt;
      description = "CA certificate (or PEM bundle) used to verify the OpenBao server";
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

    allowSharedSecrets = lib.mkOption {
      type = lib.types.bool;
      default = cfg.authMethod == "cert";
      description = "Whether this host is permitted to read kv/data/shared/* secrets in OpenBao. Defaults to true for cert-auth fleet hosts and false for untrusted approle hosts.";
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

    userPasswords = lib.mkOption {
      default = { };
      description = "Users whose hashed passwords are rendered from OpenBao and synced into /etc/shadow";
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            options = {
              secretPath = lib.mkOption {
                type = lib.types.str;
                default = "kv/data/shared/users";
                description = "OpenBao KV v2 data path containing the user's password hash";
              };
              key = lib.mkOption {
                type = lib.types.str;
                default = "${name}_password";
                description = "Field name within the OpenBao secret";
              };
            };
          }
        )
      );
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

  config = lib.mkIf cfg.enable {
    rv32ima.secrets.templates = lib.mapAttrs' (
      user: pw:
      lib.nameValuePair "users/${user}/password" {
        contents = ''{{- with secret "${pw.secretPath}" -}}{{ .Data.data.${pw.key} }}{{- end -}}'';
        postCommands = [ "${syncUserPasswords}" ];
      }
    ) cfg.userPasswords;

    users.users = lib.mapAttrs (user: _: {
      hashedPasswordFile = "${bootSecretsDir}/users/${user}/password";
    }) cfg.userPasswords;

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

    assertions = [
      {
        assertion = cfg.authMethod != "cert" || certCfg.enable;
        message = "rv32ima.secrets with authMethod = \"cert\" requires rv32ima.machine.certificate.enable = true";
      }
      {
        assertion = !(cfg.enable && !cfg.allowSharedSecrets) || sharedSecretViolations == [ ];
        message = "rv32ima.secrets.allowSharedSecrets = false on host '${config.networking.hostName}' forbids kv/data/shared/* secrets, but found: ${
          lib.concatStringsSep ", " sharedSecretViolations
        }";
      }
    ];

        systemd.tmpfiles.rules = [
          "d ${cfg.stateDir} 0711 root root -"
          "d ${secretsDir} 0711 root root -"
        ]
        ++ lib.optionals (cfg.authMethod == "approle") [
          "z /etc/openbao-agent 0700 root root -"
          "z ${cfg.roleIdFile} 0600 root root -"
          "z ${cfg.secretIdFile} 0600 root root -"
        ];

        systemd-nix.units."openbao-agent.service" = {
          Unit = {
            Description = "OpenBao Agent (persisted secret renderer)";
            After = [
              "network-online.target"
              "tailscaled.service"
            ]
            ++ lib.optionals (cfg.authMethod == "cert") [
              "certd.service"
              readyTarget
            ];
            Wants = [
              "network-online.target"
              "tailscaled.service"
            ]
            ++ lib.optional (cfg.authMethod == "cert") "certd.service";
            X-Restart-Triggers = "${agentConfigFile}";
          }
          // lib.optionalAttrs (cfg.authMethod == "cert") {
            ConditionPathExists = [
              certFile
              keyFile
            ];
          };
          Service = {
            Environment = {
              HOME = cfg.stateDir;
              PATH = lib.makeBinPath [
                pkgs.bash
                pkgs.coreutils
              ];
            }
            // lib.optionalAttrs (cfg.proxy != null) {
              HTTPS_PROXY = cfg.proxy;
            };
            ExecStart = "${pkgs.openbao}/bin/bao agent -config=${agentConfigFile}";
            Restart = "always";
            RestartSec = "10s";
            UMask = "0077";
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            LockPersonality = true;
          };
          Install.WantedBy =
            if cfg.authMethod == "cert" then
              [ readyTarget ]
            else
              [ "multi-user.target" ];
        };

        systemd-nix.units."sync-user-passwords.service" = lib.mkIf (cfg.userPasswords != { }) {
          Unit = {
            Description = "Sync persisted user password hashes into /etc/shadow";
            After = [ "local-fs.target" ];
            Before = [
              "systemd-user-sessions.service"
              "getty.target"
              "sshd.service"
            ];
          };
          Service = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${syncUserPasswords}";
          };
          Install.WantedBy = [ "multi-user.target" ];
        };
  };
}
