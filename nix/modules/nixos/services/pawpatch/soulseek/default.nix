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
            served to u with love from pawpatch

            TWO TRANS PEOPLE PEED HERE!!!
          '';
          upload_slots = 128;
        };
        shares.directories = [
          "/media/music"
        ];
        directories = {
          downloads = "/media/downloads/slskd/complete";
          incomplete = "/media/downloads/slskd/incomplete";
        };
        chat.enabled = true;
        alerts = {
          hostname = config.networking.hostName;
          discord_webhook_url_file = config.rv32ima.secrets.templates."pawsoul/discord-webhook-url".path;
        };
      };
    };

    users.groups.pawsoul.members = [
      "lidarr"
    ];

    rv32ima.machine.tailscale.services.pawpatch-slskd = {
      targetUnit = "pawsoul.service";
      port = 5030;
    };
  };
}
