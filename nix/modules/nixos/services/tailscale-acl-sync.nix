{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  cfg = config.rv32ima.services.tailscaleAclSync;
  baseSecret = "tailscale-acl-sync/base-policy.hujson";
  oauthSecret = "tailscale-acl-sync/oauth.env";
  basePolicyPath = config.rv32ima.secrets.templates.${baseSecret}.path;
  oauthEnvPath = config.rv32ima.secrets.templates.${oauthSecret}.path;
  desiredFile = (pkgs.formats.json { }).generate "tailscale-desired.json" cfg.desiredState;
in
{
  options.rv32ima.services.tailscaleAclSync = {
    enable = lib.mkEnableOption "reconciling Tailscale ACLs and device tags from OpenBao + NixOS";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.rv32ima.tailscale-acl-sync;
      defaultText = lib.literalExpression "pkgs.rv32ima.tailscale-acl-sync";
      description = "The tailscale-acl-sync binary package.";
    };

    secretPath = lib.mkOption {
      type = lib.types.str;
      default = "kv/data/${config.networking.fqdn}/tailscale-acl";
      description = "OpenBao KV v2 data path holding `policy` (HuJSON), `oauth_client_id`, and `oauth_client_secret`.";
    };

    tailnet = lib.mkOption {
      type = lib.types.str;
      default = "-";
      description = "Tailnet name, or '-' to use the OAuth client's tailnet.";
    };

    dryRun = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Validate and log diffs without applying changes to Tailscale.";
    };

    skipTags = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Skip reconciling Tailscale device tags.";
    };

    desiredState = lib.mkOption {
      type = lib.types.attrs;
      default = self.lib.tailscaleDesired;
      defaultText = lib.literalExpression "self.lib.tailscaleDesired";
      description = "Aggregated NixOS fleet Tailscale policy + deviceTags.";
    };
  };

  config = lib.mkIf cfg.enable {
    rv32ima.secrets.templates.${baseSecret} = {
      contents = ''{{- with secret "${cfg.secretPath}" -}}{{ .Data.data.policy }}{{- end -}}'';
      restartUnits = [ "tailscale-acl-sync.service" ];
    };

    rv32ima.secrets.templates.${oauthSecret} = {
      contents = ''
        {{- with secret "${cfg.secretPath}" -}}
        TS_OAUTH_CLIENT_ID={{ .Data.data.oauth_client_id }}
        TS_OAUTH_CLIENT_SECRET={{ .Data.data.oauth_client_secret }}
        {{- end -}}
      '';
      restartUnits = [ "tailscale-acl-sync.service" ];
    };

    systemd-nix =
      { systemd, ... }:
      {
        units."tailscale-acl-sync.service" = {
          Unit = {
            Description = "Reconcile Tailscale ACLs and device tags from OpenBao + NixOS";
            After = [
              "network-online.target"
              "tailscaled.service"
              "openbao-agent.service"
            ];
            Wants = [
              "network-online.target"
              "tailscaled.service"
            ];
            # RemainAfterExit keeps the unit active so switch-to-configuration re-runs it
            # whenever desiredFile changes; openbao-agent restarts it when Bao secrets change.
            X-Restart-Triggers = "${desiredFile}";
            ConditionPathExists = [
              basePolicyPath
              oauthEnvPath
            ];
          };
          Service = {
            Type = "oneshot";
            RemainAfterExit = true;
            EnvironmentFile = oauthEnvPath;
            ExecStart = systemd.exec (
              [
                (lib.getExe cfg.package)
                "--base=${basePolicyPath}"
                "--desired=${desiredFile}"
                "--tailnet=${cfg.tailnet}"
              ]
              ++ lib.optional cfg.dryRun "--dry-run"
              ++ lib.optional cfg.skipTags "--skip-tags"
            );
          };
          Install.WantedBy = [ "multi-user.target" ];
        };
      };
  };
}
