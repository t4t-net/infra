# nix-socket-proxy: bypass ai-sandbox restrictions without ssh/sshd!!
# authenticates localhost tcp connections with a per-launch 256-bit token (0600 env/token
# inside a 0700 dir) before bridging to /nix/var/nix/daemon-socket/socket

{
  config,
  pkgs,
  ...
}:

let
  user = config.system.primaryUser;
  proxyDir = "/tmp/ds-nix-proxy-${user}";
  proxyPort = 3939;
  pluginPath = "${pkgs.rv32ima.lix-tcp-store}/lib/liblix-tcp-store${pkgs.stdenv.hostPlatform.extensions.sharedLibrary}";
  startScript = pkgs.writeShellScript "start-nix-socket-proxy" ''
    set -euo pipefail

    PROXY_DIR="${proxyDir}"
    TOKEN_FILE="$PROXY_DIR/token"
    ENV_FILE="$PROXY_DIR/env"

    mkdir -p "$PROXY_DIR"
    chmod 700 "$PROXY_DIR"

    TOKEN=$(${pkgs.openssl}/bin/openssl rand -hex 32)
    printf '%s\n' "$TOKEN" > "$TOKEN_FILE"
    chmod 600 "$TOKEN_FILE"

    {
      printf "export NIX_TCP_TOKEN='%s'\n" "$TOKEN"
      cat <<'EOF'
    export NIX_REMOTE='tcp://127.0.0.1:${toString proxyPort}'
    export NIX_CONFIG="plugin-files = ${pluginPath}''${NIX_CONFIG:+
    $NIX_CONFIG}"
    EOF
    } > "$ENV_FILE"
    chmod 600 "$ENV_FILE"

    echo "proxying 127.0.0.1:${toString proxyPort} -> /nix/var/nix/daemon-socket/socket (token auth enabled)"
    echo "  env: source $ENV_FILE"

    exec ${pkgs.rv32ima.lix-tcp-store}/bin/nix-socket-proxy \
      "${toString proxyPort}" \
      "/nix/var/nix/daemon-socket/socket" \
      "$TOKEN_FILE"
  '';
in
{
  launchd.user.agents.nix-socket-proxy = {
    serviceConfig = {
      ProgramArguments = [ "${startScript}" ];
      RunAtLoad = true;
      KeepAlive = true;
      StandardOutPath = "${proxyDir}/launchd.stdout.log";
      StandardErrorPath = "${proxyDir}/launchd.stderr.log";
    };
  };
}
