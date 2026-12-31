{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.rv32ima.machine.backup;
  hostName = config.networking.hostName;
  fqdn = config.networking.fqdn;
  metricsDir = "/var/lib/restic-metrics";
  textfileDir = "/var/lib/prometheus-node-exporter-text-files";

  secretOpts = {
    owner = config.users.users."restic".name;
    group = config.users.users."restic".group;
    mode = "0400";
  };

  sshKeyOpts = {
    owner = config.users.users."restic".name;
    group = config.users.users."restic".group;
    # OpenSSH refuses private keys that are group-readable
    mode = "0400";
  };

  baoKeyFor =
    passwordSecret:
    lib.replaceStrings [ "/" "-" ] [ "_" "_" ] (lib.removePrefix "services/restic/" passwordSecret);

  sshKeyNameFor = name: "services/restic/${name}/sshKey";
  sshKeyFieldFor = name: "${lib.replaceStrings [ "-" ] [ "_" ] name}_ssh_key";

  secretPath = name: config.rv32ima.secrets.templates.${name}.path;

  # ssh-keyscan fm2606.rsync.net (ed25519 only; legacy P-256/RSA keys dropped)
  knownHosts = pkgs.writeText "rsync.net-known_hosts" ''
    fm2606.rsync.net ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdUkGe6kKn5ssz4WRZKjcws0InbQqZayenzk9obmP1z
  '';

  # Each repo authenticates with its own SSH key bound in fm2606's authorized_keys to:
  #   restrict,command="rclone serve restic --stdio restic-v2/<host>/<name>"
  # `-T` + dummy command requests an exec channel with no PTY so HTTP/2 stdio framing
  # stays clean while the server's forced command jails the key to its own repo path.
  mkResticSsh =
    name:
    pkgs.writeShellScript "restic-ssh-${lib.strings.sanitizeDerivationName name}" ''
      exec ${pkgs.openssh}/bin/ssh \
        -T \
        -i ${lib.escapeShellArg (secretPath (sshKeyNameFor name))} \
        -o BatchMode=yes \
        -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile=${knownHosts} \
        -o GlobalKnownHostsFile=/dev/null \
        -o HostKeyAlgorithms=ssh-ed25519 \
        -o ServerAliveInterval=60 \
        -o ServerAliveCountMax=3 \
        ${lib.escapeShellArg "${cfg.remoteUser}@${cfg.remoteHost}"} \
        restic
    '';

  # Shared renderer that merges all per-repo restic JSON records into one combined
  # restic.prom under flock, so node_exporter never sees duplicate MetricFamilies.
  # Also invoked at boot by restic-metrics-restore.service to rebuild restic.prom
  # from persisted JSON before node_exporter starts.
  resticMetricsRender =
    pkgs.writers.writePython3 "restic-metrics-render" {
      flakeIgnore = [ "E501" ];
    } ''
      import fcntl
      import json
      import os
      import pathlib

      METRICS_DIR = pathlib.Path(${builtins.toJSON metricsDir})
      TEXTFILE_DIR = pathlib.Path(${builtins.toJSON textfileDir})


      def prom_escape(val):
          return val.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


      def main():
          METRICS_DIR.mkdir(parents=True, exist_ok=True)
          TEXTFILE_DIR.mkdir(parents=True, exist_ok=True)

          with open(METRICS_DIR / ".lock", "w") as lock:
              fcntl.flock(lock, fcntl.LOCK_EX)

              records = []
              for p in sorted(METRICS_DIR.glob("*.json")):
                  try:
                      records.append(json.loads(p.read_text()))
                  except Exception:
                      pass

              metrics = [
                  (
                      "restic_backup_last_success_timestamp_seconds",
                      "Unix timestamp of the most recent restic snapshot.",
                      "last_success_ts",
                  ),
                  (
                      "restic_backup_snapshot_count",
                      "Total number of snapshots in the restic repository.",
                      "snapshot_count",
                  ),
                  (
                      "restic_backup_total_size_bytes",
                      "Deduplicated raw-data size of the restic repository in bytes.",
                      "total_size_bytes",
                  ),
                  (
                      "restic_backup_total_blob_count",
                      "Total number of blobs in the restic repository.",
                      "total_blob_count",
                  ),
                  (
                      "restic_backup_last_snapshot_bytes",
                      "Total bytes processed in the most recent restic snapshot.",
                      "last_snapshot_bytes",
                  ),
                  (
                      "restic_backup_last_snapshot_files",
                      "Total files processed in the most recent restic snapshot.",
                      "last_snapshot_files",
                  ),
              ]

              lines = []
              for metric_name, help_text, field in metrics:
                  samples = [
                      (r["repo"], r[field])
                      for r in records
                      if r.get(field) is not None
                  ]
                  if not samples:
                      continue
                  lines.append(f"# HELP {metric_name} {help_text}")
                  lines.append(f"# TYPE {metric_name} gauge")
                  for repo, val in samples:
                      lines.append(f'{metric_name}{{repo="{prom_escape(repo)}"}} {val}')

              prom_tmp = TEXTFILE_DIR / f"restic.prom.tmp.{os.getpid()}"
              prom_tmp.write_text("\n".join(lines) + "\n")
              os.chmod(prom_tmp, 0o644)
              os.replace(prom_tmp, TEXTFILE_DIR / "restic.prom")


      if __name__ == "__main__":
          main()
    '';

  # Runs as root via systemd's `+` ExecStartPost prefix so it can publish to node_exporter's
  # root-owned textfile dir, while dropping to restic:restic for `restic` subprocess calls so
  # the cache dir stays owned by restic.
  mkResticMetrics =
    name:
    let
      sshProg = mkResticSsh name;
      resticUser = config.users.users."restic".name;
      resticGroup = config.users.users."restic".group;
    in
    pkgs.writers.writePython3 "restic-metrics-${lib.strings.sanitizeDerivationName name}" {
      flakeIgnore = [ "E501" ];
    } ''
      import datetime
      import json
      import os
      import pathlib
      import subprocess
      import time

      REPO = ${builtins.toJSON name}
      RESTIC = ${builtins.toJSON "${pkgs.restic}/bin/restic"}
      SSH_PROG = ${builtins.toJSON "${sshProg}"}
      RENDER = ${builtins.toJSON "${resticMetricsRender}"}
      USER = ${builtins.toJSON resticUser}
      GROUP = ${builtins.toJSON resticGroup}
      METRICS_DIR = pathlib.Path(${builtins.toJSON metricsDir})
      TEXTFILE_DIR = pathlib.Path(${builtins.toJSON textfileDir})


      def run_restic(*args):
          out = subprocess.check_output(
              [RESTIC, "-o", f"rclone.program={SSH_PROG}", *args],
              user=USER,
              group=GROUP,
          )
          return json.loads(out) if out.strip() else None


      def main():
          snaps = run_restic("snapshots", "--json") or []
          stats = run_restic("stats", "--mode", "raw-data", "--json") or {}

          last_ts = int(time.time())
          last_bytes = None
          last_files = None
          if snaps:
              latest = max(snaps, key=lambda s: s.get("time", ""))
              if latest.get("time"):
                  last_ts = int(datetime.datetime.fromisoformat(latest["time"]).timestamp())
              summary = latest.get("summary") or {}
              if "total_bytes_processed" in summary:
                  last_bytes = int(summary["total_bytes_processed"])
              if "total_files_processed" in summary:
                  last_files = int(summary["total_files_processed"])

          record = {
              "repo": REPO,
              "last_success_ts": last_ts,
              "snapshot_count": len(snaps),
              "total_size_bytes": int(stats.get("total_size", 0)),
              "total_blob_count": int(stats.get("total_blob_count", 0)),
              "last_snapshot_bytes": last_bytes,
              "last_snapshot_files": last_files,
          }

          METRICS_DIR.mkdir(parents=True, exist_ok=True)
          TEXTFILE_DIR.mkdir(parents=True, exist_ok=True)

          rec_tmp = METRICS_DIR / f"{REPO}.json.tmp.{os.getpid()}"
          rec_tmp.write_text(json.dumps(record))
          os.replace(rec_tmp, METRICS_DIR / f"{REPO}.json")

          subprocess.run([RENDER], check=True)


      if __name__ == "__main__":
          main()
    '';
in
{
  options = {
    rv32ima.machine.backup.enable = lib.mkEnableOption "restic backups";

    rv32ima.machine.backup.remoteHost = lib.mkOption {
      type = lib.types.str;
      default = "fm2606.rsync.net";
      description = "SSH host serving `rclone serve restic --stdio` per repo key";
    };

    rv32ima.machine.backup.remoteUser = lib.mkOption {
      type = lib.types.str;
      default = "fm2606";
      description = "SSH user on remoteHost";
    };

    rv32ima.machine.backup.pruneOpts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "--keep-daily 7"
        "--keep-weekly 4"
        "--keep-monthly 6"
        "--max-unused 10%"
      ];
      description = "retention policy for every directory on this host; `forget --prune` runs after each backup";
    };

    rv32ima.machine.backup.directories = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { config, name, ... }:
          {
            options = {
              path = lib.mkOption {
                type = lib.types.str;
              };
              repository = lib.mkOption {
                type = lib.types.str;
                default = "rclone:${hostName}/${name}";
              };
              passwordSecret = lib.mkOption {
                type = lib.types.str;
                default = "services/restic/${name}/password";
              };
              pruneOpts = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = cfg.pruneOpts;
              };
              extraConfig = lib.mkOption {
                type = lib.types.attrs;
                default = { };
                description = "extra options merged into services.restic.backups.<name> (timerConfig, exclude, ...)";
              };
            };
          }
        )
      );
      default = { };
    };

    rv32ima.machine.backup.persist.enable =
      lib.mkEnableOption "backing up /persist to its own repository";

    rv32ima.machine.backup.persist.zfsDataset = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default =
        let
          fs = config.fileSystems."/persist" or null;
        in
        if fs != null && fs.fsType == "zfs" then fs.device else null;
      description = "dataset to snapshot so the backup sees a consistent /persist; null backs up /persist live";
    };

    rv32ima.machine.backup.persist.exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "var/log"
        "var/lib/systemd/coredump"
        "var/lib/plex/Plex Media Server/Cache"
        "var/lib/openbao-agent"
        "etc/ssh"
        "etc/nix"
        "var/lib/certd"
        "var/lib/tailscale"
        "var/lib/sbctl"
        "microvms"
        "microvm-volumes"
      ];
      description = "paths relative to /persist to leave out";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        users.users."restic" = {
          enable = true;
          group = "restic";
          isSystemUser = true;
        };

        users.groups."restic".members = [
          "restic"
        ];

        rv32ima.secrets.templates = lib.concatMapAttrs (
          name: dir:
          {
            ${dir.passwordSecret} = {
              inherit (secretOpts) owner group mode;
              contents = ''{{- with secret "kv/data/${fqdn}/restic" -}}{{ .Data.data.${baoKeyFor dir.passwordSecret} }}{{- end -}}'';
            };
            ${sshKeyNameFor name} = {
              inherit (sshKeyOpts) owner group mode;
              # no left-trim on `{{ end -}}`: OpenSSH requires a trailing newline and
              # keys stored without one otherwise fail with `Load key ...: invalid format`
              contents = ''
                {{- with secret "kv/data/${fqdn}/restic" -}}{{ .Data.data.${sshKeyFieldFor name} }}
                {{ end -}}
              '';
            };
          }
        ) cfg.directories;

        services.restic.backups = lib.mapAttrs (
          name: dir:
          {
            inherit (dir) repository pruneOpts;
            user = config.users.users."restic".name;
            paths = [ dir.path ];
            passwordFile = secretPath dir.passwordSecret;
            initialize = true;
            extraOptions = [
              "rclone.program=${mkResticSsh name}"
            ] ++ (dir.extraConfig.extraOptions or [ ]);
          }
          // (removeAttrs dir.extraConfig [ "extraOptions" ])
        ) cfg.directories;

        systemd.tmpfiles.rules = [
          "d ${metricsDir} 0755 root root -"
        ];

        rv32ima.machine.impermanence.extraPersistDirectories =
          lib.optionals config.rv32ima.machine.impermanence.enable [
            {
              path = /var/lib/restic-metrics;
              mode = "0755";
              owner = "root";
              group = "root";
            }
          ];

        systemd-nix.units."restic-metrics-restore.service" = {
          Unit = {
            Description = "Restore restic backup metrics from persisted JSON after boot";
            ConditionDirectoryNotEmpty = metricsDir;
            Before = [ "prometheus-node-exporter.service" ];
          };
          Service = {
            Type = "oneshot";
            ExecStart = "${resticMetricsRender}";
          };
          Install.WantedBy = [ "multi-user.target" ];
        };

        systemd-nix.dropIns = lib.mapAttrs' (
          name: _:
          lib.nameValuePair "restic-backups-${name}.service" {
            # restic runs as an unprivileged user while backing up files owned by other service users
            caps.Service.AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
            # never let restic read live host identity keys or shadow even with CAP_DAC_READ_SEARCH
            # (leave /var/lib/openbao-agent accessible since restic's own password/sshKey live under it)
            protect.Service.InaccessiblePaths = [
              "-/etc/shadow"
              "-/var/lib/certd"
              "-/var/lib/sbctl"
              "-/var/lib/tailscale"
            ];
            metrics.Service.ExecStartPost = "+${mkResticMetrics name}";
          }
        ) cfg.directories;
      }

      (lib.mkIf cfg.persist.enable (
        let
          snapshotted = cfg.persist.zfsDataset != null;
          snapshot = "${cfg.persist.zfsDataset}@restic";
          root = if snapshotted then "/run/restic-persist" else "/persist";
        in
        {
          rv32ima.machine.backup.directories."persist" = {
            path = root;
            extraConfig = {
              exclude = map (p: "${root}/${p}") cfg.persist.exclude;
              # always a fresh repo the first time a host turns this on
              initialize = true;
            };
          };

          systemd-nix =
            { systemd, ... }:
            {
              dropIns = lib.optionalAttrs snapshotted {
                "restic-backups-persist.service".persist.Unit = {
                  Requires = [ "restic-persist-snapshot.service" ];
                  After = [ "restic-persist-snapshot.service" ];
                };
              };

              # restic's backupPrepareCommand runs as the restic user, so snapshotting lives in its own root unit.
              # StopWhenUnneeded tears the snapshot down as soon as the backup finishes
              units = lib.mkIf snapshotted {
                "restic-persist-snapshot.service" = {
                  Unit = {
                    Description = "ZFS snapshot /persist for restic backup";
                    StopWhenUnneeded = true;
                  };
                  Service = {
                    Type = "oneshot";
                    RemainAfterExit = true;
                    # a deploy mid-backup would otherwise yank the mount out from under restic
                    X-RestartIfChanged = false;
                    ExecStart = systemd.script {
                      inherit pkgs;
                      name = "restic-persist-snapshot";
                      runtimeInputs = [
                        config.boot.zfs.package
                        pkgs.util-linux
                      ];
                      text = ''
                        # clean up after a run that died before it could stop us
                        if mountpoint -q ${root}; then umount ${root}; fi
                        zfs destroy ${snapshot} 2>/dev/null || true
                        zfs snapshot ${snapshot}
                        mkdir -p ${root}
                        mount -t zfs ${snapshot} ${root}
                      '';
                    };
                    ExecStop = systemd.script {
                      inherit pkgs;
                      name = "restic-persist-snapshot-cleanup";
                      runtimeInputs = [
                        config.boot.zfs.package
                        pkgs.util-linux
                      ];
                      text = ''
                        if mountpoint -q ${root}; then umount ${root}; fi
                        zfs destroy ${snapshot}
                      '';
                    };
                  };
                };
              };
            };
        }
      ))
    ]
  );
}
