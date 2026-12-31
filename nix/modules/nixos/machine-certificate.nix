{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.rv32ima.machine.certificate;
  fqdn = "${config.networking.hostName}.${config.networking.domain}";
  tailnetFqdn = "${config.networking.hostName}.tail09d5b.ts.net";

  # Host key path varies when impermanence moves keys to /persist/etc/ssh/
  ed25519HostKey = lib.findFirst (k: k.type == "ed25519") null config.services.openssh.hostKeys;
  sshHostKeyPath =
    if ed25519HostKey != null then ed25519HostKey.path else "/etc/ssh/ssh_host_ed25519_key";

  domains = [
    fqdn
    tailnetFqdn
  ]
  ++ cfg.extraDomainNames;

  sshPrincipals = [
    fqdn
    config.networking.hostName
    tailnetFqdn
  ]
  ++ cfg.extraSshPrincipals;

  certdConfig = {
    ca_url = cfg.caUrl;
    root_ca_path = "${cfg.rootCA}";
    state_dir = cfg.stateDir;
    group = cfg.group;
    metrics_listen_addr = cfg.metricsListenAddr;
    ready_target = cfg.readyTarget;
    check_every = cfg.checkEvery;
    http_timeout = "30s";
    x509 = {
      directory_url = cfg.directoryUrl;
      email = cfg.email;
      domains = domains;
      http01_listen_addr = cfg.http01ListenAddr;
      renew_before_frac = 1.0 / 3.0;
      seed_from_dir = lib.optionalString (cfg.seedFromDir != null) cfg.seedFromDir;
      reload_units = cfg.reloadUnits;
    };
    ssh = {
      host_key_path = sshHostKeyPath;
      host_pub_key_path = "${sshHostKeyPath}.pub";
      cert_path = "${sshHostKeyPath}-cert.pub";
      host_ca_pub_path = "${cfg.sshHostCA}";
      key_id = fqdn;
      principals = sshPrincipals;
      x5c_provisioner = "x5c";
      sshpop_provisioner = "sshpop";
      renew_before_frac = 1.0 / 3.0;
      reload_units = [ "sshd.service" ];
    };
  };

  configFile = (pkgs.formats.json { }).generate "certd.json" certdConfig;
in
{
  options.rv32ima.machine.certificate = {
    enable = lib.mkEnableOption "the certd machine X.509 and SSH host certificate daemon";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.rv32ima.certd;
      defaultText = lib.literalExpression "pkgs.rv32ima.certd";
      description = "The certd package to run.";
    };

    caUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://cert-authority.tail09d5b.ts.net";
      description = "Base URL of the step-ca authority.";
    };

    proxy = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional HTTP/HTTPS proxy URL for hosts reaching step-ca through a userspace tailscale proxy (e.g. ghostholding).";
    };

    directoryUrl = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.caUrl}/acme/acme/directory";
      description = "ACME directory URL for machine X.509 certificates.";
    };

    email = lib.mkOption {
      type = lib.types.str;
      default = "ellie@t4t.net";
      description = "Contact email registered on the ACME account.";
    };

    rootCA = lib.mkOption {
      type = lib.types.oneOf [
        lib.types.path
        lib.types.package
      ];
      default = ../../../certificates/root-ca-pqc.crt;
      description = "Root CA certificate (or PEM bundle) used to verify step-ca and issued machine certs.";
    };

    sshHostCA = lib.mkOption {
      type = lib.types.path;
      default = ../../../certificates/ssh-host-ca-p384.pub;
      description = "SSH Host CA public key used to verify SSH host certificates.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/certd";
      description = "Directory where certd stores the machine X.509 cert, key, and ACME account key.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "certd";
      description = "Group granted read access to the machine certificate private key.";
    };

    seedFromDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional legacy directory to seed an existing valid cert/key from on first run.";
    };

    extraDomainNames = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional DNS SANs to include on the machine X.509 certificate.";
    };

    extraSshPrincipals = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional SSH host principals beyond FQDN, short hostname, and tailnet FQDN.";
    };

    reloadUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Systemd units to try-reload-or-restart when the machine X.509 certificate changes.";
    };

    http01ListenAddr = lib.mkOption {
      type = lib.types.str;
      default = if config.services.nginx.enable then "unix:/run/certd/http01.sock" else ":80";
      description = "Address for certd's ephemeral HTTP-01 challenge server (tcp addr or unix:/path).";
    };

    checkEvery = lib.mkOption {
      type = lib.types.str;
      default = "15m";
      description = "Maximum interval between certificate reconciliation checks.";
    };

    metricsListenAddr = lib.mkOption {
      type = lib.types.str;
      # userspace-tailscale hosts (e.g. ghostholding) have no tailscale0 interface, and vmagent
      # scrapes them through tailscaled's userspace proxy hitting loopback :9402.
      default =
        if
          config.services.tailscale.enable
          && config.services.tailscale.interfaceName != "userspace-networking"
        then
          "${config.services.tailscale.interfaceName}:9402"
        else
          ":9402";
      description = "Listen address for certd's Prometheus /metrics and /healthz HTTP endpoint (Tailscale-only; not opened in public firewall). May be an interface name prefix like tailscale0:9402.";
    };

    certDir = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = cfg.stateDir;
      description = "Directory containing fullchain.pem, cert.pem, and key.pem.";
    };

    certFile = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${cfg.stateDir}/fullchain.pem";
      description = "Path to the machine X.509 full certificate chain PEM.";
    };

    keyFile = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${cfg.stateDir}/key.pem";
      description = "Path to the machine X.509 private key PEM.";
    };

    sshCertFile = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${sshHostKeyPath}-cert.pub";
      description = "Path to the OpenSSH host certificate.";
    };

    readyTarget = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "certd-certificates-valid.target";
      description = "Systemd target activated by certd once valid machine X.509 certificates are on disk.";
    };
  };

  config = lib.mkIf cfg.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /. + cfg.stateDir;
        mode = "0750";
        owner = "root";
        group = cfg.group;
      }
    ];

    users.groups.${cfg.group} = { };

        systemd.tmpfiles.rules = [
          "d ${cfg.stateDir} 0750 root ${cfg.group} -"
        ]
        ++ lib.optionals (config.services.nginx.enable && lib.hasPrefix "unix:" cfg.http01ListenAddr) [
          "d ${builtins.dirOf (lib.removePrefix "unix:" cfg.http01ListenAddr)} 0750 root ${config.services.nginx.group} -"
        ];

        networking.firewall.allowedTCPPorts = [ 80 ];

        # Proxy the ACME HTTP-01 challenge through nginx when it owns port 80.
        services.nginx.virtualHosts.${fqdn} = lib.mkIf config.services.nginx.enable {
          serverAliases = [
            tailnetFqdn
          ]
          ++ cfg.extraDomainNames;
          locations."/.well-known/acme-challenge/" = {
            proxyPass =
              if lib.hasPrefix "unix:" cfg.http01ListenAddr then
                # trailing colon = unix socket with no URI, preserves the full request URI
                "http://${cfg.http01ListenAddr}:"
              else
                let
                  target =
                    if lib.hasPrefix ":" cfg.http01ListenAddr then
                      "127.0.0.1${cfg.http01ListenAddr}"
                    else
                      cfg.http01ListenAddr;
                in
                "http://${target}";
            extraConfig = "proxy_set_header Host $host;";
          };
        };

        # Trust t4t.net SSH host certificates (ECDSA P-384) only for fleet names, not any host.
        programs.ssh.knownHosts."t4t.net-ssh-ca-p384" = {
          certAuthority = true;
          hostNames = [
            "*.sea.t4t.net"
            "*.sfo.t4t.net"
            "*.home.t4t.net"
            "*.tail09d5b.ts.net"
            # short hostnames used by ssh + Nix distributed builds
            "canary"
            "cert-authority"
            "experimental-skin"
            "ghostholding"
            "iris"
            "monitoring"
            "nix-builder"
            "pawpatch"
            "peer2peer"
            "psychoboost"
            "secrets"
          ];
          publicKey = lib.fileContents cfg.sshHostCA;
        };

        services.openssh.extraConfig = ''
          HostCertificate ${sshHostKeyPath}-cert.pub
        '';

        systemd-nix.units = {
          "certd-certificates-valid.target" = {
            Unit = {
              Description = "Machine certificates managed by certd are present and valid";
              After = [ "certd.service" ];
            };
          };

          "certd.service" = {
            Unit = {
              Description = "Machine X.509 and SSH host certificate daemon";
              After = [
                "network-online.target"
                "tailscaled.service"
                "tailscaled-autoconnect.service"
                "step-ca.service"
              ];
              Wants = [
                "network-online.target"
                "tailscaled.service"
              ];
              X-Restart-Triggers = "${configFile}";
            };
            Service = {
              Type = "notify";
              NotifyAccess = "main";
              ExecStart = "${lib.getExe cfg.package} --config=${configFile} --systemctl=${pkgs.systemd}/bin/systemctl";
              ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
              Restart = "always";
              RestartSec = "5s";
              UMask = "0027";
              ProtectHome = true;
              PrivateTmp = true;
              PrivateDevices = true;
              ProtectKernelTunables = true;
              ProtectKernelModules = true;
              ProtectControlGroups = true;
              LockPersonality = true;
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
                "AF_UNIX"
              ];
            }
            // lib.optionalAttrs (cfg.proxy != null) {
              Environment = {
                HTTP_PROXY = cfg.proxy;
                HTTPS_PROXY = cfg.proxy;
                http_proxy = cfg.proxy;
                https_proxy = cfg.proxy;
                NO_PROXY = "localhost,127.0.0.1,::1";
                no_proxy = "localhost,127.0.0.1,::1";
              };
            };
            Install.WantedBy = [ "multi-user.target" ];
          };
        };
  };
}
