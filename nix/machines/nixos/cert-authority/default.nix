{
  inputs,
  config,
  pkgs,
  self,
  ...
}:
{
  imports = [
    self.nixosModules.digitalocean-image
    self.nixosModules.user-root
  ];

  config = {
    rv32ima.profiles.droplet.enable = true;

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "1af5b3bb";

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [
        "tag:auto-deploy"
        "tag:ca"
        "tag:infra"
      ];
      policy = {
        tagOwners = {
          "tag:auto-deploy" = [ "autogroup:admin" ];
          "tag:ca" = [ "autogroup:admin" ];
          "tag:infra" = [ "autogroup:admin" ];
        };
        grants = [
          # CA only needs port 80 on certd hosts (infra + microVM workloads)
          # to complete ACME HTTP-01 challenges
          {
            src = [ "tag:ca" ];
            dst = [
              "tag:infra"
              "tag:nix-builder"
              "tag:microvm"
            ];
            ip = [ "tcp:80" ];
          }
          # step-ca HTTPS is Tailscale-only. Only legitimate callers (admins/members,
          # infra hosts like monitoring, nd certd on microVM/builder workloads) may reach :443.
          # untrusted tags (iris, llm, pod4) r deliberately not granted.
          {
            src = [
              "autogroup:admin"
              "autogroup:members"
              "tag:infra"
              "tag:microvm"
              "tag:nix-builder"
            ];
            dst = [ "tag:ca" ];
            ip = [ "tcp:443" ];
          }
        ];
        tests = [
          {
            src = "tag:infra";
            accept = [ "tag:ca:443" ];
          }
          {
            src = "tag:microvm";
            accept = [ "tag:ca:443" ];
          }
          {
            src = "tag:nix-builder";
            accept = [ "tag:ca:443" ];
          }
          {
            src = "tag:iris";
            deny = [ "tag:ca:443" ];
          }
          {
            src = "tag:llm";
            deny = [ "tag:ca:443" ];
          }
          {
            src = "tag:luna-compute";
            deny = [
              "tag:ca:80"
              "tag:ca:443"
            ];
          }
        ];
      };
    };
    rv32ima.machine.certificate.enable = true;
    rv32ima.services.stepCa.enable = true;

    # no /persist (or zfs) on a droplet, so name th state we care about instead of persist.enable.
    # reuses th one password that's already in restic.yaml
    rv32ima.machine.backup = {
      enable = true;
      directories."postgresql" = {
        path = config.services.postgresqlBackup.location;
        passwordSecret = "services/restic/persist/password";
        extraConfig.initialize = true;
      };
    };

    # a live postgres data dir isn't safe to copy without a snapshot, so back up a dump instead.
    # no timer of its own, th restic unit below pulls it in right before each backup
    services.postgresqlBackup = {
      enable = true;
      databases = [ "step-ca" ];
      startAt = [ ];
      # restic dedups + compresses on its own, and gzip would defeat th dedup
      compression = "none";
    };

    systemd-nix.dropIns."restic-backups-postgresql.service".pg.Unit = {
      Requires = [ "postgresqlBackup-step-ca.service" ];
      After = [ "postgresqlBackup-step-ca.service" ];
    };

    # no ellie user on th ca, root is th only login. th option has no default so it stays set
    system.primaryUser = "root";
  };
}
