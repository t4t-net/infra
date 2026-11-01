{
  config,
  lib,
  pkgs,
  vars',
  ...
}:
let
  # th only place hydra builds. whatever it builds gets signed with th key th whole fleet trusts, so
  # no other box goes in here unless it's as locked down as this one. "localhost" makes th queue
  # runner use th local daemon, no ssh
  localBuilder = pkgs.writeText "hydra-local-builder" ''
    localhost ${vars'.system} - ${toString vars'.build.maxJobs} ${toString vars'.build.speedFactor} ${lib.concatStringsSep "," vars'.build.supportedFeatures} -
  '';
in
{
  config = {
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

    sops.secrets."services/hydra/r2" = {
      sopsFile = ./secrets.yaml;
      owner = "root";
      group = "root";
    };

    sops.secrets."services/hydra/smtp-password" = {
      sopsFile = ./secrets.yaml;
      owner = "root";
      group = "root";
    };

    sops.secrets."services/hydra/nix-signing-key" = {
      sopsFile = ./secrets.yaml;
      owner = "hydra-queue-runner";
      group = "nogroup";
    };

    # jobsets.json is th source of truth 4 infra:main once th project is declarative, nd hydra then
    # refuses jobset edits. turning that on is a manual step in th project settings (it lives in
    # hydra's db), at https://hydra.tail09d5b.ts.net/project/infra/edit :
    #   Declarative spec file: nix/modules/nixos/services/hydra/jobsets.json
    #   Declarative input type: Git checkout
    #   Declarative input value: https://github.com/t4t-net/infra main
    # th branch has 2 b spelled out, git inputs default 2 master. leave enable_dynamic_run_command
    # out of th spec: hydra treats any defined value as true, even false, nd dies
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
      buildMachinesFiles = [ localBuilder ];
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
          config.sops.secrets."services/hydra/nix-signing-key".path
        }&endpoint=359f72dd5610ef51b6f186e0818ab188.r2.cloudflarestorage.com&region=auto&compression=zstd
        max_db_connections = 64
      '';
    };

    # worst case for hydra: queue-runner 64 + hydra-server 25 (maxServers) + evaluator ~6 + notify/stats 2.
    # postgres' default of 100 (97 after superuser reservations) got exhausted
    services.postgresql.settings.max_connections = 150;

    sops.templates."services/hydra/smtp" = {
      content = ''
        EMAIL_SENDER_TRANSPORT_sasl_username=me@ellie.fm
        EMAIL_SENDER_TRANSPORT_sasl_password=${config.sops.placeholder."services/hydra/smtp-password"}
        EMAIL_SENDER_TRANSPORT_port=587
        EMAIL_SENDER_TRANSPORT_ssl=starttls
      '';
    };

    # builds (local, hydra's, and remote ones over ssh) all run under nix-daemon.service, so this
    # throttles them before the box gets tight enough for the oom killer to pick postgres or the
    # evaluator. leaves ~14G for hydra, postgres and everything else
    systemd.services.nix-daemon.serviceConfig.MemoryHigh = "48G";

    systemd.services.hydra-notify = {
      serviceConfig.EnvironmentFile = "${config.sops.templates."services/hydra/smtp".path}";
    };

    systemd.services.hydra-queue-runner = {
      serviceConfig.EnvironmentFile = "${config.sops.secrets."services/hydra/r2".path}";
    };

    rv32ima.machine.tailscale.services.hydra = {
      targetUnit = "hydra-server.service";
      port = 3000;
    };
  };
}
