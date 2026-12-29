{
  pkgs,
  options,
  config,
  lib,
  ...
}:
let
  useBao = config.rv32ima.secrets.enable;
  pwPath = config.rv32ima.secrets.templates."users/chloe/password".path;
in
{
  config = {
    rv32ima.secrets.templates."users/chloe/password" = lib.mkIf useBao {
      contents = ''{{- with secret "kv/data/shared/users" -}}{{ .Data.data.chloe_password }}{{- end -}}'';
      postCommands = [
        ''printf 'chloe:%s\n' "$(${pkgs.coreutils}/bin/cat ${lib.escapeShellArg pwPath})" | ${pkgs.shadow}/bin/chpasswd -e''
      ];
    };

    users.users."chloe" = {
      openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGPUAs4RQBUriBrp7rv2cepCve5eIo6uqFfgs7oPqV9Q" # 1Password -> 'Primary SSH key'
        "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIJtlo9dfoKwUfxp4IabM/9IpBHurAVGGAajY6sCzShmBAAAABHNzaDo= eford@eford-20RW02G" # Pinterest Laptop Yubikey
      ];
      home = "/home/chloe";
      createHome = true;
      extraGroups = [
        "wheel"
        "trusted"
      ];
      isNormalUser = true;
      hashedPasswordFile = lib.mkIf useBao pwPath;
    };
  };

}
