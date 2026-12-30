{
  pkgs,
  config,
  lib,
  ...
}:
{
  options.rv32ima.machine.updateDotfiles.enable = lib.mkEnableOption "periodic ~/.dotfiles git sync timer";

  config = lib.mkIf config.rv32ima.machine.updateDotfiles.enable {
    systemd-nix =
      { systemd, ... }:
      {
        units = {
          "update-dotfiles.timer" = {
            Unit.Description = "Periodic ~/.dotfiles git sync";
            Timer = {
              OnBootSec = "1m";
              OnUnitActiveSec = "1m";
              Unit = "update-dotfiles.service";
            };
            Install.WantedBy = [ "timers.target" ];
          };

          "update-dotfiles.service" = {
            Unit = {
              Description = "Sync ~/.dotfiles from GitHub";
              Requires = [
                "network.target"
                "network-online.target"
              ];
              After = [
                "network.target"
                "network-online.target"
              ];
            };
            Service = {
              Type = "oneshot";
              User = "ellie";
              Environment.GIT_CONFIG_GLOBAL = "/dev/null";
              ExecStart = systemd.script {
                inherit pkgs;
                name = "update-dotfiles";
                runtimeInputs = [ pkgs.git ];
                text = ''
                  DOTFILES_DIR="${config.users.users."ellie".home}/.dotfiles"
                  if [ ! -d "$DOTFILES_DIR" ]; then
                    git clone --depth=1 https://github.com/rv32ima/dotfiles.git "$DOTFILES_DIR"
                  fi
                  cd "$DOTFILES_DIR"
                  git fetch --all
                  git reset --hard origin/main
                '';
              };
            };
          };
        };
      };
  };
}
