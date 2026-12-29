{
  config,
  lib,
  pkgs,
  ...
}:
let
  useBao = config.rv32ima.secrets.enable;
  pwPath = config.rv32ima.secrets.templates."users/ellie/password".path;
in
{
  config = {
    rv32ima.secrets.templates."users/ellie/password" = lib.mkIf useBao {
      contents = ''{{- with secret "kv/data/shared/users" -}}{{ .Data.data.ellie_password }}{{- end -}}'';
      postCommands = [
        ''printf 'ellie:%s\n' "$(${pkgs.coreutils}/bin/cat ${lib.escapeShellArg pwPath})" | ${pkgs.shadow}/bin/chpasswd -e''
      ];
    };

    # home defaults to /home/ellie via isNormalUser
    users.users."ellie" = {
      isNormalUser = true;
      extraGroups = [
        "wheel"
        "trusted"
      ];
      openssh.authorizedPrincipals = [
        "ellie"
        "me@ellie.fm"
      ];
      hashedPasswordFile = lib.mkIf useBao pwPath;
    };
  };
}
