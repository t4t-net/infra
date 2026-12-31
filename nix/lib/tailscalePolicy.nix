{ lib }:
nixosConfigurations:
let
  excluded = [
    "digitalocean-base"
    "nixos-netboot"
    "nixos-iso"
    "ca-node"
  ];

  isFleetHost =
    name: cfg:
    !(lib.hasSuffix "-installer" name)
    && !(builtins.elem name excluded)
    && (
      (cfg.config.rv32ima.machine.tailscale.enable or false)
      || (cfg.config.services.tailscale.enable or false)
    );

  extractGuestConfig =
    vmCfg:
    if vmCfg.evaluatedConfig != null then
      vmCfg.evaluatedConfig
    else if vmCfg.config != null then
      vmCfg.config
    else
      null;

  microvmConfigs = lib.concatMapAttrs (
    name: cfg:
    if
      !(lib.hasSuffix "-installer" name)
      && !(builtins.elem name excluded)
      && (cfg.config.microvm.host.enable or false)
    then
      lib.filterAttrs (_: v: v != null) (lib.mapAttrs (_: extractGuestConfig) (cfg.config.microvm.vms or { }))
    else
      { }
  ) nixosConfigurations;

  fleetHosts = lib.filterAttrs isFleetHost (nixosConfigurations // microvmConfigs);

  mergeListMaps =
    maps:
    lib.foldl' (
      acc: m: lib.zipAttrsWith (_: vals: lib.unique (lib.concatLists vals)) [ acc m ]
    ) { } maps;

  perHost = lib.mapAttrsToList (
    _: cfg:
    let
      ts = cfg.config.rv32ima.machine.tailscale;
      tags = lib.unique ts.tags;
      autoSvcApprovers =
        if ts.autoApproveServices && tags != [ ] then
          lib.mapAttrs' (_: svc: lib.nameValuePair "svc:${svc.tag}" tags) ts.services
        else
          { };
    in
    {
      hostName = cfg.config.networking.hostName;
      inherit tags;
      inherit (ts) policy nodeId;
      autoApproverServices = mergeListMaps [
        ts.policy.autoApprovers.services
        autoSvcApprovers
      ];
    }
  ) fleetHosts;

  routes = mergeListMaps (map (h: h.policy.autoApprovers.routes) perHost);
  exitNode = lib.unique (lib.concatMap (h: h.policy.autoApprovers.exitNode) perHost);
  services = mergeListMaps (map (h: h.autoApproverServices) perHost);

  autoApprovers =
    (lib.optionalAttrs (routes != { }) { inherit routes; })
    // (lib.optionalAttrs (exitNode != [ ]) { inherit exitNode; })
    // (lib.optionalAttrs (services != { }) { inherit services; });

  microvmTags = lib.unique (
    lib.concatMap (cfg: cfg.config.rv32ima.machine.tailscale.tags or [ ]) (
      builtins.attrValues (lib.filterAttrs isFleetHost microvmConfigs)
    )
  );

  rawTagOwners = mergeListMaps (map (h: h.policy.tagOwners) perHost);
  # grant tag:acl-sync ownership of every NixOS-managed tag so th reconciler OAuth client
  # can assign them via /device/{id}/tags; only autogroup:admin owns tag:acl-sync itself.
  # similarly grant tag:microvm-host ownership ONLY over tags actually declared on microVMs
  # so host-side OAuth clients can mint single-use pre-tagged auth keys with least privilege.
  tagOwners =
    (lib.mapAttrs (
      tag: owners:
      lib.unique (
        owners
        ++ lib.optional (tag != "tag:acl-sync" && tag != "tag:microvm-host") "tag:acl-sync"
        ++ lib.optional (
          builtins.elem tag microvmTags && tag != "tag:acl-sync" && tag != "tag:microvm-host"
        ) "tag:microvm-host"
      )
    ) rawTagOwners)
    // {
      "tag:acl-sync" = lib.unique ((rawTagOwners."tag:acl-sync" or [ ]) ++ [ "autogroup:admin" ]);
    }
    // lib.optionalAttrs (microvmTags != [ ]) {
      "tag:microvm-host" = lib.unique ((rawTagOwners."tag:microvm-host" or [ ]) ++ [ "autogroup:admin" ]);
    };
  hosts = lib.foldl' (acc: h: acc // h.policy.hosts) { } perHost;
  grants = lib.concatMap (h: h.policy.grants) perHost;
  acls = lib.concatMap (h: h.policy.acls) perHost;
  ssh = lib.concatMap (h: h.policy.ssh) perHost;
  tests = lib.concatMap (h: h.policy.tests) perHost;

  deviceTags = builtins.listToAttrs (
    map (h: lib.nameValuePair h.hostName h.tags) (builtins.filter (h: h.tags != [ ]) perHost)
  );

  deviceNodeIds = builtins.listToAttrs (
    map (h: lib.nameValuePair h.hostName h.nodeId) (
      builtins.filter (h: h.nodeId != null) perHost
    )
  );
in
{
  policy =
    (lib.optionalAttrs (tagOwners != { }) { inherit tagOwners; })
    // (lib.optionalAttrs (hosts != { }) { inherit hosts; })
    // (lib.optionalAttrs (grants != [ ]) { inherit grants; })
    // (lib.optionalAttrs (acls != [ ]) { inherit acls; })
    // (lib.optionalAttrs (ssh != [ ]) { inherit ssh; })
    // (lib.optionalAttrs (tests != [ ]) { inherit tests; })
    // (lib.optionalAttrs (autoApprovers != { }) { inherit autoApprovers; });
  inherit deviceTags deviceNodeIds;
}
