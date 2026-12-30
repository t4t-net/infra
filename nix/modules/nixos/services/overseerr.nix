{
  config,
  lib,
  ...
}:
let
  cfg = config.rv32ima.services.overseerr;
in
{
  options.rv32ima.services.overseerr = {
    enable = lib.mkEnableOption "Overseerr media request manager";
    tailscaleService = lib.mkOption {
      type = lib.types.str;
      default = "overseerr";
      description = "Tailscale service name to expose Overseerr under.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.overseerr.enable = true;
    rv32ima.machine.tailscale.services.${cfg.tailscaleService} = {
      targetUnit = "overseerr.service";
      port = 5055;
    };
  };
}
