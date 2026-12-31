{
  config,
  inputs,
  lib,
  vars',
  ...
}:
{
  imports = [
    inputs.home-manager.nixosModules.home-manager
  ];

  config = {
    programs.fish.enable = true;
    programs.fish.useBabelfish = true;

    home-manager.useGlobalPkgs = true;
    home-manager.useUserPackages = true;
    home-manager.extraSpecialArgs = {
      inherit inputs;
    };
    home-manager.sharedModules = [
      # th hm manpage evals every hm option 2 render docs, per user, on every host eval
      { manual.manpages.enable = false; }
      # hm state lives on th host, so default it 2 th host's stateVersion
      { home.stateVersion = lib.mkDefault vars'.stateVersion; }
    ];
    home-manager.users."${config.system.primaryUser}".imports = [
      inputs.dotfiles.homeManagerModules.server
    ];
  };
}
