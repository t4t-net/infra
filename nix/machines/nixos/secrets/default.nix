{
  config,
  pkgs,
  self,
  ...
}:
let
  certCfg = config.rv32ima.machine.certificate;
  rootCA = ../../../../certificates/root-ca.crt;
  snapshotDir = "/var/backup/openbao";
in
{
  imports = [
    self.nixosModules.digitalocean-image
    self.nixosModules.home-manager
    self.nixosModules.user-root
    self.nixosModules.user-ellie
  ];

  config = {
    rv32ima.profiles.droplet.enable = true;

    # head -c4 /dev/urandom | od -A none -t x4
    networking.hostId = "abdc423d";

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [
        "tag:bao"
        "tag:infra"
      ];
      policy = {
        tagOwners = {
          "tag:bao" = [ "autogroup:admin" ];
          "tag:infra" = [ "autogroup:admin" ];
        };
        grants = [
          {
            src = [ "tag:infra" ];
            dst = [ "tag:bao" ];
            ip = [ "tcp:443" ];
          }
          {
            src = [ "tag:iris" ];
            dst = [ "tag:bao" ];
            ip = [ "tcp:443" ];
          }
        ];
      };
    };
    rv32ima.machine.certificate.enable = true;
    rv32ima.machine.updateDotfiles.enable = true;
    rv32ima.services.openbao.enable = true;
    rv32ima.services.tailscaleAclSync.enable = true;

    # back up an authenticated raft snapshot (live /var/lib/openbao boltdb isn't safe 2 copy mid-write).
    # no timer of its own — restic-backups-openbao pulls it in right before each backup
    rv32ima.machine.backup = {
      enable = true;
      directories."openbao" = {
        path = snapshotDir;
        passwordSecret = "services/restic/persist/password";
        extraConfig.initialize = true;
      };
    };

    systemd.tmpfiles.rules = [
      "d ${snapshotDir} 0700 root root -"
    ];

    systemd-nix =
      { systemd, ... }:
      {
        units."openbao-raft-snapshot.service" = {
          Unit = {
            Description = "Snapshot OpenBao Raft storage for restic backup";
            After = [
              "openbao.service"
              certCfg.readyTarget
            ];
            Requires = [ "openbao.service" ];
          };
          Service = {
            Type = "oneshot";
            UMask = "0077";
            Environment = {
              BAO_ADDR = "https://secrets.t4t.net";
              BAO_CACERT = "${rootCA}";
              HOME = "/tmp";
            };
            # uses its own dedicated `secrets` cert role (raft-snapshot only) rather than `fleet`
            ExecStart = systemd.script {
              inherit pkgs;
              name = "openbao-raft-snapshot";
              runtimeInputs = [ pkgs.openbao ];
              text = ''
                BAO_TOKEN="$(bao login \
                  -method=cert \
                  -client-cert=${certCfg.certFile} \
                  -client-key=${certCfg.keyFile} \
                  -token-only \
                  name=${config.networking.hostName})"
                export BAO_TOKEN
                bao operator raft snapshot save ${snapshotDir}/raft.snap.tmp
                mv ${snapshotDir}/raft.snap.tmp ${snapshotDir}/raft.snap
              '';
            };
          };
        };

        dropIns."restic-backups-openbao.service".raft = {
          Unit = {
            Requires = [ "openbao-raft-snapshot.service" ];
            After = [ "openbao-raft-snapshot.service" ];
          };
          Service.AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
        };
      };

    system.primaryUser = "ellie";
  };
}
