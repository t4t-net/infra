{
  config,
  pkgs,
  ...
}:
{
  home-manager.users."${config.system.primaryUser}" =
    { config, lib, ... }:
    {
      home.packages = [
        pkgs.unstable.antigravity-cli
      ];

      # agy custom agents (system-prompt level, avoids GEMINI.md's 24 KB rule cap)
      home.file.".gemini/config/agents".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/agents";

      # _EXEBOX (agy's terminal sandbox) bind-mounts /usr nd /nix/store, not /run/current-system/sw/bin
      # or ~/.nix-profile/bin, so default it off on nixos while leaving ellie's other settings alone
      home.activation.agyNixOsSettings = lib.mkIf pkgs.stdenv.isLinux (
        lib.hm.dag.entryAfter [ "linkGeneration" ] ''
          settings="${config.home.homeDirectory}/.gemini/antigravity-cli/settings.json"
          run mkdir -p "$(dirname "$settings")"
          current=$([ -s "$settings" ] && cat "$settings" || echo '{}')
          merged=$(${pkgs.jq}/bin/jq 'if has("enableTerminalSandbox") then . else .enableTerminalSandbox = false end' <<<"$current")
          run ${pkgs.bash}/bin/bash -c 'printf "%s\n" "$1" > "$2"' _ "$merged" "$settings"
        ''
      );
    };
}
