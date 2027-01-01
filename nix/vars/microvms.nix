{ lib }:
let
  padHex =
    n:
    let
      h = lib.toLower (lib.toHexString n);
    in
    if builtins.stringLength h == 1 then "0${h}" else h;

  # Compute PCI BDF for SR-IOV VF `vfIndex` (0-based) given PF bus, start dev/func, and stride.
  vfPciAddr =
    {
      bus,
      startDev,
      startFunc,
      stride,
    }:
    vfIndex:
    let
      slot = startDev * 8 + startFunc + vfIndex * stride;
      dev = slot / 8;
      func = lib.mod slot 8;
    in
    "${bus}:${padHex dev}.${toString func}";

  # Per-host SR-IOV + microvm0 bridge topology.
  # - single-vf-lag: E810 active-active 802.3ad VF-LAG (1 VF per VM from pf0, plain DHCP/RA in guest)
  # - dual-vf-bond:  legacy SR-IOV on dual-port NICs without A/A VF-LAG (1 VF per port, guest balance-xor bond)
  hosts = {
    peer2peer = {
      hostIndex = 1;
      iommu = "intel";
      vfMode = "single-vf-lag";
      # Minisforum MS-01 (Intel Core) has a 39-bit physical/IOMMU address width;
      # cloud-hypervisor defaults to 46 bits, which makes VFIO_IOMMU_MAP_DMA return EINVAL.
      maxPhysBits = 39;
      pf = "eno1np0";
      pfPci = "0000:02:00.0";
      vfLayout = {
        bus = "0000:02";
        startDev = 1;
        startFunc = 0;
        stride = 1;
      };
      maxVfs = 32;
    };
  };

  # Logical VLAN name -> 802.1Q VLAN ID, shared with ghostholding's switch VLANs.
  vlanIds = {
    pub = 100;
    microvm = 200;
    sandbox = 201;
  };

  # Single source of truth for cattle microVM identities and ghostholding DHCP/DNS leases.
  # `index` is 1-based per host (maps to SR-IOV VF slot `index - 1`, mgmt IP `10.10.<hostIndex>.<index + 1>`).
  rawVms = {
    canary = {
      host = "peer2peer";
      index = 1;
      machineID = "f2a4c81e9b3d4a6f8c2e1d5b7a9034e1";
      vlan = "microvm";
      ipv4 = "23.190.72.130";
      ipv6 = "2620:c2:2000:200::130";
    };
    nix-builder = {
      host = "peer2peer";
      index = 2;
      machineID = "951aa18d63c2f8abbd54ac922b00408c";
      vlan = "microvm";
      ipv4 = "23.190.72.131";
      ipv6 = "2620:c2:2000:200::131";
    };
    luna-compute = {
      host = "peer2peer";
      index = 3;
      machineID = "cb114f41dd99e2936f2b1d075e11ba8b";
      vlan = "sandbox";
      ipv4 = "23.190.72.194";
      ipv6 = "2620:c2:2000:201::194";
    };
  };

  mkVm =
    name: vm:
    let
      hostCfg = hosts.${vm.host};
      vlan = vm.vlan or "microvm";
      vfIndex = vm.index - 1;
      hostHex = padHex hostCfg.hostIndex;
      vmHex = padHex vm.index;
      vfMac = "02:74:34:${hostHex}:${vmHex}:01";
      tapMac = "02:74:34:${hostHex}:${vmHex}:02";
      vfPciAddresses =
        if hostCfg.vfMode == "single-vf-lag" then
          [ (vfPciAddr hostCfg.vfLayout vfIndex) ]
        else
          map (pf: vfPciAddr pf.vfLayout vfIndex) hostCfg.pfs;
    in
    assert lib.assertMsg (
      vm.index >= 1 && vm.index <= hostCfg.maxVfs
    ) "microvm ${name}: index ${toString vm.index} out of range 1..${toString hostCfg.maxVfs} for ${vm.host}";
    assert lib.assertMsg (
      vm.index <= 253
    ) "microvm ${name}: index ${toString vm.index} exceeds microvm0 /24 host range";
    vm
    // {
      inherit
        name
        vfIndex
        vfMac
        tapMac
        vfPciAddresses
        ;
      hostIndex = hostCfg.hostIndex;
      vfMode = hostCfg.vfMode;
      tapName = "vm-${hostHex}-${vmHex}";
      mgmtIp = "10.10.${toString hostCfg.hostIndex}.${toString (vm.index + 1)}";
      mgmtGateway = "10.10.${toString hostCfg.hostIndex}.1";
      vsockCid = 1000 + hostCfg.hostIndex * 100 + vm.index;
      inherit vlan;
      vlanId = vlanIds.${vlan};
    };

  vms = lib.mapAttrs mkVm rawVms;

  vmList = builtins.attrValues vms;
  slotKeys = map (v: "${v.host}:${toString v.index}") vmList;
  ipv4s = lib.filter (x: x != null) (map (v: v.ipv4 or null) vmList);
  ipv6s = lib.filter (x: x != null) (map (v: v.ipv6 or null) vmList);
  machineIDs = map (v: v.machineID) vmList;

  vmsForHost = hostName: lib.filterAttrs (_: v: v.host == hostName) vms;
in
assert lib.assertMsg (
  lib.length (lib.unique slotKeys) == lib.length slotKeys
) "microvms.nix: duplicate (host, index) slot assignment";
assert lib.assertMsg (
  lib.length (lib.unique ipv4s) == lib.length ipv4s
) "microvms.nix: duplicate IPv4 address across microVMs";
assert lib.assertMsg (
  lib.length (lib.unique ipv6s) == lib.length ipv6s
) "microvms.nix: duplicate IPv6 address across microVMs";
assert lib.assertMsg (
  lib.length (lib.unique machineIDs) == lib.length machineIDs
) "microvms.nix: duplicate machineID across microVMs";
{
  inherit
    vlanIds
    hosts
    vms
    vmsForHost
    ;
}
