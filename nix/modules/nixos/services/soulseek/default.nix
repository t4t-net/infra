{
  inputs,
  config,
  lib,
  ...
}:
let
  cfg = config.rv32ima.services.soulseek;
in
{
  imports = [
    inputs.pawsoul.nixosModules.pawsoul
  ];

  options.rv32ima.services.soulseek = {
    enable = lib.mkEnableOption "pawsoul Soulseek client";
    tailscaleService = lib.mkOption {
      type = lib.types.str;
      default = "slskd";
      description = "Tailscale service name to expose pawsoul under.";
    };
    description = lib.mkOption {
      type = lib.types.str;
      default = ''
        A TRANS PERSON PEED HERE!!

        The Industrial Revolution and its consequences have been a disaster for the human race.
        They have greatly increased the life-expectancy of those of us who live in “advanced” countries,
        but they have destabilized society, have made life unfulfilling, have subjected human beings to indignities,
        have led to widespread psychological suffering (in the Third World to physical suffering as well) and have inflicted severe damage on the natural world.
        The continued development of technology will worsen the situation.
        It will certainly subject human beings to greater indignities and inflict greater damage on the natural world,
        it will probably lead to greater social disruption and psychological suffering,
        and it may lead to increased physical suffering even in “advanced” countries.

        catgirl infrastructure witch
        proud polyam anarchist tranny
        militant nixos user
        served off of AS395388 (t4t.net) with a dual 25GbE connection
        source is Bandcamp / Tidal / other Soulseek users

        !! this system is headless and unmonitored. chats will likely go ignored. email me at soulseek@t4t.net instead !!

        xoxo,
        kitty
      '';
      description = "Soulseek user info description.";
    };
    pictureFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = ./picture.jpg;
      description = "Optional Soulseek profile picture path.";
    };
    enableChat = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable Soulseek chat support.";
    };
  };

  config = lib.mkIf cfg.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/pawsoul;
        mode = "0700";
        owner = "pawsoul";
        group = "pawsoul";
      }
    ];

    rv32ima.secrets.templates."soulseek/environment" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/soulseek" -}}{{ .Data.data.environment }}{{- end -}}'';
      restartUnits = [ "pawsoul.service" ];
    };

    rv32ima.secrets.templates."pawsoul/discord-webhook-url" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/soulseek" -}}{{ .Data.data.discord_webhook_url }}{{- end -}}'';
      owner = "pawsoul";
      group = "pawsoul";
      restartUnits = [ "pawsoul.service" ];
    };

    services.pawsoul = {
      enable = true;
      openFirewall = true;
      environmentFile = config.rv32ima.secrets.templates."soulseek/environment".path;
      settings = {
        server.listen = "127.0.0.1:5030";
        soulseek = {
          description = cfg.description;
          upload_slots = 128;
        } // lib.optionalAttrs (cfg.pictureFile != null) {
          picture_file = "${cfg.pictureFile}";
        };
        shares.directories = [
          "/media/music"
        ];
        directories = {
          downloads = "/media/downloads/slskd/complete";
          incomplete = "/media/downloads/slskd/incomplete";
        };
        alerts = {
          hostname = config.networking.hostName;
          discord_webhook_url_file = config.rv32ima.secrets.templates."pawsoul/discord-webhook-url".path;
        };
      } // lib.optionalAttrs cfg.enableChat {
        chat.enabled = true;
      };
    };

    users.groups.pawsoul.members = [
      "lidarr"
    ];

    rv32ima.machine.tailscale.services.${cfg.tailscaleService} = {
      targetUnit = "pawsoul.service";
      port = 5030;
    };
  };
}
