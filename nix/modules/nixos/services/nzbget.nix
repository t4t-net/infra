{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.rv32ima.services.nzbget;
in
{
  options.rv32ima.services.nzbget = {
    enable = lib.mkEnableOption "NZBGet Usenet downloader";
    tailscaleService = lib.mkOption {
      type = lib.types.str;
      default = "nzbget";
      description = "Tailscale service name to expose NZBGet under.";
    };
    settings = lib.mkOption {
      type = lib.types.attrs;
      default = {
        MainDir = "/media/downloads/nzbget";
        ControlIP = "127.0.0.1";
        "Category5.Name" = "Prowlarr";
        "UnrarCmd" = "${pkgs.unrar}/bin/unrar";
        "SevenZipCmd" = "${pkgs.p7zip}/bin/7z";
      };
      description = "Extra settings passed to services.nzbget.settings.";
    };
  };

  config = lib.mkIf cfg.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/nzbget;
        mode = "0770";
        owner = "nzbget";
        group = "nzbget";
      }
    ];

    services.nzbget.enable = true;
    services.nzbget.settings = cfg.settings // {
      ControlIP = "127.0.0.1";
    };

    rv32ima.machine.tailscale.services.${cfg.tailscaleService} = {
      targetUnit = "nzbget.service";
      port = 6789;
    };
  };
}
