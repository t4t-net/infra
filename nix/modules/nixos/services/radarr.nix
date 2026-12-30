{
  config,
  lib,
  ...
}:
let
  cfg = config.rv32ima.services.radarr;
in
{
  options.rv32ima.services.radarr = {
    enable = lib.mkEnableOption "Radarr movie manager";
    tailscaleService = lib.mkOption {
      type = lib.types.str;
      default = "radarr";
      description = "Tailscale service name to expose Radarr under.";
    };
  };

  config = lib.mkIf cfg.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/radarr/.config/Radarr;
        mode = "0770";
        owner = "radarr";
        group = "radarr";
      }
    ];

    services.radarr.enable = true;
    rv32ima.machine.tailscale.services.${cfg.tailscaleService} = {
      targetUnit = "radarr.service";
      port = 7878;
    };
  };
}
