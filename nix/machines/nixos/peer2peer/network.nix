{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  peerVms = self.lib.vars.microvms.vmsForHost "peer2peer";
  pubVlanId = self.lib.vars.microvms.vlanIds.pub;
  # ice_eswitch_br_set_pvid() short-circuits into a no-op when vid == 1, so the uplink/bridge
  # must use hostNativeVlan = 1: any non-1 PVID on the uplink fails -EOPNOTSUPP, and leaves
  # port->pvid leaking onto the eno1r* VF representor ports.
  hostNativeVlan = 1;
  vmTrunkVlans = lib.unique (
    lib.filter (id: id != pubVlanId) (map (v: v.vlanId) (builtins.attrValues peerVms))
  );
in
{
  networking.useDHCP = lib.mkDefault false;
  networking.useNetworkd = true;
  networking.firewall.checkReversePath = "loose";

  # Per-serial DDP override for peer2peer's E810-XXVDA2 (50-7c-6f-ff-ff-3d-84-03):
  # ice checks intel/ice/ddp/ice-<serial>.pkg before falling back to ice.pkg.
  # The ice_lag DDP package provides lport_extract, required alongside NVM >= 4.80
  # for active-active (802.3ad) SR-IOV VF LAG.
  hardware.firmware = [
    (pkgs.runCommand "ice-lag-ddp-peer2peer" { } ''
      shopt -s nullglob
      srcs=(${pkgs.linux-firmware}/lib/firmware/intel/ice/ddp-lag/ice_lag-*.pkg*)
      if [ "''${#srcs[@]}" -ne 1 ]; then
        echo "expected exactly one ice_lag DDP package in linux-firmware, found: ''${srcs[*]}" >&2
        exit 1
      fi
      src="''${srcs[0]}"
      ext="''${src##*.pkg}"
      mkdir -p "$out/lib/firmware/intel/ice/ddp"
      cp "$src" "$out/lib/firmware/intel/ice/ddp/ice-507c6fffff3d8403.pkg$ext"
    '')
  ];

  systemd.network.netdevs."bond0".netdevConfig = {
    Kind = "bond";
    Name = "bond0";
    MACAddress = "38:05:25:37:2b:d0";
  };

  systemd.network.netdevs."bond0".bondConfig = {
    Mode = "802.3ad";
    TransmitHashPolicy = "layer3+4";
    LACPTransmitRate = "fast";
    MIIMonitorSec = "100ms";
  };

  # Switchdev bridge offloading FDB entries between bond0 (A/A VF LAG) and active VF representors.
  systemd.network.netdevs."br0".netdevConfig = {
    Kind = "bridge";
    Name = "br0";
    MACAddress = "38:05:25:37:2b:d0";
  };

  systemd.network.netdevs."br0".bridgeConfig = {
    VLANFiltering = true;
    DefaultPVID = "none";
  };

  systemd.network.networks = {
    "01-vpro-oob-ethernet" = {
      enable = true;
      matchConfig.PermanentMACAddress = "38:05:25:38:07:AE";
      DHCP = "yes";
      dhcpV4Config = {
        UseRoutes = false;
        UseDNS = false;
      };
    };

    # eno1np0 (PCI 0000:02:00.0, switchdev primary) must be enslaved before eno2np1 so ice_lag
    # designates it as lag->primary.
    "10-bond0-eno1np0" = {
      matchConfig.Name = "eno1np0";
      networkConfig.Bond = "bond0";
    };

    "20-bond0-eno2np1" = {
      matchConfig.Name = "eno2np1";
      networkConfig.Bond = "bond0";
    };

    "30-bond0" = {
      matchConfig.Name = "bond0";
      networkConfig = {
        Bridge = "br0";
        LinkLocalAddressing = "no";
      };
      linkConfig.RequiredForOnline = "carrier";
      bridgeVLANs = [
        {
          VLAN = hostNativeVlan;
          PVID = hostNativeVlan;
          EgressUntagged = hostNativeVlan;
        }
      ]
      ++ map (id: { VLAN = id; }) vmTrunkVlans;
    };

    "40-br0" = {
      matchConfig.Name = "br0";

      networkConfig = {
        DHCP = true;
        IPv6AcceptRA = true;
      };

      dhcpV6Config.WithoutRA = "solicit";
      bridgeVLANs = [
        {
          VLAN = hostNativeVlan;
          PVID = hostNativeVlan;
          EgressUntagged = hostNativeVlan;
        }
      ];
    };

    "home-wg" = {
      matchConfig.Name = "home-wg";

      networkConfig.Tunnel = "home-sit";

      address = [
        "10.100.0.1/32"
      ];
    };

    "home-sit" = {
      matchConfig.Name = "home-sit";

      linkConfig = {
        MTUBytes = 1400;
      };

      routes = [
        {
          Destination = "2620:c2:2000:1::/64";
        }
      ];
    };

    "wg-iris".matchConfig.Name = "wg-iris";
  }
  // lib.mapAttrs' (
    _: vm:
    lib.nameValuePair "35-br0-vf-${vm.name}" {
      matchConfig.Name = "eno1r${toString vm.vfIndex}";
      networkConfig = {
        Bridge = "br0";
        LinkLocalAddressing = "no";
      };
      linkConfig.RequiredForOnline = "no";
      bridgeVLANs = [
        {
          VLAN = vm.vlanId;
          PVID = vm.vlanId;
          EgressUntagged = vm.vlanId;
        }
      ];
    }
  ) peerVms;

  systemd.network.netdevs."home-wg" = {
    netdevConfig = {
      Kind = "wireguard";
      Name = "home-wg";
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
        PublicKey = "XbQNGT/bWtBJ/4i3UupI7tsMHUevYcbkHJwTv7QUVDY=";
      }
    ];
  };

  networking.firewall.allowedUDPPorts = [
    51820
    51821
  ];

  boot.kernelModules = [
    "sit"
    "bonding"
  ];

  boot.extraModulePackages = [
    (pkgs.callPackage ../../../packages/ice-pvid-fix/package.nix {
      kernel = config.boot.kernelPackages.kernel;
      inherit (config.boot.kernelPackages) kernelModuleMakeFlags;
    })
  ];

  systemd.network.netdevs."home-sit" = {
    netdevConfig = {
      Kind = "sit";
      Name = "home-sit";
      MTUBytes = 1400;
    };
    tunnelConfig = {
      Local = "10.100.0.1";
      Remote = "10.100.0.2";
      TTL = 255;
    };
  };

  # iris's way onto AS395388: ghostholding routes her addresses here nd they go down this tunnel.
  # keep this box's private key out of her reach, all she holds is her own end
  rv32ima.secrets.templates."wireguard/iris-private-key" = {
    contents = ''{{- with secret "kv/data/${config.networking.fqdn}/wireguard" -}}{{ .Data.data.iris_private_key }}{{- end -}}'';
    owner = "systemd-network";
    restartUnits = [ "systemd-networkd.service" ];
  };

  rv32ima.secrets.templates."wireguard/iris-psk" = {
    contents = ''{{- with secret "kv/data/${config.networking.fqdn}/wireguard" -}}{{ .Data.data.psk }}{{- end -}}'';
    owner = "systemd-network";
    restartUnits = [ "systemd-networkd.service" ];
  };

  systemd.network.netdevs."wg-iris" = {
    netdevConfig = {
      Kind = "wireguard";
      Name = "wg-iris";
    };
    wireguardConfig = {
      ListenPort = 51821;
      RouteTable = "main";
      PrivateKeyFile = config.rv32ima.secrets.templates."wireguard/iris-private-key".path;
    };
    wireguardPeers = [
      {
        AllowedIPs = [
          "23.190.72.254/32"
          "2620:c2:2000:2::/64"
        ];
        PublicKey = "dnUMboo8SfEh6DKTIOESFyikWuXi4x2P1NifuPA+PjU=";
        PresharedKeyFile = config.rv32ima.secrets.templates."wireguard/iris-psk".path;
      }
    ];
  };

  systemd-nix =
    { systemd, ... }:
    {
      # Configure E810 switchdev mode + pre-allocate the 32-VF pool BEFORE systemd-networkd forms
      # bond0:
      # 1) ice_eswitch_enable_switchdev() only sets eswitch.is_running = true when the first VF is
      #    created, which ice_lag_chk_comp() requires when the bond comes up.
      # 2) ice_lag_monitor_act_act() allocates secondary-PF placeholder VSIs (sec_vf[]) only once
      #    for existing VFs when eno2np1 joins bond0.
      units."e810-vf-lag-setup.service" = {
        Unit = {
          Description = "Configure Intel E810 switchdev mode and pre-allocate SR-IOV VF pool for active-active VF LAG";
          DefaultDependencies = false;
          After = [ "systemd-udev-trigger.service" ];
          Before = [
            "systemd-networkd.service"
            "network-pre.target"
          ];
        };
        Service = {
          Type = "oneshot";
          RemainAfterExit = true;
          X-RestartIfChanged = false;
          ExecStart = systemd.script {
            inherit pkgs;
            name = "e810-vf-lag-setup";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.gnugrep
              pkgs.iproute2
              pkgs.kmod
              pkgs.systemd
            ];
            text = ''
              pci="0000:02:00.0"
              sec_pci="0000:02:00.1"
              vf_count=32

              for ((i = 0; i < 30; i++)); do
                if [ -d "/sys/bus/pci/devices/$pci/net" ] && [ -d "/sys/bus/pci/devices/$sec_pci/net" ]; then
                  break
                fi
                sleep 1
              done

              if [ ! -d "/sys/bus/pci/devices/$pci/net" ]; then
                echo "e810-vf-lag-setup: $pci netdev did not appear" >&2
                exit 1
              fi

              echo 0 > "/sys/bus/pci/devices/$pci/sriov_drivers_autoprobe"

              mode=$(devlink dev eswitch show "pci/$pci")
              cur_vfs=$(cat "/sys/bus/pci/devices/$pci/sriov_numvfs")

              if [[ "$mode" != *"mode switchdev"* ]]; then
                if [ "$cur_vfs" -ne 0 ]; then
                  echo 0 > "/sys/bus/pci/devices/$pci/sriov_numvfs"
                  cur_vfs=0
                fi
                devlink dev eswitch set "pci/$pci" mode switchdev
              fi

              if [ "$cur_vfs" -eq 0 ]; then
                echo "$vf_count" > "/sys/bus/pci/devices/$pci/sriov_numvfs"
              elif [ "$cur_vfs" -ne "$vf_count" ]; then
                echo "e810-vf-lag-setup: already has $cur_vfs VFs (want $vf_count); leaving live VFs untouched" >&2
              fi

              udevadm settle --timeout=10

              # systemd-networkd races 10-bond0-eno1np0 vs 20-bond0-eno2np1. Enslave the primary
              # (switchdev) PF first so ice_lag always picks it as lag->primary; if the secondary
              # wins the race ice_lag disables VF LAG and br_add_if(bond0) NULL-derefs in
              # ice_eswitch_br_port_event.
              for ((i = 0; i < 10; i++)); do
                if [ -e /sys/class/net/eno1np0 ] && [ -e /sys/class/net/eno2np1 ]; then
                  break
                fi
                sleep 1
              done

              resolve_netdev() {
                local pci_addr="$1"
                local preferred="$2"
                local entry
                if [ -e "/sys/class/net/$preferred" ]; then
                  echo "$preferred"
                  return 0
                fi
                for entry in "/sys/bus/pci/devices/$pci_addr"/net/*; do
                  if [ -e "$entry" ]; then
                    basename "$entry"
                    return 0
                  fi
                done
                return 1
              }

              prim_dev=$(resolve_netdev "$pci" eno1np0) || {
                echo "e810-vf-lag-setup: could not resolve primary netdev for $pci" >&2
                exit 1
              }
              sec_dev=$(resolve_netdev "$sec_pci" eno2np1) || {
                echo "e810-vf-lag-setup: could not resolve secondary netdev for $sec_pci" >&2
                exit 1
              }

              # Live bond0 already formed with the switchdev primary enslaved: leave it untouched.
              if [ -e /sys/class/net/bond0/bonding/slaves ] && grep -qw "$prim_dev" /sys/class/net/bond0/bonding/slaves; then
                echo "e810-vf-lag-setup: bond0 already has $prim_dev enslaved; leaving live bond0 untouched"
                exit 0
              fi

              modprobe bonding || true

              if [ ! -e /sys/class/net/bond0 ]; then
                ip link add bond0 type bond mode 802.3ad xmit_hash_policy layer3+4 lacp_rate fast miimon 100
                ip link set bond0 address 38:05:25:37:2b:d0
              else
                # Live bond0 without the primary yet: release the secondary first so the primary
                # is still guaranteed to join before it.
                ip link set "$sec_dev" nomaster 2>/dev/null || true
              fi

              ip link set "$prim_dev" down
              ip link set "$prim_dev" master bond0

              prim_ok=0
              for ((i = 0; i < 50; i++)); do
                if grep -qw "$prim_dev" /sys/class/net/bond0/bonding/slaves; then
                  prim_ok=1
                  break
                fi
                sleep 0.2
              done
              if [ "$prim_ok" -ne 1 ]; then
                echo "e810-vf-lag-setup: $prim_dev failed to enslave to bond0" >&2
                exit 1
              fi

              ip link set "$sec_dev" down
              ip link set "$sec_dev" master bond0

              sec_ok=0
              for ((i = 0; i < 50; i++)); do
                if grep -qw "$sec_dev" /sys/class/net/bond0/bonding/slaves; then
                  sec_ok=1
                  break
                fi
                sleep 0.2
              done
              if [ "$sec_ok" -ne 1 ]; then
                echo "e810-vf-lag-setup: $sec_dev failed to enslave to bond0" >&2
                exit 1
              fi

              echo "e810-vf-lag-setup: enslaved $prim_dev before $sec_dev on bond0"
            '';
          };
        };
        Install.WantedBy = [ "network-pre.target" ];
      };

      # On reboot, kernel_restart -> pci_device_shutdown -> ice_shutdown NULL-derefs if 32 SR-IOV VFs
      # + switchdev eswitch are still active, hanging shutdown before BIOS reset. Shutdown stops units
      # in reverse order, so microVMs and their PCI VF release stop first, then this ExecStop tears
      # down switchdev/VFs. X-StopOnReconfiguration/X-RestartIfChanged keep switch-to-configuration
      # from ever running ExecStop during live deploys.
      units."e810-vf-lag-shutdown.service" = {
        Unit = {
          Description = "Tear down Intel E810 switchdev + SR-IOV VFs before shutdown/reboot";
          After = [ "e810-vf-lag-setup.service" ];
          Before =
            [ "microvms.target" ]
            ++ map (n: "microvm@${n}.service") (builtins.attrNames config.rv32ima.microvmHost.vms)
            ++ map (n: "microvm-pci-devices@${n}.service") (
              builtins.attrNames config.rv32ima.microvmHost.vms
            );
        };
        Service = {
          Type = "oneshot";
          RemainAfterExit = true;
          X-RestartIfChanged = false;
          X-StopIfChanged = false;
          ExecStart = "${pkgs.coreutils}/bin/true";
          ExecStop = systemd.script {
            inherit pkgs;
            name = "e810-vf-lag-shutdown";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.gnugrep
              pkgs.iproute2
            ];
            text = ''
              pci="0000:02:00.0"
              sec_pci="0000:02:00.1"

              # Detach active VF representors from br0
              for d in /sys/class/net/eno1r*; do
                [ -e "$d" ] || continue
                if_name=$(basename "$d")
                ip link set "$if_name" nomaster 2>/dev/null || true
              done

              # Unbind any VF still bound to vfio-pci
              for pf in "$pci" "$sec_pci"; do
                for vf in "/sys/bus/pci/devices/$pf"/virtfn*; do
                  [ -e "$vf" ] || continue
                  vf_bdf=$(basename "$(readlink -f "$vf")")
                  if [ -e "$vf/driver" ] && [ "$(basename "$(readlink -f "$vf/driver")")" = "vfio-pci" ]; then
                    echo "$vf_bdf" > "/sys/bus/pci/devices/$vf_bdf/driver/unbind" 2>/dev/null || true
                  fi
                done
              done

              # Detach bond0 from br0, then release secondary PF before primary PF
              ip link set bond0 nomaster 2>/dev/null || true
              if [ -e /sys/class/net/bond0/bonding/slaves ]; then
                slaves=$(cat /sys/class/net/bond0/bonding/slaves 2>/dev/null || true)
                for dev in $(ls -1 /sys/bus/pci/devices/$sec_pci/net 2>/dev/null || true); do
                  if echo "$slaves" | grep -qw "$dev"; then
                    ip link set "$dev" nomaster 2>/dev/null || true
                  fi
                done
                for dev in $(ls -1 /sys/bus/pci/devices/$pci/net 2>/dev/null || true); do
                  if echo "$slaves" | grep -qw "$dev"; then
                    ip link set "$dev" nomaster 2>/dev/null || true
                  fi
                done
              fi

              # Release SR-IOV VFs
              echo 0 > "/sys/bus/pci/devices/$pci/sriov_numvfs" 2>/dev/null || true

              # Switch eswitch back to legacy mode
              devlink dev eswitch set "pci/$pci" mode legacy 2>/dev/null || true
            '';
          };
        };
        Install.WantedBy = [ "multi-user.target" ];
      };

      # systemd-networkd has DefaultDependencies=no, so on impermanence boots it otherwise starts
      # before /persist/var/lib/openbao-agent is bind-mounted and silently skips creating wg-iris
      dropIns."systemd-networkd.service" = {
        e810-vf-lag.Unit = {
          After = [ "e810-vf-lag-setup.service" ];
          Wants = [ "e810-vf-lag-setup.service" ];
        };
      }
      // lib.optionalAttrs config.rv32ima.secrets.enable {
        mounts.Unit.RequiresMountsFor = [
          "/persist"
          config.rv32ima.secrets.stateDir
        ];
      };
    };

  # she reads untrusted input, so what comes out of this tunnel only gets th internet: not th tailnet,
  # not podman, not th /24 or anything private behind ghostholding. mangle cuz tailscaled re-inserts
  # ts-forward at th top of filter FORWARD nd that ends in `-o tailscale0 -j ACCEPT`.
  # port 25 stays shut so a prompt injection cant burn th reputation of th whole /24
  networking.firewall.extraCommands = ''
    ip46tables -t mangle -D FORWARD -i wg-iris -j iris-egress 2>/dev/null || true
    ip46tables -t mangle -F iris-egress 2>/dev/null || true
    ip46tables -t mangle -X iris-egress 2>/dev/null || true
    ip46tables -t mangle -N iris-egress
    ip46tables -t mangle -A iris-egress ! -o br0 -j DROP
    ip46tables -t mangle -A iris-egress -p tcp --dport 25 -j DROP
    iptables -t mangle -A iris-egress -d 10.0.0.0/8,100.64.0.0/10,169.254.0.0/16,172.16.0.0/12,192.168.0.0/16,23.190.72.0/24,199.255.18.181/32 -j DROP
    ip6tables -t mangle -A iris-egress -d fc00::/7,2620:c2:2000::/48,2606:7940:32:3c::/120,fe80::/10 -j DROP
    ip46tables -t mangle -A FORWARD -i wg-iris -j iris-egress

    # home-sit gets internet IPv6 via br0, but never our own public prefixes, ULA/tailnet,
    # link-local, or microvm0
    ip6tables -t mangle -D FORWARD -i home-sit -j home-sit-egress 2>/dev/null || true
    ip6tables -t mangle -F home-sit-egress 2>/dev/null || true
    ip6tables -t mangle -X home-sit-egress 2>/dev/null || true
    ip6tables -t mangle -N home-sit-egress
    ip6tables -t mangle -A home-sit-egress -o microvm0 -j DROP
    ip6tables -t mangle -A home-sit-egress -d 2620:c2:2000::/48 -j DROP
    ip6tables -t mangle -A home-sit-egress -d 2606:7940:32:3c::/120 -j DROP
    ip6tables -t mangle -A home-sit-egress -d fc00::/7 -j DROP
    ip6tables -t mangle -A home-sit-egress -d fe80::/10 -j DROP
    ip6tables -t mangle -A FORWARD -i home-sit -j home-sit-egress

    # microVMs get public connectivity over their SR-IOV VF nd may only receive host-initiated
    # mgmt connections on microvm0; never forward them into br0/home-wg/wg-iris, and never accept
    # unsolicited inbound from microvm0 to peer2peer itself (even under guest root compromise).
    ip46tables -t mangle -D FORWARD -i microvm0 -j DROP 2>/dev/null || true
    ip46tables -t mangle -A FORWARD -i microvm0 -j DROP
    ip46tables -I nixos-fw 1 -i microvm0 -m conntrack --ctstate ESTABLISHED,RELATED -j nixos-fw-accept
    ip46tables -I nixos-fw 2 -i microvm0 -j DROP

    # wg-iris is untrusted: no unsolicited inbound to peer2peer itself
    ip46tables -I nixos-fw 1 -i wg-iris -m conntrack --ctstate ESTABLISHED,RELATED -j nixos-fw-accept
    ip46tables -I nixos-fw 2 -i wg-iris -j DROP
  '';
  networking.firewall.extraStopCommands = ''
    ip46tables -t mangle -D FORWARD -i wg-iris -j iris-egress 2>/dev/null || true
    ip46tables -t mangle -F iris-egress 2>/dev/null || true
    ip46tables -t mangle -X iris-egress 2>/dev/null || true
    ip6tables -t mangle -D FORWARD -i home-sit -j home-sit-egress 2>/dev/null || true
    ip6tables -t mangle -F home-sit-egress 2>/dev/null || true
    ip6tables -t mangle -X home-sit-egress 2>/dev/null || true
    ip46tables -t mangle -D FORWARD -i microvm0 -j DROP 2>/dev/null || true
  '';

  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = "1";
    "net.ipv6.conf.all.forwarding" = "1";
    "net.ipv6.conf.default.forwarding" = "1";
  };
}
