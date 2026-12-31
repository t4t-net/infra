{
  config,
  lib,
  pkgs,
  ...
}:
{
  config = {
    # Dedicated cattle Nix remote builder: the only host with the remote-builder
    # SSH endpoint. It holds zero OpenBao secrets and joins Tailscale with only
    # tag:nix-builder (no tag:infra, tag:bao, or tag:monitoring).
    rv32ima.machine.remote-builder.enable = true;
    rv32ima.secrets.enable = false;

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [ "tag:nix-builder" ];
    };

    # Writable overlay store + persistent nix state/db (so the GC sees paths
    # built in the overlay and they survive reboots) + build scratch, all on
    # sparse ext4 images on the host's /persist. Never touches the host store.
    microvm = {
      writableStoreOverlay = lib.mkForce "/nix/.rw-store";
      volumes = [
        {
          image = "/persist/microvm-volumes/nix-builder/nix-store.img";
          label = "nix-rw-store";
          mountPoint = "/nix/.rw-store";
          size = 102400;
          fsType = "ext4";
          autoCreate = true;
        }
        {
          image = "/persist/microvm-volumes/nix-builder/nix-var.img";
          label = "nix-var";
          mountPoint = "/nix/var/nix";
          size = 4096;
          fsType = "ext4";
          autoCreate = true;
        }
      ];
    };

    fileSystems."/nix/var/nix".neededForBoot = true;

    systemd.tmpfiles.rules = [
      "d /nix/.rw-store/build 0755 root root 7d -"
      "d /nix/.rw-store/tmp 1777 root root 7d -"
    ];

    # Build scratch and daemon temp files live on the 100 GiB overlay volume,
    # never on the small tmpfs root.
    nix.settings.build-dir = "/nix/.rw-store/build";
    systemd.services."nix-daemon".environment.TMPDIR = "/nix/.rw-store/tmp";
    systemd.services."nix-daemon@".environment.TMPDIR = "/nix/.rw-store/tmp";

    nix = {
      gc = {
        automatic = lib.mkForce true;
        dates = "daily";
        options = "--delete-older-than 3d";
      };
      settings = {
        max-jobs = 12;
        cores = 0;
        # no "kvm": cloud-hypervisor does not expose nested /dev/kvm to the guest
        system-features = [
          "benchmark"
          "big-parallel"
          "nixos-test"
        ];
        min-free = 10 * 1024 * 1024 * 1024;
        max-free = 30 * 1024 * 1024 * 1024;
      };
    };
  };
}
