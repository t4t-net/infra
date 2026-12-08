# rex-socket-proxy: th other half of bypassing ai-sandbox!!
# socat forwards a localhost tcp port 2 rex's unix socket, since sandboxed shells cant touch unix sockets

{
  config,
  pkgs,
  ...
}:

let
  user = config.system.primaryUser;
  proxyPort = 3940;
  logFile = "/tmp/rex-socket-proxy-${user}.log";
  startScript = pkgs.writeShellScript "start-rex-socket-proxy" ''
    set -euo pipefail

    # th space in "Application Support" is why this is quoted so carefully >,<
    REX_SOCK="$HOME/Library/Application Support/rex/server.sock"

    echo "proxying 127.0.0.1:${toString proxyPort} -> $REX_SOCK"

    # fork = one socat per connection, so th rex server can restart w/o killing th proxy
    # (socat only dials th unix socket wen a client connects, so it doesnt matter if rex isnt up yet)
    exec ${pkgs.socat}/bin/socat \
      "TCP-LISTEN:${toString proxyPort},bind=127.0.0.1,reuseaddr,fork" \
      "UNIX-CONNECT:$REX_SOCK"
  '';
in
{
  launchd.user.agents.rex-socket-proxy = {
    serviceConfig = {
      ProgramArguments = [ "${startScript}" ];
      RunAtLoad = true;
      KeepAlive = true;
      StandardOutPath = logFile;
      StandardErrorPath = logFile;
    };
  };
}
