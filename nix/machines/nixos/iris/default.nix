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
    (self.lib.nixosModule "nixos/digitalocean-image")
    (self.lib.nixosModule "nixos/services/tailscale")
    (self.lib.nixosModule "nixos/services/hermes-agent")
    (self.lib.nixosModule "nixos/services/anthropic-proxy")
    (self.lib.nixosModule "nixos/services/hevy-mcp")
    (self.lib.nixosModule "nixos/services/ynab-mcp")

    ./network.nix
  ];

  config = {
    boot.initrd.availableKernelModules = [
      "ahci"
      "xhci_pci"
      "megaraid_sas"
      "usbhid"
      "usb_storage"
      "sd_mod"
      "sr_mod"
    ];
    boot.initrd.kernelModules = [ ];
    boot.kernelModules = [ ];
    boot.extraModulePackages = [ ];

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "9bca2bf7";

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [ "tag:iris" ];
      policy = {
        tagOwners."tag:iris" = [ "autogroup:admin" ];
        # iris reads untrusted discord input, so she gets llm inference, bao, hydra nd zoomies nd nothing else
        grants = [
          {
            src = [ "tag:iris" ];
            dst = [ "tag:llm" ];
            ip = [ "tcp:443" ];
          }
          {
            src = [ "tag:iris" ];
            dst = [ "tag:hydra" ];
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
              "tag:hydra:443"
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
            ];
          }
        ];
      };
    };
    rv32ima.secrets = {
      enable = true;
      authMethod = "approle";
    };

    # no luks on th droplet, so it can reboot for kernels on its own
    rv32ima.machine.hydraDeploy = {
      enable = true;
      source = "zoomies";
      allowReboot = true;
      rebootWindow = {
        lower = "05:00";
        upper = "06:00";
      };
      # her own webhook, cuz th shared one is th fleet's nd she shouldnt hold any fleet secrets
      discord.secretPath = "kv/data/${config.networking.fqdn}/hydra-deploy";
    };

    users.users.root.openssh = {
      authorizedPrincipals = [
        "ellie"
        "me@ellie.fm"
      ];
      authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGPUAs4RQBUriBrp7rv2cepCve5eIo6uqFfgs7oPqV9Q" # 1Password -> 'Primary SSH key'
      ];
    };

    services.prometheus.exporters.node.enable = true;

    # tailscale only. she dials out, nothing on th internet needs 2 reach her
    services.openssh.enable = true;
    services.openssh.openFirewall = false;

    networking.domain = "sfo.t4t.net";
  };
}
