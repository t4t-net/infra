{
  config,
  lib,
  pkgs,
  ...
}:
{
  options.rv32ima.services.plex.enable = lib.mkEnableOption "Plex Media Server";

  config = lib.mkIf config.rv32ima.services.plex.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/plex;
        mode = "0770";
        owner = "plex";
        group = "plex";
      }
    ];
    services.plex.enable = true;
    services.plex.openFirewall = false;
    networking.firewall.allowedTCPPorts = [ 32400 ];
    services.plex.dataDir = "/var/lib/plex";
    services.plex.package = pkgs.unstable.plex;
  };
}
