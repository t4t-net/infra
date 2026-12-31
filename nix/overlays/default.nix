{ inputs, ... }:
final: prev:
let
  inherit (prev.stdenv.hostPlatform) system;
  packagesDir = prev.lib.makeScope (extra: prev.newScope ({ inherit inputs; inherit (final) unstable; } // extra)) (
    self:
    (prev.lib.packagesFromDirectoryRecursive {
      inherit (self) callPackage;
      directory = ../packages;
    })
  );
in
{
  # merge into prev.rv32ima so dotfiles.overlays.default and infra compose cleanly
  rv32ima = (prev.rv32ima or { }) // packagesDir;

  # one shared nixpkgs-unstable instance per pkgs, instead of every module importing its own
  unstable =
    prev.unstable or (import inputs.nixpkgs-unstable {
      inherit system;
      config.allowUnfree = true;
    });

  lib = prev.lib // {
    toBase64 = final.callPackage ../lib/toBase64.nix { };
  };
}
