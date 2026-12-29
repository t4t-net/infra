{
  config,
  lib,
  pkgs,
  ...
}:
let
  useBao = config.rv32ima.secrets.enable;
  pwPath = config.rv32ima.secrets.templates."users/root/password".path;
in
{
  rv32ima.secrets.templates."users/root/password" = lib.mkIf useBao {
    contents = ''{{- with secret "kv/data/shared/users" -}}{{ .Data.data.root_password }}{{- end -}}'';
    postCommands = [
      ''printf 'root:%s\n' "$(${pkgs.coreutils}/bin/cat ${lib.escapeShellArg pwPath})" | ${pkgs.shadow}/bin/chpasswd -e''
    ];
  };

  users.users."root" = {
    home = "/root";
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGPUAs4RQBUriBrp7rv2cepCve5eIo6uqFfgs7oPqV9Q" # 1Password -> 'Primary SSH key'
    ];
    openssh.authorizedPrincipals = [
      "ellie"
      "me@ellie.fm"
    ];
    createHome = true;
    hashedPasswordFile = lib.mkIf useBao pwPath;
  };
}
