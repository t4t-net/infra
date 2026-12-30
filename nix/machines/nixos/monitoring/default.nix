{
  config,
  self,
  ...
}:
{
  imports = [
    (self.lib.nixosModule "nixos/digitalocean-image")
    (self.lib.nixosModule "nixos/home-manager")
    (self.lib.nixosModule "nixos/update-dotfiles")
    (self.lib.nixosModule "nixos/machine-certificate")
    (self.lib.nixosModule "nixos/impermanence")
    (self.lib.nixosModule "nixos/backup")
    (self.lib.nixosModule "nixos/services/tailscale")
    (self.lib.nixosModule "nixos/services/grafana")
    (self.lib.nixosModule "nixos/services/victoria-metrics")
    (self.lib.nixosModule "nixos/services/victoria-logs")
    (self.lib.nixosModule "nixos/services/tailscalesd")
    (self.lib.nixosModule "nixos/services/tsidp")
    (self.lib.nixosModule "nixos/services/alerting")

    (self.lib.nixosModule "users/root")
    (self.lib.nixosModule "users/ellie")
  ];

  config = {
    boot.initrd.availableKernelModules = [
      "ahci"
      "xhci_pci"
      "megaraid_sas"
      "usbhid"
      "usb_storage"
      "sd_mod"
      "sr_mod"
    ];
    boot.initrd.kernelModules = [ ];
    boot.kernelModules = [ ];
    boot.extraModulePackages = [ ];

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "9cb2e809";

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [
        "tag:infra"
        "tag:monitoring"
      ];
      policy = {
        tagOwners = {
          "tag:grafana" = [ "autogroup:admin" ];
          "tag:idp" = [ "autogroup:admin" ];
          "tag:infra" = [ "autogroup:admin" ];
          "tag:monitoring" = [ "autogroup:admin" ];
        };
        autoApprovers.services."svc:vm" = [ "tag:monitoring" ];
        grants = [
          # tsidp runs here nd everyone on th tailnet needs 2 reach it
          {
            src = [ "*" ];
            dst = [ "tag:idp" ];
            ip = [ "*" ];
          }
          # node_exporter scraping across th tailnet
          {
            src = [ "tag:monitoring" ];
            dst = [ "*" ];
            ip = [ "tcp:9100" ];
          }
          # routinator (8323), bird_exporter (9324), certd (9402), nd smartctl_exporter (9633) on infra hosts
          {
            src = [ "tag:monitoring" ];
            dst = [ "tag:infra" ];
            ip = [
              "tcp:8323"
              "tcp:9324"
              "tcp:9402"
              "tcp:9633"
            ];
          }
          # HTTPS /metrics scrapes + blackbox probes on tailscale services (pawsoul, cratehound, nocturne-brain, grafana)
          {
            src = [ "tag:monitoring" ];
            dst = [
              "tag:grafana"
              "tag:media-services"
              "tag:nocturne"
              "tag:pawpatch"
            ];
            ip = [ "tcp:443" ];
          }
          # Nocturne Pod 4 daemon /metrics scrape on eight-pod:3000
          {
            src = [ "tag:monitoring" ];
            dst = [ "tag:pod4" ];
            ip = [ "tcp:3000" ];
          }
          # fleet journald -> VictoriaLogs write-only ingest proxy (vmauth-vlogs-ingest)
          {
            src = [
              "tag:infra"
              "tag:llm"
              "tag:iris"
            ];
            dst = [ "tag:monitoring" ];
            ip = [ "tcp:9427" ];
          }
        ];
      };
    };
    rv32ima.secrets.enable = true;

    # vmalert + alertmanager -> better stack (pages + 5m dead-man's heartbeat) + dedicated #alerts discord
    rv32ima.services.alerting = {
      enable = true;
      enableHeartbeat = true;
    };

    # no luks on th droplet, so it can reboot for kernels on its own
    rv32ima.machine.hydraDeploy = {
      enable = true;
      source = "zoomies";
      allowReboot = true;
      rebootWindow = {
        lower = "05:00";
        upper = "06:00";
      };
    };

    # zoomies deploys land often on a 50G droplet, so prune old generations weekly
    nix.gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 14d";
    };
    nix.settings = {
      min-free = 2 * 1024 * 1024 * 1024;
      max-free = 5 * 1024 * 1024 * 1024;
    };

    # no /persist (or zfs) on a droplet, so back up grafana's pg dump nd tsidp's state dir.
    # reuses th password from unmusique's restic.yaml (separate repo under restic/monitoring/*)
    rv32ima.machine.backup = {
      enable = true;
      directories = {
        "postgresql" = {
          path = config.services.postgresqlBackup.location;
          passwordSecret = "services/restic/persist/password";
          extraConfig.initialize = true;
        };
        "tsidp" = {
          path = "/var/lib/private/tsidp";
          passwordSecret = "services/restic/persist/password";
          extraConfig.initialize = true;
        };
      };
    };

    # a live postgres data dir isn't safe to copy without a snapshot, so back up a dump instead.
    # no timer of its own, th restic unit below pulls it in right before each backup
    services.postgresqlBackup = {
      enable = true;
      databases = [ "grafana" ];
      startAt = [ ];
      # restic dedups + compresses on its own, and gzip would defeat th dedup
      compression = "none";
    };

    systemd.services."restic-backups-postgresql" = {
      requires = [ "postgresqlBackup-grafana.service" ];
      after = [ "postgresqlBackup-grafana.service" ];
      # th dump is postgres-only, let restic read it without being root
      serviceConfig.AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
    };

    systemd.services."restic-backups-tsidp" = {
      serviceConfig.AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
    };

    services.prometheus.exporters.node.enable = true;

    # tailscale only
    services.openssh.enable = true;
    services.openssh.openFirewall = false;

    programs.fish.enable = true;
    programs.fish.useBabelfish = true;

    networking.domain = "sfo.t4t.net";
    system.primaryUser = "ellie";
  };
}
