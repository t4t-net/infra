{
  config,
  lib,
  ...
}:
let
  cfg = config.rv32ima.services.prowlarr;
in
{
  options.rv32ima.services.prowlarr = {
    enable = lib.mkEnableOption "Prowlarr indexer manager";
    tailscaleService = lib.mkOption {
      type = lib.types.str;
      default = "prowlarr";
      description = "Tailscale service name to expose Prowlarr under.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.prowlarr = {
      enable = true;
      settings.server.bindaddress = "127.0.0.1";
    };
    rv32ima.machine.tailscale.services.${cfg.tailscaleService} = {
      targetUnit = "prowlarr.service";
      port = 9696;
    };
  };
}
