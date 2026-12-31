{
  pkgs,
  ...
}:
{
  nix.package = pkgs.lixPackageSets.latest.lix;

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    # Don't cache tarballs so that we can pull updates to flakes quicker
    tarball-ttl = 0;
    # Only accept store paths signed by trusted keys
    require-sigs = true;
  };
}
