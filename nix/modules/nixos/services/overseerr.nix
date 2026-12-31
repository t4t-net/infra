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
    services.seerr = {
      enable = true;
      # Keep Overseerr's existing state dir across the Overseerr -> Seerr migration in 26.11
      configDir = "/var/lib/overseerr";
    };
    systemd.services.seerr.environment.HOST = "127.0.0.1";
    systemd.services.seerr.serviceConfig.StateDirectory = lib.mkForce "overseerr";
    rv32ima.machine.tailscale.services.${cfg.tailscaleService} = {
      targetUnit = "seerr.service";
      port = 5055;
    };
  };
}
