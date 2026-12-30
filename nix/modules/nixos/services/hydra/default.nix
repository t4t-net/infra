{
  config,
  lib,
  pkgs,
  vars',
  ...
}:
let
  # /etc/nix/machines only has the *other* builders, so without this hydra never builds on the box
  # it lives on. "localhost" makes the queue runner use the local daemon, no ssh
  localBuilder = pkgs.writeText "hydra-local-builder" ''
    localhost ${vars'.system} - ${toString vars'.build.maxJobs} ${toString vars'.build.speedFactor} ${lib.concatStringsSep "," vars'.build.supportedFeatures} -
  '';
in
{
  options.rv32ima.services.hydra.enable = lib.mkEnableOption "Hydra CI build server";

  config = lib.mkIf config.rv32ima.services.hydra.enable {
    rv32ima.machine.impermanence.extraPersistDirectories = [
      {
        path = /var/lib/hydra;
        mode = "0770";
        owner = "hydra";
        group = "hydra";
      }
      {
        path = /var/lib/postgresql;
        mode = "0770";
        owner = "postgres";
        group = "postgres";
      }
    ];

    rv32ima.secrets.templates."hydra/r2" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/hydra" -}}{{ .Data.data.r2 }}{{- end -}}'';
      owner = "root";
      group = "root";
      restartUnits = [ "hydra-queue-runner.service" ];
    };

    rv32ima.secrets.templates."hydra/nix-signing-key" = {
      contents = ''{{- with secret "kv/data/${config.networking.fqdn}/hydra" -}}{{ .Data.data.nix_signing_key }}{{- end -}}'';
      owner = "hydra-queue-runner";
      group = "nogroup";
      restartUnits = [ "hydra-queue-runner.service" ];
    };

    rv32ima.secrets.templates."hydra/smtp" = {
      contents = ''
        {{- with secret "kv/data/${config.networking.fqdn}/hydra" -}}
        EMAIL_SENDER_TRANSPORT_sasl_username=me@ellie.fm
        EMAIL_SENDER_TRANSPORT_sasl_password={{ .Data.data.smtp_password }}
        EMAIL_SENDER_TRANSPORT_port=587
        EMAIL_SENDER_TRANSPORT_ssl=starttls
        {{- end -}}
      '';
      restartUnits = [ "hydra-notify.service" ];
    };

    services.hydra = {
      enable = true;
      # 26.05's hydra (5decc46c) has GHSA-rqvm-hhh5-vrx7, unauthenticated `/log/..hydra.conf` reads
      # anything directly under $HYDRA_DATA. upstream fixed it in ea80b0d6, but only on top of th
      # rust queue-runner rewrite, which needs unstable's module (gRPC builders, no machines files).
      # taking unstable's package alone broke hydra on 2026-11-25, so this is a backport instead.
      # drop it once 26.05 catches up.
      # NOTE: that unstable hydra-init already migrated th db 2 schema 88. 86-88 r additive nd
      # 5decc46c's hydra-init only upgrades, so it's fine, but dont go below 26.05's hydra
      package = pkgs.hydra.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ./log-traversal.patch ];
        meta = old.meta // {
          knownVulnerabilities = [ ];
        };
      });
      hydraURL = "https://hydra.tail09d5b.ts.net";
      notificationSender = "hydra@t4t.net";
      buildMachinesFiles = [
        "/etc/nix/machines"
        localBuilder
      ];
      useSubstitutes = true;
      smtpHost = "smtp.fastmail.com";
      # max_db_connections caps the queue-runner's connection pool (hydra defaults it to 128, more
      # than postgres allows in total). one per build slot is plenty
      # evaluator_workers defaults to 1, so nix-eval-jobs evals every job serially. 4 workers at
      # th default 4G cap each fits in th ~14G nix-daemon's MemoryHigh leaves over
      extraConfig = ''
        evaluator_workers = 4
        evaluator_max_memory_size = 4096
        store_uri = s3://rv32ima-nix-store?secret-key=${
          config.rv32ima.secrets.templates."hydra/nix-signing-key".path
        }&endpoint=359f72dd5610ef51b6f186e0818ab188.r2.cloudflarestorage.com&region=auto&compression=zstd
        max_db_connections = 64
      '';
    };

    # worst case for hydra: queue-runner 64 + hydra-server 25 (maxServers) + evaluator ~6 + notify/stats 2.
    # postgres' default of 100 (97 after superuser reservations) got exhausted
    services.postgresql.settings.max_connections = 150;

    # builds (local, hydra's, and remote ones over ssh) all run under nix-daemon.service, so this
    # throttles them before the box gets tight enough for the oom killer to pick postgres or the
    # evaluator. leaves ~14G for hydra, postgres and everything else
    systemd.services.nix-daemon.serviceConfig.MemoryHigh = "48G";

    systemd.services.hydra-notify = {
      serviceConfig.EnvironmentFile = "${config.rv32ima.secrets.templates."hydra/smtp".path}";
    };

    systemd.services.hydra-queue-runner = {
      serviceConfig.EnvironmentFile = "${config.rv32ima.secrets.templates."hydra/r2".path}";
    };

    # the queue runner spawns ssh to remote builders as hydra-queue-runner, not root, so it has
    # to own the builder key. root's nix-daemon can still read it, and ssh only refuses loose
    # perms on keys owned by the calling user
    systemd.tmpfiles.rules = [
      "z /persist/etc/nix/builder_ed25519 0400 hydra-queue-runner root"
    ];

    rv32ima.machine.tailscale.services.hydra = {
      targetUnit = "hydra-server.service";
      port = 3000;
    };
  };
}
