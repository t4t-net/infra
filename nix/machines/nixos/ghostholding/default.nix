{
  inputs,
  self,
  ...
}:
{
  imports = [
    inputs.nixos-sn2410.nixosModules.sn2410
    self.nixosModules.user-root

    ./network.nix
    ./disk-config.nix
    ./bgp.nix
    ./switch.nix
  ];

  config = {
    rv32ima.machine.impermanence.enable = true;
    rv32ima.machine.certificate = {
      enable = true;
      proxy = "http://localhost:1055";
    };
    rv32ima.secrets = {
      enable = true;
      proxy = "http://localhost:1055";
    };
    rv32ima.machine.logShipper.proxy = "http://localhost:1055";

    # no luks, so it can reboot for kernels on its own. routing + bgp drop while it does, hence 3am
    rv32ima.machine.hydraDeploy = {
      enable = true;
      allowReboot = true;
      source = "zoomies";
      proxy = "http://localhost:1055";
    };

    # tiny msata, nd every deploy drops a whole new system on it. prune old generations daily, nd
    # gc mid-build if it gets tight anyway
    nix.gc = {
      automatic = true;
      dates = "daily";
      options = "--delete-older-than 7d";
    };
    nix.settings = {
      min-free = 2 * 1024 * 1024 * 1024;
      max-free = 5 * 1024 * 1024 * 1024;
    };
    # the 500M esp holds a kernel + initrd per generation, so cap what grub keeps
    boot.loader.grub.configurationLimit = 5;

    networking.hostId = "35a29483";

    # userspace tailscale below, so leave rv32ima.machine.tailscale.enable = false nd just declare tags
    rv32ima.machine.tailscale = {
      tags = [ "tag:infra" ];
      policy.tagOwners."tag:infra" = [ "autogroup:admin" ];
    };

    services.tailscale.enable = true;
    services.tailscale.openFirewall = false;
    services.tailscale.interfaceName = "userspace-networking";
    # userspace tailscale means no tun, no routes and no MagicDNS, so nothing on the box can reach the
    # tailnet directly. tailscaled's http proxy can (and resolves ts.net names itself), so hydra-deploy
    # goes through that
    services.tailscale.extraDaemonFlags = [ "--outbound-http-proxy-listen=localhost:1055" ];

    services.openssh.enable = true;
    services.openssh.openFirewall = false;
    services.fail2ban.enable = true;

    programs.fish.enable = true;
    programs.fish.useBabelfish = true;

    system.primaryUser = "root";
    networking.domain = "sea.t4t.net";
  };
}
