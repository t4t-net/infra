{
  config,
  lib,
  ...
}:
let
  torrentingPort = 50000;
  webuiPort = 8080;
  downloadDir = "/media/downloads/qbittorrent";
in
{
  options.rv32ima.services.qbittorrent.enable = lib.mkEnableOption "qBittorrent client";

  config = lib.mkIf config.rv32ima.services.qbittorrent.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/qBittorrent;
        mode = "0750";
        owner = "qbittorrent";
        group = "qbittorrent";
      }
    ];

    services.qbittorrent = {
      enable = true;
      inherit torrentingPort webuiPort;
    };
    services.qbittorrent.serverConfig = {
      LegalNotice.Accepted = true;
      BitTorrent.Session = {
        DefaultSavePath = downloadDir;
        Port = torrentingPort;
        MaxConnections = 4000;
        MaxConnectionsPerTorrent = 200;
        MaxUploads = 400;
        MaxActiveDownloads = 20;
        MaxActiveTorrents = -1;
        MaxActiveUploads = -1;
        QueueingSystemEnabled = false;
      };
      Preferences.WebUI = {
        # Only reachable thru tailscale serve, which proxies from localhost.
        # TODO(ellie): LocalHostAuth = false trusts every local process/tailscale
        # connection w/o auth; re-enable once a WebUI password/identity proxy is set up
        Address = "127.0.0.1";
        LocalHostAuth = false;
        ServerDomains = "qbittorrent.tail09d5b.ts.net;localhost;127.0.0.1";
      };
    };

    systemd-nix.dropIns."qbittorrent.service".t4t.Service = {
      # Group rw (0002) so qbittorrent + the *arrs (in qbittorrent group) can share downloads
      UMask = "0002";
      LimitNOFILE = 262144;
    };

    # *arrs need group access to qbittorrent's 0775 download tree; unpackerr's container
    # root can read/write regardless, and sets its own 0755/0644 extracted files.
    users.users =
      lib.optionalAttrs config.services.sonarr.enable { sonarr.extraGroups = [ "qbittorrent" ]; }
      // lib.optionalAttrs config.services.radarr.enable { radarr.extraGroups = [ "qbittorrent" ]; }
      // lib.optionalAttrs config.services.lidarr.enable { lidarr.extraGroups = [ "qbittorrent" ]; };

    systemd.tmpfiles.rules = [
      "d ${downloadDir} 0775 qbittorrent qbittorrent -"
    ];

    # The upstream openFirewall only does TCP, and we want uTP/DHT too
    networking.firewall.allowedTCPPorts = [ torrentingPort ];
    networking.firewall.allowedUDPPorts = [ torrentingPort ];

    rv32ima.machine.tailscale.services.qbittorrent = {
      port = webuiPort;
    };
  };
}
