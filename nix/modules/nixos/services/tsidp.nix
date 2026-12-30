{
  config,
  lib,
  ...
}:
{
  options.rv32ima.services.tsidp.enable = lib.mkEnableOption "Tailscale OIDC identity provider (tsidp)";

  config = lib.mkIf config.rv32ima.services.tsidp.enable {
    services.tsidp = {
      enable = true;
      settings = {
        hostName = "tsidp";
      };
    };
  };
}
