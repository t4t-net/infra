{
  config,
  self,
  ...
}:
# iris th foxgirl!! a hermes agent reachable from discord, so everything she reads is untrusted.
# she gets as little of th fleet as possible: no users/root (that decrypts th shared root password
# hash), no users/ellie, no machine-certificate, no home-manager or dotfiles
{
  imports = [
    self.nixosModules.digitalocean-image

    ./network.nix
  ];

  config = {
    rv32ima.profiles.droplet.enable = true;

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "9bca2bf7";

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [ "tag:iris" ];
      policy = {
        tagOwners."tag:iris" = [ "autogroup:admin" ];
        # iris reads untrusted discord input, so she gets llm inference, bao, nd zoomies nd nothing else
        grants = [
          {
            src = [ "tag:iris" ];
            dst = [ "tag:llm" ];
            ip = [ "tcp:443" ];
          }
          {
            src = [ "tag:iris" ];
            dst = [ "tag:zoomies" ];
            ip = [ "tcp:443" ];
          }
        ];
        tests = [
          {
            src = "tag:iris";
            accept = [
              "tag:llm:443"
              "tag:zoomies:443"
            ];
            deny = [
              "experimental-skin:22"
              "experimental-skin:9100"
              "100.94.133.98:22" # peer2peer
              "100.115.168.56:22" # psychoboost
              "100.122.142.89:443" # pawpatch
              "100.93.234.52:22" # cert-authority
              "100.78.41.86:9100" # ghostholding
              "100.91.104.17:22" # infohazard
              "tag:bao:8201"
              "tag:monitoring:22"
              "tag:monitoring:9100"
              "tag:monitoring:3000"
              "tag:monitoring:8427"
              "tag:idp:22"
              "tag:idp:443"
              "tag:media-services:443"
              "tag:pod4:3000"
            ];
          }
        ];
      };
    };
    rv32ima.secrets.authMethod = "approle";

    rv32ima.services = {
      hermesAgent.enable = true;
      anthropicProxy.enable = true;
      hevyMcp.enable = true;
      ynabMcp.enable = true;
    };

    # her own webhook, cuz th shared one is th fleet's nd she shouldnt hold any fleet secrets
    rv32ima.machine.hydraDeploy.discord.secretPath = "kv/data/${config.networking.fqdn}/hydra-deploy";

    users.users.root.openssh = {
      authorizedPrincipals = [
        "ellie"
        "me@ellie.fm"
      ];
      authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGPUAs4RQBUriBrp7rv2cepCve5eIo6uqFfgs7oPqV9Q" # 1Password -> 'Primary SSH key'
      ];
    };
  };
}
