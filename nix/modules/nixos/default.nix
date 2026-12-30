{ lib, ... }:
let
  # Auto-import every option-gated NixOS machine and service module by real path
  # so every `rv32ima.*` option exists on every host and NixOS deduplicates imports.
  # Image/installer/opt-in modules with unconditional top-level imports stay exposed
  # explicitly via flake `nixosModules`.
  excludedTopLevel = [
    "base.nix"
    "default.nix"
    "digitalocean-image.nix"
    "home-manager.nix"
    "iso.nix"
    "microvm.nix"
    "netboot.nix"
    "secureboot.nix"
    "vscode-server.nix"
  ];

  discoverDir =
    dir: excluded:
    lib.pipe (builtins.readDir dir) [
      (lib.filterAttrs (
        name: type:
        !(builtins.elem name excluded)
        && (
          (type == "regular" && lib.hasSuffix ".nix" name)
          || (type == "directory" && builtins.pathExists (dir + "/${name}/default.nix"))
        )
      ))
      (lib.mapAttrsToList (
        name: type: if type == "directory" then dir + "/${name}/default.nix" else dir + "/${name}"
      ))
    ];
in
{
  imports = (discoverDir ./. excludedTopLevel) ++ (discoverDir ./services [ ]);
}
