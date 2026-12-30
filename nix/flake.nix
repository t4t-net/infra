{
  description = "t4t.net infrastructure";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixpkgs-darwin.url = "github:NixOS/nixpkgs/nixpkgs-26.11";
    flake-utils.url = "github:numtide/flake-utils";
    flake-parts.url = "github:hercules-ci/flake-parts";
    nix-darwin = {
      url = "github:nix-darwin/nix-darwin/nix-darwin-26.11";
      inputs.nixpkgs.follows = "nixpkgs-darwin";
    };
    nix-homebrew = {
      url = "github:zhaofengli-wip/nix-homebrew";
    };
    homebrew-core = {
      url = "github:homebrew/homebrew-core";
      flake = false;
    };
    homebrew-cask = {
      url = "github:homebrew/homebrew-cask";
      flake = false;
    };
    homebrew-bundle = {
      url = "github:homebrew/homebrew-bundle";
      flake = false;
    };
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    zig2nix = {
      url = "github:rv32ima/zig2nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
      inputs.flake-utils.follows = "flake-utils";
    };
    zls = {
      url = "github:zigtools/zls/0.16.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    vscode-server = {
      url = "github:nix-community/nixos-vscode-server";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-wsl = {
      url = "github:nix-community/NixOS-WSL/main";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # colmena's own nixpkgs + stable (nixos-25.05) pins never got bumped nd carried cves,, we
    # build it thru th overlay anyway so just hand it ours
    colmena = {
      url = "github:zhaofengli/colmena";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.stable.follows = "nixpkgs";
    };
    darwin-ssh-askpass = {
      url = "github:theseal/homebrew-ssh-askpass";
      flake = false;
    };
    lanzaboote.url = "github:rv32ima/lanzaboote";
    lanzaboote.inputs.nixpkgs.follows = "nixpkgs";
    copyparty.url = "github:9001/copyparty";
    copyparty.inputs.nixpkgs.follows = "nixpkgs";
    dotfiles = {
      url = "github:rv32ima/dotfiles";
      flake = false;
    };
    nocturne = {
      url = "github:rv32ima/nocturne";
      flake = false;
    };
    cratehound = {
      url = "github:rv32ima/cratehound";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
      inputs.flake-utils.follows = "flake-utils";
    };
    pawsoul = {
      url = "github:rv32ima/pawsoul";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
      inputs.flake-utils.follows = "flake-utils";
    };
    hermes-agent.url = "github:NousResearch/hermes-agent/v0.22.5";
    # prebuilt release binary patched against its own nixpkgs (pam runpath etc), so no follows
    rex.url = "https://pkgs.superlogical.com/rex/nix/preview.tar.gz";
    # self-contained npins flake (brings its own zig 0.17.1), no inputs 2 follow;
    # fork branch combining psyclyx/fix#87 (runCommand double-free + tar decompressors)
    # and our shutdown/speculation hang fix until both land upstream
    fix.url = "github:rv32ima/fix/rv32ima-infra";

    nixos-hardware = {
      url = "github:NixOS/nixos-hardware";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-sn2410 = {
      url = "github:t4t-net/nixos-sn2410";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    systemd-nix = {
      url = "github:lucperkins/systemd.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      flake-parts,
      nix-darwin,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } (
      { inputs, ... }:
      {
        systems = [
          "x86_64-linux"
          "aarch64-linux"
          "aarch64-darwin"
        ];

        flake =
          let
            inherit (inputs) colmena;
            lib = nixpkgs.lib;

            getMachineFiles =
              type:
              builtins.attrNames (lib.filterAttrs (_: v: v == "directory") (builtins.readDir ./machines/${type}));

            nixosMachineFiles = getMachineFiles "nixos";
            darwinMachineFiles = getMachineFiles "darwin";
          in
          {
            darwinConfigurations = builtins.listToAttrs (
              map (hostName: {
                name = hostName;
                value = self.lib.darwinSystem' hostName ./machines/darwin/${hostName}/default.nix;
              }) darwinMachineFiles
            );

            nixosConfigurations = builtins.listToAttrs (
              builtins.concatLists (
                map (
                  hostName:
                  (
                    if builtins.pathExists ./machines/nixos/${hostName}/default.nix then
                      [
                        {
                          name = hostName;
                          value = self.lib.nixosSystem' hostName ./machines/nixos/${hostName}/default.nix;
                        }
                      ]
                    else
                      [ ]
                  )
                  ++ (
                    if builtins.pathExists ./machines/nixos/${hostName}/installer.nix then
                      [
                        {
                          name = "${hostName}-installer";
                          value = self.lib.nixosSystem' hostName ./machines/nixos/${hostName}/installer.nix;

                        }

                      ]
                    else
                      [ ]
                  )
                ) nixosMachineFiles
              )
            )
            // {
              luna-sandbox = nixpkgs.lib.nixosSystem {
                system = "aarch64-linux";
                specialArgs = { inherit self inputs; };
                modules = [ ./machines/microvm/luna-sandbox.nix ];
              };
            };

            colmenaHive = colmena.lib.makeHive self.outputs.colmena;

            colmena =
              let
                blacklistedNodes = [
                  "nixos-netboot"
                  "ca-node"
                  "luna-sandbox"
                ];
                conf = lib.attrsets.filterAttrs (
                  name: _:
                  (lib.strings.hasSuffix "-installer" name) == false && (builtins.elem name blacklistedNodes) == false
                ) inputs.self.nixosConfigurations;
              in
              {
                meta = {
                  nixpkgs = import nixpkgs {
                    system = "x86_64-linux";
                  };
                  nodeSpecialArgs = builtins.mapAttrs (_: value: value._module.specialArgs) conf;
                  nodeNixpkgs = builtins.mapAttrs (_: value: value.pkgs) conf;
                };
              }
              // (builtins.mapAttrs (name: value: {
                imports = value._module.args.modules ++ [
                  # colmena runs eval-config with plain nixpkgs lib, which lacks the flake's version info
                  # that nixpkgs.lib.nixosSystem adds. without this every node evaluates to a
                  # "26.05pre-git" system that doesn't match what hydra built and cached
                  { system.nixos = { inherit (value.config.system.nixos) versionSuffix revision; }; }
                ];
                deployment = self.lib.vars.machines.${name}.deployment or { };
              }) conf);

            hydraJobs = {
              legacyPackages.x86_64-linux = self.legacyPackages.x86_64-linux;
              packages.x86_64-linux =
                let
                  pkgs = import inputs.nixpkgs {
                    system = "x86_64-linux";
                    overlays = builtins.attrValues inputs.self.overlays;
                  };
                in
                {
                  inherit (pkgs) colmena;
                };
              nixos =
                let
                  excludedFromHydra = [
                    "nixos-iso"
                    "nixos-netboot"
                  ];
                  hydraMachines = builtins.filter (m: !(builtins.elem m excludedFromHydra)) nixosMachineFiles;
                  mkClosure =
                    machine:
                    let
                      build = self.nixosConfigurations.${machine}.config.system.build;
                    in
                    if machine == "digitalocean-base" then build.digitalOceanImage else build.toplevel;
                  # most installers r netboot, but some (ghostholding) r isos
                  mkInstaller =
                    machine:
                    let
                      build = self.nixosConfigurations.${machine}.config.system.build;
                    in
                    build.netboot or build.isoImage;
                in
                lib.mergeAttrsList (
                  map (
                    machine:
                    (lib.optionalAttrs (builtins.pathExists ./machines/nixos/${machine}/default.nix) {
                      "${machine}" = mkClosure machine;
                    })
                    // (lib.optionalAttrs (builtins.pathExists ./machines/nixos/${machine}/installer.nix) {
                      "${machine}-installer" = mkInstaller "${machine}-installer";
                    })
                  ) hydraMachines
                );
            };

            lib = {
              vars = {
                machines = import ./vars/machines.nix inputs;
                microvms = import ./vars/microvms.nix { inherit lib; };
              };

              tailscaleDesired = (import ./lib/tailscalePolicy.nix { inherit lib; }) self.nixosConfigurations;

              machineAsBuilder =
                machineName:
                let
                  vars' = self.lib.vars.machines.${machineName};
                  toBase64 = import ./lib/toBase64.nix { inherit lib; };
                in
                if vars' ? build then
                  {
                    inherit (vars'.build)
                      maxJobs
                      sshUser
                      supportedFeatures
                      speedFactor
                      ;
                    inherit (vars') system;
                    hostName = machineName;
                    publicHostKey = toBase64 vars'.sshPublicKey;
                    sshKey = "/etc/nix/builder_ed25519";
                    protocol = "ssh";
                    mandatoryFeatures = [ ];
                  }
                else
                  lib.assertMsg false "machineAsBuilder must be called on a machine that has a build section";

              nixosSystem =
                machineName: self.lib.nixosSystem' machineName ./machines/nixos/${machineName}/configuration.nix;

              nixosSystem' =
                machineName: machineModule:
                nixpkgs.lib.nixosSystem {
                  modules = [
                    { networking.hostName = machineName; }
                    self.nixosModules.base
                    machineModule
                  ];
                  specialArgs = {
                    inherit self inputs;
                    vars = self.lib.vars;
                    vars' = self.lib.vars.machines.${machineName} or { };
                    # lets modules pick platform-specific files via imports (which can't look at config)
                    platform = "nixos";
                  };
                };

              darwinSystem =
                machineName: self.lib.darwinSystem' machineName ./machines/${machineName}/configuration.nix;

              darwinSystem' =
                machineName: machineModule:
                nix-darwin.lib.darwinSystem {
                  modules = [
                    { networking.hostName = machineName; }
                    self.darwinModules.base
                    machineModule
                  ];
                  specialArgs = {
                    inherit self inputs;
                    vars = self.lib.vars;
                    vars' = self.lib.vars.machines.${machineName} or { };
                    platform = "darwin";
                  };
                };

            };

            nixosModules = {
              base = ./modules/nixos/base.nix;
              digitalocean-image = ./modules/nixos/digitalocean-image.nix;
              home-manager = ./modules/nixos/home-manager.nix;
              home-manager-agy = ./modules/home-manager/agy.nix;
              iso = ./modules/nixos/iso.nix;
              netboot = ./modules/nixos/netboot.nix;
              secureboot = ./modules/nixos/secureboot.nix;
              shared-nix-config = ./modules/shared/nix-config.nix;
              shared-nixpkgs = ./modules/shared/nixpkgs.nix;
              user-chloe = ./modules/users/chloe/default.nix;
              user-ellie = ./modules/users/ellie/default.nix;
              user-root = ./modules/users/root/default.nix;
              vscode-server = ./modules/nixos/vscode-server.nix;
            };

            darwinModules = {
              base = ./modules/darwin/base.nix;
              linux-builder = ./modules/darwin/linux-builder.nix;
              nix-socket-proxy = ./modules/darwin/nix-socket-proxy.nix;
              rex-socket-proxy = ./modules/darwin/rex-socket-proxy.nix;
              user-eford = ./modules/users/eford/default.nix;
              user-ellie = ./modules/users/ellie/default.nix;
              workstation = ./modules/darwin/workstation.nix;
            };

            overlays = {
              default = import ./overlays/default.nix { inherit inputs; };
              colmena = inputs.colmena.overlays.default;
              copyparty = inputs.copyparty.overlays.default;
            };
          };

        perSystem =
          {
            system,
            ...
          }:
          let
            pkgs = import inputs.nixpkgs {
              inherit system;
              overlays = builtins.attrValues inputs.self.overlays;
            };
          in
          {
            legacyPackages = {
              inherit (pkgs) rv32ima;
            };

            packages = {
              inherit (pkgs.rv32ima) certd tailscale-acl-sync;
              tailscale-desired-json = (pkgs.formats.json { }).generate "tailscale-desired.json" self.lib.tailscaleDesired;
            }
            // pkgs.lib.optionalAttrs (system == "aarch64-darwin") {
              inherit (pkgs.rv32ima) luna-vm;
            }
            // pkgs.lib.optionalAttrs (system == "aarch64-linux") {
              # every aarch64-linux drv microvm.runner.vfkit references, so CI can build + cache
              # luna-sandbox on native arm64 without needing a darwin host 4 th vfkit wrapper
              luna-sandbox-guest =
                let
                  cfg = self.nixosConfigurations.luna-sandbox.config;
                  guestPkgs = self.nixosConfigurations.luna-sandbox.pkgs;
                in
                pkgs.linkFarm "luna-sandbox-guest" {
                  kernel = cfg.system.build.kernel;
                  initrd = cfg.system.build.initialRamdisk;
                  toplevel = cfg.system.build.toplevel;
                  closure-info = guestPkgs.closureInfo { rootPaths = [ cfg.system.build.toplevel ]; };
                  store-disk = cfg.microvm.storeDisk;
                };
            };

            devShells.default = pkgs.rv32ima.shell;
          };
      }
    );
}
