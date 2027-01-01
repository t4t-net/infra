{
  lib,
  pkgs,
  self,
  ...
}:
let
  bridgeMac = "ec:0d:9a:f9:e4:b0";
  switchPortMacs = builtins.fromJSON (builtins.readFile ./switch_ports.json);

  # kept here alongside `peers` so we can assert no port overlaps at eval time
  # (the actual L3 bond config for swp1/swp2 lives in network.nix)
  uplinkPorts = [
    "swp1"
    "swp2"
  ];

  vlans = {
    pub = {
      id = 100;
      ipv4 = "23.190.72.1/24";
      ipv6 = "2620:C2:2000::1/64";
      dhcp4Range = "23.190.72.2,23.190.72.126,255.255.255.0,24h";
      dhcp6Range = "2620:c2:2000::10,2620:c2:2000::250,64,24h";
      pxe = true;
      routes = [
        {
          Destination = "2620:c2:2000:1::/64";
          Gateway = "2620:c2:2000::10";
        }
        # iris lives behind a wg tunnel on peer2peer. these r plain nexthops on purpose so th ASIC
        # forwards them: wg on this box would mean every packet goes thru th devlink trap path
        {
          Destination = "23.190.72.254/32";
          Gateway = "23.190.72.45";
        }
        {
          Destination = "2620:c2:2000:2::/64";
          Gateway = "2620:c2:2000::10";
        }
      ];
    };
    microvm = {
      id = 200;
      ipv4 = "23.190.72.129/26";
      ipv6 = "2620:c2:2000:200::1/64";
      dhcp4Range = "23.190.72.130,23.190.72.190,255.255.255.192,24h";
      dhcp6Range = "2620:c2:2000:200::10,2620:c2:2000:200::250,64,24h";
      pxe = false;
    };
  };

  peers = {
    peer2peer = {
      ifname = "lag-p2p";
      ports = [
        "swp3"
        "swp4"
      ];
      nativeVlan = "pub";
      taggedVlans = [ "microvm" ];
      mac = "38:05:25:37:2b:d0";
      leases.pub = {
        ipv4 = "23.190.72.45";
        ipv6 = "2620:C2:2000::10";
      };
    };
    pawpatch = {
      ifname = "lag-paw";
      ports = [
        "swp5"
        "swp6"
      ];
      nativeVlan = "pub";
      mac = "0c:42:a1:71:61:06";
      leases.pub = {
        ipv4 = "23.190.72.73";
        ipv6 = "2620:C2:2000::16d";
      };
    };
    psychoboost = {
      ifname = "lag-psy";
      ports = [
        "swp7"
        "swp8"
      ];
      nativeVlan = "pub";
      mac = "0c:42:a1:71:6a:16";
      leases.pub = {
        ipv4 = "23.190.72.231";
        ipv6 = "2620:C2:2000::ea";
      };
    };
  };

  allPorts = uplinkPorts ++ lib.concatMap (p: p.ports) (lib.attrValues peers);
  isBond = peer: builtins.length peer.ports > 1;
  peerIfname = name: peer: if isBond peer then (peer.ifname or name) else builtins.head peer.ports;
  vlanIface = v: "vlan${toString v.id}";
  gatewayIp = cidr: builtins.head (lib.splitString "/" cidr);

  peerBridgeVLANs =
    peer:
    let
      nativeId = vlans.${peer.nativeVlan}.id;
    in
    [
      {
        VLAN = nativeId;
        PVID = nativeId;
        EgressUntagged = nativeId;
      }
    ]
    ++ map (v: { VLAN = vlans.${v}.id; }) (peer.taggedVlans or [ ]);

  peerNetdevs = lib.mapAttrs' (
    name: peer:
    let
      ifname = peerIfname name peer;
    in
    lib.nameValuePair ifname {
      netdevConfig = {
        Kind = "bond";
        Name = ifname;
        MACAddress = switchPortMacs.${builtins.head peer.ports};
      };
      bondConfig = {
        Mode = "802.3ad";
        TransmitHashPolicy = "layer3+4";
        LACPTransmitRate = "fast";
        MinLinks = 1;
      };
    }
  ) (lib.filterAttrs (_: isBond) peers);

  peerNetworks = lib.concatMapAttrs (
    name: peer:
    let
      ifname = peerIfname name peer;
      bridgeMember = {
        "${ifname}" = {
          matchConfig.Name = ifname;
          networkConfig = {
            Bridge = "br-switch";
            LinkLocalAddressing = "no";
          };
          linkConfig.RequiredForOnline = "carrier";
          bridgeVLANs = peerBridgeVLANs peer;
        };
      };
      bondSlaves = lib.listToAttrs (
        map (port: {
          name = "${ifname}-${port}";
          value = {
            matchConfig.Name = port;
            networkConfig.Bond = ifname;
          };
        }) peer.ports
      );
    in
    bridgeMember // (lib.optionalAttrs (isBond peer) bondSlaves)
  ) peers;

  vlanNetdevs = lib.mapAttrs' (
    _: v:
    lib.nameValuePair (vlanIface v) {
      netdevConfig = {
        Kind = "vlan";
        Name = vlanIface v;
        MACAddress = bridgeMac;
      };
      vlanConfig.Id = v.id;
    }
  ) vlans;

  vlanNetworks = lib.mapAttrs' (
    _: v:
    lib.nameValuePair (vlanIface v) {
      matchConfig.Name = vlanIface v;
      addresses =
        (lib.optional (v ? ipv4) { Address = v.ipv4; })
        ++ (lib.optional (v ? ipv6) { Address = v.ipv6; });
      routes = v.routes or [ ];
    }
  ) vlans;

  dhcpRanges = lib.concatLists (
    lib.mapAttrsToList (
      vname: v:
      (lib.optional (v ? dhcp4Range) "set:${vname},${v.dhcp4Range}")
      ++ (lib.optional (v ? dhcp6Range) "set:${vname},${v.dhcp6Range}")
    ) vlans
  );

  dhcpOptions = lib.concatLists (
    lib.mapAttrsToList (
      vname: v:
      let
        gw = gatewayIp v.ipv4;
      in
      lib.optionals (v ? ipv4) (
        [
          "tag:${vname},option:router,${gw}"
          "tag:${vname},option:dns-server,${gw}"
          "tag:${vname},option:domain-search,sea.t4t.net"
        ]
        ++ lib.optional (v.pxe or false) "tag:${vname},option:tftp-server,${gw}"
      )
    ) vlans
  );

  dhcpBoots = lib.concatLists (
    lib.mapAttrsToList (
      vname: v:
      lib.optionals (v.pxe or false) [
        "tag:${vname},bin/undionly.kpxe"
        "tag:${vname},tag:UEFI,bin-x86_64-efi/ipxe.efi"
        "tag:${vname},tag:UEFI64,bin-x86_64-efi/ipxe.efi"
      ]
    ) vlans
  );

  dhcpHosts = lib.concatLists (
    lib.mapAttrsToList (
      hostName: peer:
      lib.concatLists (
        lib.mapAttrsToList (
          vname: lease:
          let
            ifaceTag = vlanIface vlans.${vname};
            dnsName = if vname == peer.nativeVlan then hostName else "${hostName}-${vname}";
          in
          (lib.optional (lease ? ipv4) "tag:${ifaceTag},${peer.mac},${lease.ipv4},${dnsName}")
          ++ (lib.optional (lease ? ipv6) "tag:${ifaceTag},${peer.mac},[${lease.ipv6}]")
        ) (peer.leases or { })
      )
    ) peers
  );
  microvmDhcpHosts = lib.concatLists (
    lib.mapAttrsToList (
      vmName: vm:
      let
        ifaceTag = vlanIface vlans.${vm.vlan};
      in
      (lib.optional (vm ? ipv4) "tag:${ifaceTag},${vm.vfMac},${vm.ipv4},${vmName}")
      ++ (lib.optional (vm ? ipv6) "tag:${ifaceTag},${vm.vfMac},[${vm.ipv6}]")
    ) self.lib.vars.microvms.vms
  );

  allDhcpHosts = dhcpHosts ++ microvmDhcpHosts;

  peerIpv4s = lib.concatMap (
    p: lib.concatMap (l: lib.optional (l ? ipv4) l.ipv4) (lib.attrValues (p.leases or { }))
  ) (lib.attrValues peers);
  vmIpv4s = lib.concatMap (v: lib.optional (v ? ipv4) v.ipv4) (
    lib.attrValues self.lib.vars.microvms.vms
  );
  peerIpv6s = lib.concatMap (
    p: lib.concatMap (l: lib.optional (l ? ipv6) (lib.toLower l.ipv6)) (lib.attrValues (p.leases or { }))
  ) (lib.attrValues peers);
  vmIpv6s = lib.concatMap (v: lib.optional (v ? ipv6) (lib.toLower v.ipv6)) (
    lib.attrValues self.lib.vars.microvms.vms
  );
in
assert lib.assertMsg (
  lib.length (lib.unique allPorts) == lib.length allPorts
) "ghostholding: duplicate switch ports in topology";
assert lib.assertMsg (
  lib.all (p: !(isBond p) || builtins.stringLength (p.ifname or "") <= 15) (lib.attrValues peers)
) "ghostholding: bond interface name exceeds 15-char IFNAMSIZ limit";
assert lib.assertMsg (
  lib.length (lib.unique (peerIpv4s ++ vmIpv4s)) == lib.length (peerIpv4s ++ vmIpv4s)
) "ghostholding: IPv4 lease collision between physical peers and microVMs";
assert lib.assertMsg (
  lib.length (lib.unique (peerIpv6s ++ vmIpv6s)) == lib.length (peerIpv6s ++ vmIpv6s)
) "ghostholding: IPv6 lease collision between physical peers and microVMs";
{
  config = {
    systemd.network.netdevs =
      peerNetdevs
      // vlanNetdevs
      // {
        "br-switch" = {
          netdevConfig = {
            Kind = "bridge";
            Name = "br-switch";
            # b0 for bridge0, get it?
            MACAddress = bridgeMac;
          };
          bridgeConfig = {
            VLANFiltering = true;
          };
        };
      };

    systemd.network.networks =
      peerNetworks
      // vlanNetworks
      // {
        "br-switch" = {
          matchConfig.Name = "br-switch";
          bridgeConfig = { };
          networkConfig = {
            LinkLocalAddressing = "no";
            VLAN = map vlanIface (lib.attrValues vlans);
          };
          bridgeVLANs = map (v: { VLAN = v.id; }) (lib.attrValues vlans);
        };
      };

    networking.firewall.interfaces.vlan100 = {
      allowedUDPPorts = [
        53
        67
        68
        69
        547
      ];
      allowedTCPPorts = [ 53 ];
    };

    networking.firewall.interfaces.vlan200 = {
      allowedUDPPorts = [
        53
        67
        68
        547
      ];
      allowedTCPPorts = [ 53 ];
    };

    # cattle microVMs on vlan200 must never reach the OOB mgmt LAN (172.20.2.0/24: AMT/BMCs/PDU),
    # RFC1918/CGNAT/ULA, wg0, vlan100 host LAN, or TCP port 25. mangle FORWARD catches CPU-punted
    # paths (like 01-mgmt and wg0) ahead of filter chains.
    networking.firewall.extraCommands = ''
      ip46tables -t mangle -D FORWARD -i vlan200 -j vlan200-egress 2>/dev/null || true
      ip46tables -t mangle -F vlan200-egress 2>/dev/null || true
      ip46tables -t mangle -X vlan200-egress 2>/dev/null || true
      ip46tables -t mangle -N vlan200-egress
      ip46tables -t mangle -A vlan200-egress -o wg0 -j DROP
      ip46tables -t mangle -A vlan200-egress -o vlan100 -j DROP
      ip46tables -t mangle -A vlan200-egress -p tcp --dport 25 -j DROP
      iptables -t mangle -A vlan200-egress -d 10.0.0.0/8,100.64.0.0/10,169.254.0.0/16,172.16.0.0/12,192.168.0.0/16 -j DROP
      ip6tables -t mangle -A vlan200-egress -d fc00::/7,fe80::/10 -j DROP
      ip46tables -t mangle -A FORWARD -i vlan200 -j vlan200-egress
    '';
    networking.firewall.extraStopCommands = ''
      ip46tables -t mangle -D FORWARD -i vlan200 -j vlan200-egress 2>/dev/null || true
      ip46tables -t mangle -F vlan200-egress 2>/dev/null || true
      ip46tables -t mangle -X vlan200-egress 2>/dev/null || true
    '';

    services.atftpd = {
      enable = true;
      root = "${pkgs.rv32ima.ipxe-bootstrap}";
    };

    networking.hosts = {
      "199.255.18.181" = [ "ghostholding.sea.t4t.net" ];
      "2606:7940:32:3c::11" = [ "ghostholding.sea.t4t.net" ];
    };

    services.dnsmasq = {
      enable = true;
      settings = {
        domain = "sea.t4t.net";
        interface = map vlanIface (lib.attrValues vlans);
        bind-dynamic = true;
        expand-hosts = true;
        enable-ra = true;
        dhcp-authoritative = true;
        enable-tftp = false;

        log-dhcp = true;
        strict-order = true;
        server = [
          "1.1.1.1"
          "1.0.0.1"
          "2606:4700:4700::1111"
          "2606:4700:4700::1001"
        ];
        dhcp-range = dhcpRanges;
        dhcp-option = dhcpOptions;
        dhcp-vendorclass = [
          "set:BIOS,PXEClient:Arch:00000"
          "set:UEFI32,PXEClient:Arch:00006"
          "set:UEFI,PXEClient:Arch:00007"
          "set:UEFI64,PXEClient:Arch:00009"
        ];
        dhcp-userclass = [
          "set:IPXE,iPXE"
        ];
        # The order for this matters in a way that I don't really like.
        dhcp-boot = dhcpBoots;
        dhcp-host = allDhcpHosts;
      };
    };
  };
}
