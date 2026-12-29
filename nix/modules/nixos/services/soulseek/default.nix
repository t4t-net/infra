{ inputs, config, lib, ... }:
{
  imports = [
    inputs.pawsoul.nixosModules.pawsoul
  ];

  config = {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/pawsoul;
        mode = "0700";
        owner = "pawsoul";
        group = "pawsoul";
      }
    ];

    rv32ima.secrets.templates."soulseek/environment" = {
      contents = ''{{- with secret "kv/data/${config.networking.hostName}/soulseek" -}}{{ .Data.data.environment }}{{- end -}}'';
      restartUnits = [ "pawsoul.service" ];
    };

    rv32ima.secrets.templates."pawsoul/discord-webhook-url" = {
      contents = ''{{- with secret "kv/data/${config.networking.hostName}/soulseek" -}}{{ .Data.data.discord_webhook_url }}{{- end -}}'';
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
          description = ''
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
          picture_file = "${./picture.jpg}";
          upload_slots = 128;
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
      };
    };

    users.groups.pawsoul.members = [
      "lidarr"
    ];

    rv32ima.machine.tailscale.services.slskd = {
      targetUnit = "pawsoul.service";
      port = 5030;
    };
  };
}
