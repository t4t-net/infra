{
  config,
  lib,
  ...
}:
{
  config = {
    nix.linux-builder.enable = true;
    # qemu's mach-virt with gic-version=2 caps smp at 8 cores
    nix.linux-builder.config.virtualisation.cores = lib.min (config.nix.settings.max-jobs or 8) 8;
    nix.linux-builder.systems = [
      "aarch64-linux"
    ];
    nix.distributedBuilds = true;
  };
}
