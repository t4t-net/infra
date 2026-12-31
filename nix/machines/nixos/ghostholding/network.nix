{ lib, pkgs, ... }:
let
  # Anti-spoof & RFC1918/CGNAT bogons on uplink ingress.
  # 169.254.0.0/16 is intentionally omitted because cofractal's uplink gateway is 169.254.169.254.
  uplinkBogonV4 = [
    "23.190.72.0/24" # our own pub prefix
    "199.255.18.181/32" # ghostholding's own uplink IP
    "127.0.0.0/8"
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "100.64.0.0/10"
  ];
  # fe80::/10 is intentionally omitted for link-local ND/BGP.
  uplinkBogonV6 = [
    "2620:c2:2000::/48" # our own pub prefix
    "fc00::/7"
  ];

  # Ports that should never be reachable from the internet (internal metrics + scan/amp noise).
  blockedTcpPorts = [
    23 # telnet
    139 # netbios
    445 # smb
    9100 # node_exporter
  ];
  blockedUdpPorts = [
    161 # snmp
    1900 # ssdp
    11211 # memcached
  ];

  dropSrc = protocol: srcIp: {
    name = "bogon-${protocol}-${srcIp}";
    inherit protocol;
    match = { inherit srcIp; };
    action = "drop";
  };
  dropPort =
    protocol: ipProto: dstPort:
    {
      name = "drop-${protocol}-${ipProto}-${toString dstPort}";
      inherit protocol;
      match = { inherit ipProto dstPort; };
      action = "drop";
    };
in
{
  networking.useDHCP = lib.mkDefault false;
  networking.useNetworkd = true;
  networking.nameservers = [
    "1.1.1.1"
    "1.0.0.1"
    "2606:4700:4700::1111"
    "2606:4700:4700::1001"
  ];
  services.resolved.enable = false;
  networking.firewall.logRefusedConnections = false;
  networking.firewall.logRefusedPackets = false;
  networking.firewall.logRefusedUnicastsOnly = false;
  systemd.network.wait-online.enable = false;

  systemd.network.networks."01-mgmt" = {
    enable = true;
    matchConfig.PermanentMACAddress = "ec:0d:9a:ce:e0:4a";

    addresses = [
      {
        Address = "172.20.2.214/24";
      }
    ];
  };

  systemd.network.networks."02-mgmt-too" = {
    enable = true;
    matchConfig.PermanentMACAddress = "ec:0d:9a:ce:e0:4b";
    DHCP = "yes";
    dhcpV4Config = {
      UseRoutes = false;
      UseDNS = false;
    };
  };

  systemd.network.netdevs."uplink".netdevConfig = {
    Kind = "bond";
    Name = "uplink";
    MACAddress = "ec:0d:9a:f9:e4:fd";
  };

  systemd.network.netdevs."uplink".bondConfig = {
    Mode = "802.3ad";
    TransmitHashPolicy = "layer3+4";
    LACPTransmitRate = "fast";
  };

  systemd.network.networks."uplink-swp1" = {
    matchConfig.Name = "swp1";
    networkConfig.Bond = "uplink";
  };

  systemd.network.networks."uplink-swp2" = {
    matchConfig.Name = "swp2";
    networkConfig.Bond = "uplink";
  };

  systemd.network.networks."uplink" = {
    matchConfig.Name = "uplink";

    routes = [
      {
        # don't ask why we need this, we just do
        Destination = "169.254.169.254/32";
      }
      {
        Gateway = "169.254.169.254";
      }
      {
        Gateway = "2606:7940:32:3c::1";
      }
    ];

    addresses = [
      {
        Address = "199.255.18.181/32";
      }
      {
        Address = "2606:7940:32:3c::11/120";
      }
    ];
  };

  systemd.network.netdevs."wg0" = {
    netdevConfig = {
      Kind = "wireguard";
      Name = "wg0";
    };
    wireguardConfig = {
      ListenPort = 51820;
      RouteTable = "main";
      PrivateKeyFile = "/persist/etc/wireguard/secret.key";
    };
    wireguardPeers = [
      {
        AllowedIPs = [
          "10.100.0.2/32"
        ];
        PublicKey = "FfsKIokrP7QAS8vPIRqf+6YyFUW5YsoizEdXbvXRr10=";
      }
    ];
  };

  networking.nat.enable = true;
  networking.nat.internalInterfaces = [ "wg0" ];
  networking.nat.externalInterface = "eth0";

  systemd.network.networks."wg0" = {
    matchConfig.Name = "wg0";

    networkConfig = {
      IPv4Forwarding = true;
      IPv6Forwarding = true;
    };

    address = [
      "10.100.0.1/32"
    ];
  };

  networking.firewall.allowedUDPPorts = [ 51820 ];

  networking.tcFlower = {
    enable = true;
    metrics.enable = true;
    blocks.uplink = {
      id = 22;
      direction = "ingress";
      interfaces = [
        "swp1"
        "swp2"
      ];
      rules =
        (map (dropSrc "ip") uplinkBogonV4)
        ++ (map (dropSrc "ipv6") uplinkBogonV6)
        ++ (map (dropPort "ip" "tcp") blockedTcpPorts)
        ++ (map (dropPort "ipv6" "tcp") blockedTcpPorts)
        ++ (map (dropPort "ip" "udp") blockedUdpPorts)
        ++ (map (dropPort "ipv6" "udp") blockedUdpPorts)
        ++ [
          {
            name = "police-icmpv4";
            protocol = "ip";
            match.ipProto = "icmp";
            action.police = {
              rate = "10mbit";
              burst = "256k";
            };
          }
          {
            name = "police-icmpv6";
            protocol = "ipv6";
            match.ipProto = "icmpv6";
            action.police = {
              rate = "10mbit";
              burst = "256k";
            };
          }
        ];
    };
  };

  # HAHAHAHAHAHAHAHAHAHA we are VERY funny here
  systemd-nix =
    { systemd, ... }:
    {
      units = {
        "cofractal-jank.timer" = {
          Unit.Description = "Periodic static ARP refresh for uplink";
          Timer = {
            OnBootSec = "1m";
            OnUnitActiveSec = "1m";
            Unit = "cofractal-jank.service";
          };
          Install.WantedBy = [ "timers.target" ];
        };

        "cofractal-jank.service" = {
          Unit = {
            Description = "Pin static ARP entry on uplink";
            After = [
              "network.target"
              "network-online.target"
            ];
          };
          Service = {
            Type = "oneshot";
            User = "root";
            ExecStart = systemd.script {
              inherit pkgs;
              name = "cofractal-jank";
              runtimeInputs = [ pkgs.nettools ];
              text = ''
                arp -i uplink -s -n 169.254.169.254 e4:dc:5f:f0:03:b0
              '';
            };
          };
        };
      };
    };
}
