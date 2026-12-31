{
  inputs,
  pkgs,
  ...
}:
{
  config = {
    rv32ima.secrets.userPasswords.ellie = { };

    # home defaults to /home/ellie via isNormalUser
    users.users."ellie" = {
      isNormalUser = true;
      shell = pkgs.fish;
      createHome = true;
      extraGroups = [
        "wheel"
        "trusted"
      ];
      openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGPUAs4RQBUriBrp7rv2cepCve5eIo6uqFfgs7oPqV9Q" # 1Password -> 'Primary SSH key'
        "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIJtlo9dfoKwUfxp4IabM/9IpBHurAVGGAajY6sCzShmBAAAABHNzaDo= eford@eford-20RW02G" # Pinterest Laptop Yubikey
      ];
      openssh.authorizedPrincipals = [
        "ellie"
        "me@ellie.fm"
      ];
    };

    # home.stateVersion is per-host state, so it's set by nixos/home-manager.nix from vars'
    home-manager.users."ellie".imports = [
      inputs.dotfiles.homeManagerModules.ellie
    ];
  };
}
