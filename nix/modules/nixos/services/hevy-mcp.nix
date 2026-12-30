{
  config,
  lib,
  pkgs,
  ...
}:
let
  port = 3737;
in
{
  options.rv32ima.services.hevyMcp.enable = lib.mkEnableOption "read-only Hevy MCP server for iris";

  config = lib.mkIf config.rv32ima.services.hevyMcp.enable {
    # HEVY_API_KEY as a dotenv line. deliberately not in hermes/env, that lands in .env inside
    # hermes' state dir, nd th whole dir is mounted in th container she runs commands in
    rv32ima.secrets.templates."hevy-mcp/env" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/hevy-mcp" -}}{{ .Data.data.env }}{{- end -}}'';
      restartUnits = [ "hevy-mcp.service" ];
    };

    # on th host so th key stays out of th container. loopback w no bearer token, cuz th build has
    # no write tools nd a token would only end up in that same .env
    systemd-nix.units."hevy-mcp.service" = {
      Unit = {
        Description = "read-only hevy mcp server 4 iris";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
        Before = [ "hermes-agent.service" ];
      };
      Service = {
        Environment.HEVY_MCP_TELEMETRY = "0";
        ExecStart = "${lib.getExe pkgs.rv32ima.hevy-mcp} --transport http --host 127.0.0.1 --port ${toString port}";
        EnvironmentFile = config.rv32ima.secrets.templates."hevy-mcp/env".path;
        Restart = "on-failure";
        DynamicUser = true;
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

    # th server is already read-only, this is just th second layer. --network=host is wat lets th
    # container reach loopback
    services.hermes-agent.mcpServers.hevy = {
      url = "http://127.0.0.1:${toString port}/mcp";
      tools.include = [
        "get-training-summary"
        "get-workouts"
        "get-workout"
        "get-workout-events"
        "search-routines"
        "get-routines"
        "get-routine"
        "get-routine-folder"
        "get-exercise-template"
        "search-exercise-templates"
        "get-exercise-history"
        "get-body-measurements"
        "get-body-measurement"
      ];
    };
  };
}
