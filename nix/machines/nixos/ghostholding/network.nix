{ lib, pkgs, ... }:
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

        "fix-devlink-ratelimit.service" = {
          Unit = {
            Description = "Raise mlxsw devlink trap policer rate";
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
              name = "fix-devlink-ratelimit";
              runtimeInputs = [ pkgs.iproute2 ];
              text = ''
                devlink trap policer set pci/0000:03:00.0 policer 14 rate 4194304 burst 4194304
              '';
            };
          };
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
