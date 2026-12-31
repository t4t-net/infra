{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.rv32ima.machine.tailscale;
in
{
  options = {
    rv32ima.machine.tailscale.enable = lib.mkEnableOption "tailscale";
    rv32ima.machine.tailscale.services = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { config, ... }:
          {
            options = {
              name = lib.mkOption {
                type = lib.types.str;
                default = config._module.args.name;
              };
              listenTypes = lib.mkOption {
                type = lib.types.listOf (
                  lib.types.submodule {
                    options = {
                      type = lib.mkOption {
                        type = lib.types.str;
                      };
                      port = lib.mkOption {
                        type = lib.types.port;
                      };
                      targetPort = lib.mkOption {
                        type = lib.types.port;
                      };
                    };
                  }
                );
                default = [
                  {
                    type = "https";
                    port = 443;
                    targetPort = config.port;
                  }
                ];
              };
              tag = lib.mkOption {
                type = lib.types.str;
                default = config.name;
              };
              # Kept for backwards compatibility
              port = lib.mkOption {
                type = lib.types.port;
              };
              targetUnit = lib.mkOption {
                type = lib.types.str;
                default = "${config.name}.service";
              };
            };

          }
        )
      );
      default = { };
    };

    rv32ima.machine.tailscale.tags = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "tag:.+");
      default = [ ];
      example = [
        "tag:server"
        "tag:monitoring"
      ];
      description = "Tailscale tags to reconcile onto this host (matched by networking.hostName).";
    };

    rv32ima.machine.tailscale.nodeId = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional pinned Tailscale nodeId (e.g. from `tailscale status --json` or Tailscale API) so tailscale-acl-sync binds tags to an immutable node identity instead of hostname.";
    };

    rv32ima.machine.tailscale.userspaceNetworking = {
      enable = lib.mkEnableOption "userspace-networking Tailscale (no tun interface, no kernel routes, outbound HTTP proxy)";
      outboundHttpProxyListen = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "localhost:1055";
        description = "Listen address passed to --outbound-http-proxy-listen when userspaceNetworking is enabled.";
      };
    };

    rv32ima.machine.tailscale.autoApproveServices = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Automatically add autoApprovers.services entries for each declared tailscale service using this host's tags.";
    };

    rv32ima.machine.tailscale.policy = {
      tagOwners = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = { };
        example = {
          "tag:monitoring" = [ "autogroup:admin" ];
        };
        description = "Tailscale tagOwners entries contributed by this host.";
      };

      grants = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
        example = [
          {
            src = [ "tag:monitoring" ];
            dst = [ "tag:server" ];
            ip = [ "tcp:9100" ];
          }
        ];
        description = "Tailscale grants entries contributed by this host.";
      };

      acls = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
        description = "Legacy Tailscale ACL entries contributed by this host (prefer grants).";
      };

      ssh = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
        description = "Tailscale SSH rules contributed by this host.";
      };

      hosts = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = "Named host/CIDR aliases contributed to the Tailscale policy.";
      };

      tests = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
        description = "Tailscale policy test assertions contributed by this host.";
      };

      autoApprovers = {
        routes = lib.mkOption {
          type = lib.types.attrsOf (lib.types.listOf lib.types.str);
          default = { };
          description = "Tailscale autoApprovers.routes entries contributed by this host.";
        };

        exitNode = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Tailscale autoApprovers.exitNode entries contributed by this host.";
        };

        services = lib.mkOption {
          type = lib.types.attrsOf (lib.types.listOf lib.types.str);
          default = { };
          description = "Tailscale autoApprovers.services entries contributed by this host.";
        };
      };
    };
  };

  config = lib.mkIf config.rv32ima.machine.tailscale.enable {
    services.tailscale.enable = true;
    services.tailscale.package = pkgs.unstable.tailscale;

    services.tailscale.openFirewall = !cfg.userspaceNetworking.enable;
    services.tailscale.useRoutingFeatures = lib.mkIf (!cfg.userspaceNetworking.enable) "both";
    services.tailscale.extraSetFlags = lib.mkIf (!cfg.userspaceNetworking.enable) [ "--accept-routes" ];
    networking.firewall.trustedInterfaces = lib.mkIf (!cfg.userspaceNetworking.enable) [ "tailscale0" ];

    services.tailscale.interfaceName = lib.mkIf cfg.userspaceNetworking.enable "userspace-networking";
    services.tailscale.extraDaemonFlags = lib.mkIf cfg.userspaceNetworking.enable (
      lib.optional (
        cfg.userspaceNetworking.outboundHttpProxyListen != null
      ) "--outbound-http-proxy-listen=${cfg.userspaceNetworking.outboundHttpProxyListen}"
    );

    systemd-nix =
      { systemd, ... }:
      {
        units = lib.concatMapAttrs (
          _:
          {
            name,
            tag,
            targetUnit,
            listenTypes,
            # Ignore the port argument we get
            ...
          }:
          builtins.listToAttrs (
            map (
              x:
              lib.nameValuePair "${name}-serve-${toString x.targetPort}.service" {
                Unit = {
                  Description = "Expose ${name} (${toString x.targetPort}) via Tailscale Serve";
                  After = [
                    targetUnit
                    "tailscaled.service"
                  ];
                  Wants = [ "tailscaled.service" ];
                  BindsTo = [ targetUnit ];
                };
                Service = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  ExecStart = systemd.script {
                    inherit pkgs;
                    name = "${name}-serve";
                    runtimeInputs = [
                      config.services.tailscale.package
                      pkgs.flock
                    ];
                    text = ''
                      tailscale wait
                      flock /tmp/tailscale-serve.lock -c "tailscale serve --service=svc:${tag} --${x.type}=${toString x.port} ${builtins.toString x.targetPort}"
                    '';
                  };
                  ExecStop = systemd.script {
                    inherit pkgs;
                    name = "${name}-serve-clear";
                    runtimeInputs = [
                      config.services.tailscale.package
                      pkgs.flock
                    ];
                    text = ''
                      flock /tmp/tailscale-serve.lock -c "tailscale serve --service=svc:${tag} --${x.type}=${toString x.port} off"
                    '';
                  };
                };
                Install.WantedBy = [
                  "multi-user.target"
                  targetUnit
                ];
              }
            ) listenTypes
          )
        ) config.rv32ima.machine.tailscale.services;
      };
  };
}
