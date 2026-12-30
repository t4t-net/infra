{ config, ... }:
{
  home-manager.users."${config.system.primaryUser}" =
    { config, ... }:
    {
      # symlink init.lua specifically (not all of ~/.config/rex) so rex-inbox.lua
      # and any runtime files Rex keeps under ~/.config/rex/ stay untouched
      home.file.".config/rex/init.lua".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/rex/init.lua";
    };
}
