{
  config,
  lib,
  ...
}:
let
  cfg = config.rv32ima.services.sonarr;
in
{
  options.rv32ima.services.sonarr = {
    enable = lib.mkEnableOption "Sonarr TV manager";
    tailscaleService = lib.mkOption {
      type = lib.types.str;
      default = "sonarr";
      description = "Tailscale service name to expose Sonarr under.";
    };
  };

  config = lib.mkIf cfg.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/sonarr/.config/NzbDrone;
        mode = "0770";
        owner = "sonarr";
        group = "sonarr";
      }
    ];

    services.sonarr.enable = true;
    rv32ima.machine.tailscale.services.${cfg.tailscaleService} = {
      targetUnit = "sonarr.service";
      port = 8989;
    };
  };
}
