{
  config,
  inputs,
  lib,
  pkgs,
  self,
  ...
}:
let
  cfg = config.rv32ima.microvmHost;
  hostName = config.networking.hostName;
  microvmVars = self.lib.vars.microvms;
  hostCfg = microvmVars.hosts.${hostName} or null;
  hostVms = microvmVars.vmsForHost hostName;
  tsAutoAuth = cfg.tailscaleAutoAuth;
  tsOauthSecret = "microvm-tailscale/oauth.env";
  tsOauthEnvPath = config.rv32ima.secrets.templates.${tsOauthSecret}.path;
  hostCredsDir = vmName: "/run/microvms/${vmName}";
  hostAuthKeyFile = vmName: "${hostCredsDir vmName}/ts-authkey";
  guestCredsMount = "/run/microvm-creds";
  guestAuthKeyFile = "${guestCredsMount}/ts-authkey";

  vmUsesAutoAuth =
    vmName:
    let
      guest = config.microvm.vms.${vmName}.config.config;
    in
    tsAutoAuth.enable
    && (guest.rv32ima.machine.tailscale.enable or false)
    && (guest.rv32ima.machine.tailscale.tags or [ ]) != [ ];

  mkGuestModule =
    vmName: vmCfg:
    let
      vmMeta = hostVms.${vmName};
    in
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      guestCfg = config;
      guestUsesAutoAuth =
        tsAutoAuth.enable
        && guestCfg.rv32ima.machine.tailscale.enable
        && guestCfg.rv32ima.machine.tailscale.tags != [ ];

      defaultPersistDirs = [
        {
          path = /var/lib/private;
          mode = "0700";
          owner = "root";
          group = "root";
        }
        {
          path = /var/log;
          mode = "0755";
          owner = "root";
          group = "root";
        }
        {
          path = /var/lib/nixos;
          mode = "0755";
          owner = "root";
          group = "root";
        }
        {
          path = /var/lib/systemd/timers;
          mode = "0755";
          owner = "root";
          group = "root";
        }
      ]
      ++ lib.optional guestCfg.services.tailscale.enable {
        path = /var/lib/tailscale;
        mode = "0700";
        owner = "root";
        group = "root";
      };

      persistDirs =
        defaultPersistDirs
        ++ guestCfg.rv32ima.machine.impermanence.extraPersistDirectories
        ++ vmCfg.extraPersistDirs;

      toPersistPath =
        path: builtins.toString (lib.path.append /persist (lib.path.splitRoot path).subpath);

      # With a writable store overlay, the host store must be mounted off to the
      # side as the overlay's lowerdir, not directly at /nix/store.
      storeShareMountPoint =
        if guestCfg.microvm.writableStoreOverlay != null then "/nix/.ro-store" else "/nix/store";
    in
    {
      imports = [
        self.nixosModules.base
        self.nixosModules.user-root
      ]
      ++ vmCfg.modules;

      config = {
        system.primaryUser = lib.mkDefault "root";
        networking.domain = lib.mkDefault "sea.t4t.net";
        networking.useDHCP = false;
        networking.useNetworkd = true;
        networking.firewall.checkReversePath = "loose";

        # Cattle defaults: certd mints X.509 + SSH host certs over pub0 automatically,
        # tailscale joins the tailnet with persisted state, and OpenBao secrets are opt-in
        # once the VM is enrolled on Tailscale.
        rv32ima.machine.certificate.enable = lib.mkDefault true;
        rv32ima.machine.tailscale.enable = lib.mkDefault true;
        rv32ima.secrets.enable = lib.mkDefault false;

        # /nix/store is shared read-only from the host over virtiofs.
        nix.gc.automatic = false;

        microvm = {
          hypervisor = vmCfg.hypervisor;
          vcpu = vmCfg.vcpu;
          mem = vmCfg.mem;
          cloud-hypervisor.extraArgs = lib.optionals (hostCfg.maxPhysBits or null != null) [
            "--cpus"
            "max_phys_bits=${toString hostCfg.maxPhysBits}"
          ];
          socket = "control.socket";
          vsock.cid = vmMeta.vsockCid;
          storeOnDisk = false;
          writableStoreOverlay = lib.mkDefault null;

          shares = [
            {
              proto = "virtiofs";
              tag = "store";
              source = "/nix/store";
              mountPoint = storeShareMountPoint;
              readOnly = true;
            }
            {
              proto = "virtiofs";
              tag = "persist";
              source = "/persist/microvms/${vmName}";
              mountPoint = "/persist";
            }
          ]
          ++ lib.optional guestUsesAutoAuth {
            proto = "virtiofs";
            tag = "creds";
            source = hostCredsDir vmName;
            mountPoint = guestCredsMount;
            readOnly = true;
          }
          ++ vmCfg.extraShares;

          interfaces = [
            {
              type = "tap";
              id = vmMeta.tapName;
              mac = vmMeta.tapMac;
            }
          ];

          devices =
            (map (path: {
              bus = "pci";
              inherit path;
            }) vmMeta.vfPciAddresses)
            ++ vmCfg.extraDevices;
        };

        boot.kernelModules =
          if vmMeta.vfMode == "single-vf-lag" then
            [ "iavf" ]
          else
            [
              "mlx5_core"
              "bonding"
            ];

        # Mount /persist in initrd so bind mounts and SSH host keys are ready before services start.
        fileSystems = {
          "/persist".neededForBoot = true;
        }
        // builtins.listToAttrs (
          map (
            { path, ... }:
            {
              name = builtins.toString path;
              value = {
                device = toPersistPath path;
                fsType = "none";
                options = [
                  "bind"
                  "X-mount.mkdir"
                ];
                depends = [ "/persist" ];
              };
            }
          ) persistDirs
        );

        # Ensure backing directories exist on /persist before local-fs bind mounts run on first boot.
        systemd-nix =
          { systemd, ... }:
          {
            units."microvm-persist-dirs.service" = {
              Unit = {
                Description = "Create backing directories under /persist before bind mounts";
                DefaultDependencies = false;
                Before = [ "local-fs-pre.target" ];
              };
              Service = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = systemd.script {
                  inherit pkgs;
                  name = "microvm-persist-dirs";
                  runtimeInputs = [ pkgs.coreutils ];
                  text = lib.concatStringsSep "\n" (
                    [ "mkdir -p /persist/etc/ssh" ]
                    ++ map (d: "mkdir -p ${lib.escapeShellArg (toPersistPath d.path)}") persistDirs
                  );
                };
              };
              Install.WantedBy = [ "local-fs-pre.target" ];
            };

            dropIns = lib.optionalAttrs guestUsesAutoAuth {
              "tailscaled-autoconnect.service".creds-guard.Unit.ConditionPathExists = guestAuthKeyFile;
            };
          };

        services.tailscale = lib.mkIf guestUsesAutoAuth {
          authKeyFile = lib.mkDefault guestAuthKeyFile;
          extraUpFlags = [
            "--advertise-tags=${lib.concatStringsSep "," guestCfg.rv32ima.machine.tailscale.tags}"
          ];
        };

        systemd.tmpfiles.rules =
          [
            "d /persist/etc/ssh 0755 root root -"
          ]
          ++ map (
            {
              path,
              mode,
              owner,
              group,
            }:
            "d ${toPersistPath path} ${mode} ${owner} ${group} -"
          ) persistDirs;

        services.openssh = {
          enable = true;
          openFirewall = false;
          hostKeys = [
            {
              path = "/persist/etc/ssh/ssh_host_ed25519_key";
              type = "ed25519";
            }
          ];
        };

        # Private host <-> VM management interface (no default route; public traffic uses the VF)
        # + public SR-IOV VF interface (single VF on E810 A/A VF-LAG, or 2-VF balance-xor bond on legacy hosts).
        systemd.network.links = {
          "10-mgmt" = {
            matchConfig.MACAddress = vmMeta.tapMac;
            linkConfig.Name = "mgmt0";
          };
        }
        // lib.optionalAttrs (vmMeta.vfMode == "single-vf-lag") {
          "10-pub" = {
            matchConfig.MACAddress = vmMeta.vfMac;
            linkConfig.Name = "pub0";
          };
        };

        systemd.network.netdevs = lib.optionalAttrs (vmMeta.vfMode == "dual-vf-bond") {
          "pub0" = {
            netdevConfig = {
              Kind = "bond";
              Name = "pub0";
              MACAddress = vmMeta.vfMac;
            };
            bondConfig = {
              Mode = "balance-xor";
              TransmitHashPolicy = "layer3+4";
              MIIMonitorSec = "100ms";
            };
          };
        };

        systemd.network.networks = {
          "20-pub" = {
            matchConfig.Name = "pub0";
            networkConfig = {
              DHCP = true;
              IPv6AcceptRA = true;
            };
            dhcpV6Config.WithoutRA = "solicit";
          };
          "25-mgmt" = {
            matchConfig.Name = "mgmt0";
            addresses = [
              {
                Address = "${vmMeta.mgmtIp}/24";
              }
            ];
            linkConfig.RequiredForOnline = "no";
          };
        }
        // lib.optionalAttrs (vmMeta.vfMode == "dual-vf-bond") {
          "10-pub-slaves" = {
            matchConfig = {
              MACAddress = vmMeta.vfMac;
              Type = "ether";
            };
            networkConfig.Bond = "pub0";
          };
        };

        networking.firewall.interfaces.mgmt0.allowedTCPPorts = [ 22 ];
      };
    };

  mkVfMacUnit =
    vmName: _vmCfg:
    let
      vmMeta = hostVms.${vmName};
      setMacCmds =
        if hostCfg.vfMode == "single-vf-lag" then
          [
            # Intel ice in switchdev eswitch mode returns -EOPNOTSUPP for legacy PF
            # spoofchk/trust NDOs (switching happens on the VF representors in br0).
            "ip link set ${lib.escapeShellArg hostCfg.pf} vf ${toString vmMeta.vfIndex} mac ${vmMeta.vfMac}"
          ]
        else
          map (
            pf: "ip link set ${lib.escapeShellArg pf.name} vf ${toString vmMeta.vfIndex} mac ${vmMeta.vfMac} spoofchk on trust off"
          ) hostCfg.pfs;
    in
    {
      systemd,
    }:
    {
      Unit = {
        Description = "Program fixed SR-IOV VF MAC for microVM '${vmName}'";
        After = [
          "network.target"
        ]
        ++ lib.optional (hostCfg.vfMode == "single-vf-lag") "e810-vf-lag-setup.service";
        Before = [
          "microvm-pci-devices@${vmName}.service"
          "microvm@${vmName}.service"
        ];
        PartOf = [ "microvm@${vmName}.service" ];
      };
      Service = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = systemd.script {
          inherit pkgs;
          name = "microvm-vf-mac-${vmName}";
          runtimeInputs = [ pkgs.iproute2 ];
          text = lib.concatStringsSep "\n" setMacCmds;
        };
      };
    };

  tsAuthKeyBaseArgs =
    vmName:
    let
      guestTags = config.microvm.vms.${vmName}.config.config.rv32ima.machine.tailscale.tags;
      stateFile = "/persist/microvms/${vmName}/var/lib/tailscale/tailscaled.state";
      outFile = hostAuthKeyFile vmName;
    in
    [
      (lib.getExe tsAutoAuth.package)
      "--state-file=${stateFile}"
      "--output=${outFile}"
      "--oauth-env=${tsOauthEnvPath}"
      "--tags=${lib.concatStringsSep "," guestTags}"
      "--description=microvm-${hostName}-${vmName}"
      "--tailnet=${tsAutoAuth.tailnet}"
      "--expiry-seconds=${toString tsAutoAuth.expirySeconds}"
    ];

  mkTsAuthKeyUnit =
    vmName:
    let
      baseArgs = tsAuthKeyBaseArgs vmName;
    in
    {
      systemd,
    }:
    {
      Unit = {
        Description = "Mint single-use Tailscale auth key for microVM '${vmName}' if unenrolled";
        After = [
          "network-online.target"
          "tailscaled.service"
          "openbao-agent.service"
        ];
        Wants = [
          "network-online.target"
          "tailscaled.service"
        ];
        Before = [
          "microvm-virtiofsd@${vmName}.service"
          "microvm@${vmName}.service"
        ];
        PartOf = [ "microvm@${vmName}.service" ];
      };
      Service = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = systemd.exec baseArgs;
        ExecStop = systemd.exec (baseArgs ++ [ "--cleanup" ]);
      };
    };

  mkTsAuthKeyCleanupUnits =
    vmName:
    { systemd }:
    {
      "microvm-ts-authkey-cleanup-${vmName}.service" = {
        Unit = {
          Description = "Remove single-use Tailscale auth key for microVM '${vmName}' after enrollment";
          ConditionPathExists = hostAuthKeyFile vmName;
          PartOf = [ "microvm@${vmName}.service" ];
          After = [ "microvm-ts-authkey-${vmName}.service" ];
        };
        Service = {
          Type = "oneshot";
          ExecStart = systemd.exec (tsAuthKeyBaseArgs vmName ++ [ "--cleanup-if-enrolled" ]);
        };
      };

      "microvm-ts-authkey-cleanup-${vmName}.timer" = {
        Unit = {
          Description = "Periodically clean up Tailscale auth key for microVM '${vmName}' after enrollment";
          PartOf = [ "microvm@${vmName}.service" ];
        };
        Timer = {
          OnActiveSec = "30s";
          OnUnitActiveSec = "1min";
          AccuracySec = "5s";
        };
        Install.WantedBy = [ "microvm@${vmName}.service" ];
      };
    };
in
{
  imports = [
    inputs.microvm.nixosModules.host
  ];

  options.rv32ima.microvmHost = {
    enable = lib.mkEnableOption "SR-IOV cattle microVM host";

    tailscaleAutoAuth = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = config.rv32ima.secrets.enable;
        description = "Mint single-use, short-lived, pre-tagged Tailscale auth keys on the host so unenrolled cattle microVMs auto-join Tailscale without seeing OAuth credentials.";
      };

      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.rv32ima.microvm-ts-authkey;
        defaultText = lib.literalExpression "pkgs.rv32ima.microvm-ts-authkey";
        description = "Host-side Tailscale authkey minting helper package.";
      };

      secretPath = lib.mkOption {
        type = lib.types.str;
        default = "kv/data/${config.networking.fqdn}/microvm-tailscale";
        description = "OpenBao KV v2 data path holding oauth_client_id and oauth_client_secret (host-scoped, unreadable by microVMs).";
      };

      tailnet = lib.mkOption {
        type = lib.types.str;
        default = "-";
        description = "Tailnet name, or '-' to use the OAuth client's tailnet.";
      };

      expirySeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 300;
        description = "TTL in seconds for minted single-use auth keys.";
      };
    };

    vms = lib.mkOption {
      default = { };
      description = "Declarative cattle microVMs hosted on this machine (identities must be registered in nix/vars/microvms.nix).";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            hypervisor = lib.mkOption {
              type = lib.types.enum [
                "cloud-hypervisor"
                "qemu"
              ];
              default = "cloud-hypervisor";
              description = "MicroVM hypervisor backend.";
            };
            vcpu = lib.mkOption {
              type = lib.types.ints.positive;
              default = 1;
              description = "Number of vCPUs assigned to this microVM.";
            };
            mem = lib.mkOption {
              type = lib.types.ints.positive;
              default = 512;
              description = "Memory in MiB assigned to this microVM.";
            };
            autostart = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Start this microVM automatically on host boot.";
            };
            extraShares = lib.mkOption {
              type = lib.types.listOf lib.types.attrs;
              default = [ ];
              description = "Additional microvm.shares entries (e.g. /media/music over virtiofs).";
            };
            extraDevices = lib.mkOption {
              type = lib.types.listOf lib.types.attrs;
              default = [ ];
              description = "Additional microvm.devices entries (e.g. GPU PCI passthrough).";
            };
            extraPersistDirs = lib.mkOption {
              type = lib.types.listOf (
                lib.types.submodule {
                  options = {
                    path = lib.mkOption { type = lib.types.path; };
                    mode = lib.mkOption { type = lib.types.str; };
                    owner = lib.mkOption { type = lib.types.str; };
                    group = lib.mkOption { type = lib.types.str; };
                  };
                }
              );
              default = [ ];
              description = "Additional directories bind-mounted onto /persist inside this microVM.";
            };
            modules = lib.mkOption {
              type = lib.types.listOf lib.types.deferredModule;
              default = [ ];
              description = "Guest NixOS modules composing the workload inside this microVM.";
            };
          };
        }
      );
    };
  };

  config = lib.mkMerge [
    {
      # microvm.nix defaults microvm.host.enable = true when imported; gate it strictly on our option.
      microvm.host.enable = cfg.enable;
    }

    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = hostCfg != null;
          message = "rv32ima.microvmHost.enable is set on '${hostName}', which is missing from nix/vars/microvms.nix hosts.";
        }
      ]
      ++ lib.mapAttrsToList (vmName: _: {
        assertion = hostVms ? ${vmName};
        message = "microVM '${vmName}' declared on '${hostName}' is missing from nix/vars/microvms.nix (or assigned to a different host).";
      }) cfg.vms;

      boot.kernelParams =
        if hostCfg.iommu == "intel" then
          [
            "intel_iommu=on"
            "iommu=pt"
          ]
        else
          [
            "amd_iommu=on"
            "iommu=pt"
          ];

      boot.kernelModules = [ "vfio-pci" ];

      # Private host <-> microVM management bridge (no NAT; public traffic uses SR-IOV VFs).
      systemd.network.netdevs."microvm0".netdevConfig = {
        Kind = "bridge";
        Name = "microvm0";
      };

      systemd.network.networks."50-microvm0" = {
        matchConfig.Name = "microvm0";
        addresses = [
          {
            Address = "10.10.${toString hostCfg.hostIndex}.1/24";
          }
        ];
        networkConfig = {
          ConfigureWithoutCarrier = true;
        };
        linkConfig.RequiredForOnline = "no";
      };

      systemd.network.networks."55-microvm0-taps" = {
        matchConfig.Name = "vm-*";
        networkConfig = {
          Bridge = "microvm0";
          LinkLocalAddressing = "no";
        };
        # isolated bridge port: guests on microvm0 can only reach the host mgmt IP, never each other
        bridgeConfig.Isolated = true;
        linkConfig.RequiredForOnline = "no";
      };

      systemd.tmpfiles.rules = [
        "d /persist/microvms 0755 root root -"
        "d /persist/microvm-volumes 0755 root root -"
        "d /run/microvms 0755 root root -"
      ]
      ++ lib.mapAttrsToList (
        vmName: _: "d /persist/microvms/${vmName} 0700 root root -"
      ) cfg.vms
      ++ lib.mapAttrsToList (
        vmName: _: "d /persist/microvm-volumes/${vmName} 0770 microvm kvm -"
      ) cfg.vms;

      rv32ima.secrets.templates.${tsOauthSecret} = lib.mkIf tsAutoAuth.enable {
        contents = ''
          {{- with secret "${tsAutoAuth.secretPath}" -}}
          TS_OAUTH_CLIENT_ID={{ .Data.data.oauth_client_id }}
          TS_OAUTH_CLIENT_SECRET={{ .Data.data.oauth_client_secret }}
          {{- end -}}
        '';
        owner = "root";
        group = "root";
        mode = "0400";
      };

      microvm.vms = lib.mapAttrs (vmName: vmCfg: {
        inherit (vmCfg) autostart;
        pkgs = null;
        nixpkgs = inputs.nixpkgs;
        specialArgs = {
          inherit self inputs;
          vars = self.lib.vars;
          vars' = {
            system = pkgs.stdenv.hostPlatform.system;
            stateVersion = "26.05";
            inherit (hostVms.${vmName}) machineID;
          };
          platform = "nixos";
        };
        config = mkGuestModule vmName vmCfg;
      }) cfg.vms;

      systemd-nix =
        { systemd, ... }:
        {
          units =
            (lib.mapAttrs' (
              vmName: vmCfg:
              lib.nameValuePair "microvm-vf-mac-${vmName}.service" (mkVfMacUnit vmName vmCfg { inherit systemd; })
            ) cfg.vms)
            // (lib.mapAttrs' (
              vmName: _:
              lib.nameValuePair "microvm-ts-authkey-${vmName}.service" (mkTsAuthKeyUnit vmName { inherit systemd; })
            ) (lib.filterAttrs (vmName: _: vmUsesAutoAuth vmName) cfg.vms))
            // (lib.concatMapAttrs (
              vmName: _:
              lib.optionalAttrs (vmUsesAutoAuth vmName) (mkTsAuthKeyCleanupUnits vmName { inherit systemd; })
            ) cfg.vms);

          dropIns = lib.concatMapAttrs (
            vmName: _:
            {
              "microvm-pci-devices@${vmName}.service".vf-mac.Unit = {
                After = [ "microvm-vf-mac-${vmName}.service" ];
                Requires = [ "microvm-vf-mac-${vmName}.service" ];
              };
              "microvm@${vmName}.service" = {
                vf-mac.Unit = {
                  After = [ "microvm-vf-mac-${vmName}.service" ];
                  Requires = [ "microvm-vf-mac-${vmName}.service" ];
                };
              }
              // lib.optionalAttrs (vmUsesAutoAuth vmName) {
                ts-authkey.Unit = {
                  After = [ "microvm-ts-authkey-${vmName}.service" ];
                  Requires = [ "microvm-ts-authkey-${vmName}.service" ];
                };
                ts-authkey-cleanup.Unit = {
                  Wants = [ "microvm-ts-authkey-cleanup-${vmName}.timer" ];
                };
              };
            }
            // lib.optionalAttrs (vmUsesAutoAuth vmName) {
              "microvm-virtiofsd@${vmName}.service".ts-authkey.Unit = {
                After = [ "microvm-ts-authkey-${vmName}.service" ];
                Requires = [ "microvm-ts-authkey-${vmName}.service" ];
              };
            }
          ) cfg.vms;
        };
    })
  ];
}
