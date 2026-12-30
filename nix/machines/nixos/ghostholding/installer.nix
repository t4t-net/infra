{
  inputs,
  lib,
  self,
  ...
}:
{
  imports = [
    inputs.nixos-sn2410.nixosModules.sn2410
    ./network.nix
    self.nixosModules.user-root
    self.nixosModules.iso
  ];

  config = {
    environment.systemPackages = [
      inputs.disko.packages.x86_64-linux.default
    ];

    networking.hostId = "35a29483";

    boot.kernel.sysctl = {
      "net.ipv4.ip_forward" = "1";
      "net.ipv6.conf.all.forwarding" = "1";
      "net.ipv6.conf.default.forwarding" = "1";
      "net.ipv6.conf.all.keep_addr_on_down" = "1";
      "net.ipv6.conf.default.keep_addr_on_down" = "1";
      "net.ipv4.conf.all.ignore_routes_with_linkdown" = "1";
      "net.ipv6.conf.all.ignore_routes_with_linkdown" = "1";
      "net.ipv4.conf.default.ignore_routes_with_linkdown" = "1";
      "net.ipv6.conf.default.ignore_routes_with_linkdown" = "1";
      "net.ipv4.fib_multipath_hash_policy" = "1";
      "net.ipv6.fib_multipath_hash_policy" = "1";
      "net.ipv6.conf.all.ndisc_notify" = "1";
      "net.ipv6.conf.default.ndisc_notify" = "1";
      "net.ipv4.conf.all.rp_filter" = "0";
      "net.ipv4.conf.default.rp_filter" = "0";
      "net.ipv4.ip_forward_update_priority" = "0";
      "net.ipv6.route.skip_notify_on_dev_down" = "1";
      "net.ipv4.fib_multipath_use_neigh" = "1";
      "net.ipv6.route.max_size" = "16384";
      "net.ipv4.neigh.default.gc_thresh2" = "8192";
      "net.ipv6.neigh.default.gc_thresh2" = "8192";
      "net.ipv4.neigh.default.gc_thresh3" = "8192";
      "net.ipv6.neigh.default.gc_thresh3" = "8192";
    };

    # services.gobgpd.enable = true;
    # services.gobgpd.settings = {
    #   global = {
    #     config = {
    #       as = 395388;
    #       router-id = "199.255.18.181";
    #     };
    #   };

    #   peer-groups = [
    #     {
    #       config = {
    #         peer-group-name = "cofractal";
    #         peer-as = 26073;
    #       };
    #       afi-safis = [
    #         {
    #           afi-safi-name = "ipv4-unicast";
    #         }
    #         {
    #           afi-safi-name = "ipv6-unicast";
    #         }
    #       ];
    #     }
    #   ];

    #   neighbors = [
    #     {
    #       config = {
    #         neighbor-address = "2606:7940:32:3c::2";
    #         peer-group = "cofractal";
    #       };
    #     }
    #     {
    #       config = {
    #         neighbor-address = "2606:7940:32:3c::3";
    #         peer-group = "cofractal";
    #       };
    #     }
    #   ];
    # };

    services.frr.config = ''
      frr defaults traditional
      log syslog informational
      ipv6 forwarding
      service integrated-vtysh-config
      router bgp 395388
      bgp router-id 199.255.18.181
      bgp ebgp-requires-policy
      bgp default dynamic-capability
      neighbor cofractal peer-group
      neighbor cofractal remote-as 26073
      neighbor 2606:7940:32:3c::2 peer-group cofractal
      neighbor 2606:7940:32:3c::3 peer-group cofractal
      !
      address-family ipv4 unicast
        redistribute connected
        neighbor cofractal activate
        neighbor cofractal send-nexthop-characteristics
        neighbor cofractal capability extended-nexthop
        neighbor cofractal route-map IMPORT in
        neighbor cofractal route-map EXPORT out
      exit-address-family
      !
      address-family ipv6
        redistribute connected
        neighbor cofractal activate
        neighbor cofractal route-map IMPORT in
        neighbor cofractal route-map EXPORT out
      exit-address-family
      !
      route-map EXPORT deny 100
      !
      route-map EXPORT permit 1
      match interface lo
      set ipv6 next-hop global 2606:7940:32:3c::11
      !
      route-map IMPORT deny 1
      !
      line vty
      !
    '';
    services.frr.bgpd.enable = true;

    systemd.services.sshd.wantedBy = lib.mkForce [ "multi-user.target" ];
    users.users.root.openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGPUAs4RQBUriBrp7rv2cepCve5eIo6uqFfgs7oPqV9Q" # 1Password -> 'Primary SSH key'
    ];

    networking.firewall.allowedTCPPorts = [
      22
    ];

    nixpkgs.hostPlatform = "x86_64-linux";
    networking.domain = "sea.t4t.net";
  };
}
