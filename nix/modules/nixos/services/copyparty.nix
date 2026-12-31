{
  inputs,
  config,
  lib,
  ...
}:
let
  cfg = config.rv32ima.services.copyparty;
in
{
  imports = [
    inputs.copyparty.nixosModules.default
  ];

  options.rv32ima.services.copyparty = {
    enable = lib.mkEnableOption "Copyparty file server";
    tailscaleService = lib.mkOption {
      type = lib.types.str;
      default = "copyparty";
      description = "Tailscale service name to expose Copyparty under.";
    };
    extraSettings = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = "Additional settings merged into services.copyparty.settings.";
    };
    volumes = lib.mkOption {
      type = lib.types.attrs;
      default = {
        "/music" = {
          path = "/media/music";
          access = {
            r = "*";
            rwmd = [ "me@ellie.fm" ];
          };
        };
        "/dropbox" = {
          path = "/media/downloads/copyparty";
          access = {
            wG = "*";
            rwmd = [ "me@ellie.fm" ];
          };
          flags = {
            e2d = true;
            d2t = true;
            fk = 4;
            chmod_f = "644";
            chmod_d = "755";
          };
        };
      };
      description = "Volumes exposed by Copyparty.";
    };
  };

  config = lib.mkIf cfg.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/copyparty;
        mode = "0700";
        owner = "copyparty";
        group = "copyparty";
      }
    ];

    systemd.tmpfiles.rules = [
      "d /var/cache/copyparty 0700 copyparty copyparty -"
    ];

    services.copyparty.enable = true;
    services.copyparty.settings = {
      e2dsa = true;
      e2ts = true;
      ansi = true;

      i = "127.0.0.1";
      "no-reload" = true;
      hist = "/var/cache/copyparty";

      rproxy = 1;
      idp-h-usr = "Tailscale-User-Login";
      xff-hdr = "x-forwarded-for";
      xf-host = "${cfg.tailscaleService}.tail09d5b.ts.net";
    } // cfg.extraSettings;

    services.copyparty.volumes = cfg.volumes;

    rv32ima.machine.tailscale.services.${cfg.tailscaleService} = {
      targetUnit = "copyparty.service";
      port = 3923;
    };
  };
}
