{
  config,
  lib,
  ...
}:
let
  cfg = config.rv32ima.services.lidarr;
in
{
  options.rv32ima.services.lidarr = {
    enable = lib.mkEnableOption "Lidarr music manager";
    tailscaleService = lib.mkOption {
      type = lib.types.str;
      default = "lidarr";
      description = "Tailscale service name to expose Lidarr under.";
    };
  };

  config = lib.mkIf cfg.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/lidarr/.config/Lidarr;
        mode = "0770";
        owner = "lidarr";
        group = "lidarr";
      }
    ];

    services.lidarr = {
      enable = true;
      settings.server.bindaddress = "127.0.0.1";
    };
    rv32ima.machine.tailscale.services.${cfg.tailscaleService} = {
      targetUnit = "lidarr.service";
      port = 8686;
    };
  };
}
