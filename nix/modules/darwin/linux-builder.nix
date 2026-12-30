{
  config,
  pkgs,
  ...
}:
{
  config = {
    nix.linux-builder = {
      enable = true;
      package = pkgs.darwin.linux-builder-vz;
      systems = [
        "aarch64-linux"
      ];
      config = {
        virtualisation.cores = config.nix.settings.max-jobs or 8;
        virtualisation.darwin-builder = {
          memorySize = 8 * 1024;
          diskSize = 40 * 1024;
        };
      };
    };
    nix.distributedBuilds = true;
  };
}
