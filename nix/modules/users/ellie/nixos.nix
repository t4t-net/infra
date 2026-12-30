{
  ...
}:
{
  config = {
    rv32ima.secrets.userPasswords.ellie = { };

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
    };
  };
}
