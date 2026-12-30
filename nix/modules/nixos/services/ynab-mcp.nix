{
  config,
  lib,
  pkgs,
  ...
}:
let
  port = 3740;
in
{
  options.rv32ima.services.ynabMcp.enable = lib.mkEnableOption "read-only YNAB MCP server for iris";

  config = lib.mkIf config.rv32ima.services.ynabMcp.enable {
    # not in hermes/env, cuz thats readable from her container
    rv32ima.secrets.templates."ynab-mcp/env" = {
      contents = ''
        {{- with secret "kv/data/${config.networking.fqdn}/ynab-mcp" -}}
        YNAB_CLIENT_ID={{ .Data.data.client_id }}
        YNAB_CLIENT_SECRET={{ .Data.data.client_secret }}
        {{- end -}}
      '';
      restartUnits = [ "ynab-mcp.service" ];
    };

    # same shape as hevy-mcp: on th host, loopback, no bearer token. th grant is read-only at ynab's
    # end, so even th tokens leaking would only leak reads
    systemd-nix.units."ynab-mcp.service" = {
      Unit = {
        Description = "read-only ynab mcp server 4 iris";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
        Before = [ "hermes-agent.service" ];
      };
      Service = {
        Environment = {
          # also wat ynab_auth_finish checks a new grant against, so a code from some other account
          # cant swap her budget out
          YNAB_PLAN_ID = "ec9354a8-6402-409b-9b27-667d0c119ac3";
          # has 2 match th oauth app, nd bootstrap.sh's default
          YNAB_REDIRECT_URI = "urn:ietf:wg:oauth:2.0:oob";
        };
        ExecStart = "${lib.getExe pkgs.rv32ima.ynab-mcp} --host 127.0.0.1 --port ${toString port}";
        EnvironmentFile = config.rv32ima.secrets.templates."ynab-mcp/env".path;
        Restart = "on-failure";
        DynamicUser = true;
        StateDirectory = "ynab-mcp";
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
      Install.WantedBy = [ "multi-user.target" ];
    };

    services.hermes-agent.mcpServers.ynab = {
      url = "http://127.0.0.1:${toString port}/mcp";
      tools.include = [
        "list_plans"
        "get_accounts"
        "get_month"
        "list_months"
        "find_payees"
        "get_transactions"
        "get_scheduled_transactions"
        "ynab_auth_start"
        "ynab_auth_finish"
      ];
    };
  };
}
