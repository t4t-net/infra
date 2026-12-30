# rex-inbox hub: runs as a LaunchAgent so coding agents in Rex panes (local Mac,
# luna-sandbox via forwarded hub.sock, and remote `rex hosts` via inbox_rpc) can
# message each other, report finished summaries, and surface approvals/previews.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.rv32ima.services.rex-inbox;
  user = config.system.primaryUser;
  homeDir = "/Users/${user}";
  rexInbox = pkgs.rv32ima.rex-inbox;
  logFile = "${homeDir}/Library/Logs/rex-inbox.log";
in
{
  options.rv32ima.services.rex-inbox = {
    enable = lib.mkEnableOption "rex-inbox hub LaunchAgent for Rex agent messaging and inbox";
    app.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Install and auto-start the native Rex Inbox.app menu bar app";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        launchd.user.agents.rex-inbox = {
          serviceConfig = {
            ProgramArguments = [
              "${rexInbox}/bin/rex-inbox"
              "hub"
            ];
            EnvironmentVariables = {
              PATH = lib.concatStringsSep ":" [
                "${homeDir}/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS"
                "/etc/profiles/per-user/${user}/bin"
                "/run/current-system/sw/bin"
                "/opt/homebrew/bin"
                "/usr/local/bin"
                "/usr/bin"
                "/bin"
                "/usr/sbin"
                "/sbin"
              ];
            };
            RunAtLoad = true;
            KeepAlive = true;
            ThrottleInterval = 10;
            ProcessType = "Interactive";
            StandardOutPath = logFile;
            StandardErrorPath = logFile;
          };
        };
      }
      (lib.mkIf cfg.app.enable {
        # nix-darwin rsyncs .app bundles from systemPackages into /Applications/Nix Apps/
        # so macOS never slaps com.apple.macl onto /nix/store
        environment.systemPackages = [ pkgs.rv32ima.rex-inbox-app ];

        # point launchd at the stable /Applications/Nix Apps/ path (same pattern as aerospace.nix)
        launchd.user.agents.rex-inbox-app = {
          serviceConfig = {
            ProgramArguments = [
              "/Applications/Nix Apps/Rex Inbox.app/Contents/MacOS/RexInbox"
            ];
            RunAtLoad = true;
            KeepAlive = true;
            ThrottleInterval = 10;
            ProcessType = "Interactive";
          };
        };
      })
    ]
  );
}
