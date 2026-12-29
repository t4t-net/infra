{ inputs, config, lib, ... }:
{
  imports = [
    inputs.pawsoul.nixosModules.pawsoul
  ];

  config = {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/pawsoul;
        mode = "0770";
        owner = "pawsoul";
        group = "pawsoul";
      }
    ];

    sops.secrets."services/soulseek/environment" = {
      sopsFile = ./secrets.yaml;
    };

    sops.secrets."services/pawsoul/discord-webhook-url" = {
      key = "services/soularr/discord-webhook-url";
      sopsFile = ../soularr/secrets.yaml;
      owner = "pawsoul";
      group = "pawsoul";
    };

    services.pawsoul = {
      enable = true;
      openFirewall = true;
      environmentFile = config.sops.secrets."services/soulseek/environment".path;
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
          discord_webhook_url_file = config.sops.secrets."services/pawsoul/discord-webhook-url".path;
        };
      };
    };

    systemd.services.pawsoul.serviceConfig.UMask = lib.mkForce "000";

    users.groups.pawsoul.members = [
      "lidarr"
    ];

    rv32ima.machine.tailscale.services.pawpatch-slskd = {
      targetUnit = "pawsoul.service";
      port = 5030;
    };
  };
}
