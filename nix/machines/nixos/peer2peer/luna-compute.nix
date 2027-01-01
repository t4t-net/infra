{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Dedicated ed25519 keypair for luna-sandbox -> luna-compute ONLY (never a fleet key
  # or step-ca SSH cert). Generate on Ellie's MacBook:
  #   mkdir -p ~/.config/luna-compute && chmod 700 ~/.config/luna-compute
  #   ssh-keygen -t ed25519 -N "" -C "luna-compute@luna-sandbox" -f ~/.config/luna-compute/id_ed25519
  # (or store the private key in 1Password at op://Employee/luna-compute-ssh/private key)
  # Then paste the .pub line here. Fail-closed while empty (root still works via step SSH CA).
  lunaAuthorizedKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPVR6aLBEKVCclYIOVfkfoi9KPnbdMRxKDCTfDs7PEmY luna-compute@luna-sandbox"
  ];
in
{
  config = {
    # Dedicated sandboxed compute microVM for offloading heavy jobs from luna-sandbox.
    # Zero OpenBao secrets, zero step-ca/PKI access, and strictly tag:luna-compute on Tailscale
    # (zero outbound grants to any fleet service; only autogroup:admin can SSH in).
    rv32ima.secrets.enable = false;
    rv32ima.machine.certificate.enable = false;

    rv32ima.machine.tailscale = {
      enable = true;
      tags = [ "tag:luna-compute" ];
    };

    # Unprivileged compute account: no wheel, no sudo, no nix trusted-users.
    # sshd keys are wrapped with `restrict,pty` (no port/agent/X11 forwarding; base.nix also
    # disables all forwarding globally).
    users.users.luna = {
      isNormalUser = true;
      home = "/home/luna";
      createHome = true;
      group = "users";
      shell = pkgs.bashInteractive;
      openssh.authorizedKeys.keys = map (k: "restrict,pty ${k}") lunaAuthorizedKeys;
    };

    # Soft landing against transient memory spikes inside the 32 GiB guest.
    zramSwap = {
      enable = true;
      memoryPercent = 25;
    };

    # Isolated ext4 volumes under /persist/microvm-volumes/luna-compute (excluded from restic):
    # - 150 GiB /workspace for heavy compute scratch, datasets, and build artifacts
    # - 64 GiB /nix/.rw-store + 4 GiB /nix/var/nix so `nix shell`/`nix develop`/`nix build`
    #   work inside compute jobs without touching peer2peer's host /nix/store
    microvm = {
      writableStoreOverlay = lib.mkForce "/nix/.rw-store";
      volumes = [
        {
          image = "/persist/microvm-volumes/luna-compute/workspace.img";
          label = "luna-workspace";
          mountPoint = "/workspace";
          size = 153600;
          fsType = "ext4";
          autoCreate = true;
        }
        {
          image = "/persist/microvm-volumes/luna-compute/nix-store.img";
          label = "nix-rw-store";
          mountPoint = "/nix/.rw-store";
          size = 65536;
          fsType = "ext4";
          autoCreate = true;
        }
        {
          image = "/persist/microvm-volumes/luna-compute/nix-var.img";
          label = "nix-var";
          mountPoint = "/nix/var/nix";
          size = 4096;
          fsType = "ext4";
          autoCreate = true;
        }
      ];
    };

    fileSystems."/workspace".neededForBoot = true;
    fileSystems."/nix/var/nix".neededForBoot = true;

    systemd.tmpfiles.rules = [
      "d /workspace 0755 luna users -"
      "d /workspace/.cache 0700 luna users -"
      "d /workspace/.tmp 0700 luna users 7d -"
      "d /nix/.rw-store/build 0755 root root 7d -"
      "d /nix/.rw-store/tmp 1777 root root 7d -"
    ];

    # Keep nix-daemon build scratch on the 64 GiB overlay volume, never on the small tmpfs root.
    nix.settings.build-dir = "/nix/.rw-store/build";
    systemd.services."nix-daemon".environment.TMPDIR = "/nix/.rw-store/tmp";
    systemd.services."nix-daemon@".environment.TMPDIR = "/nix/.rw-store/tmp";

    # Keep luna's compilers/package caches/temp files on the 150 GiB /workspace volume
    # so big builds never exhaust the tmpfs root.
    environment.extraInit = ''
      if [ "$(id -u)" -ne 0 ] && [ -d /workspace ]; then
        export TMPDIR=/workspace/.tmp
        export XDG_CACHE_HOME=/workspace/.cache
        export CARGO_HOME=/workspace/.cache/cargo
        export UV_CACHE_DIR=/workspace/.cache/uv
        export PIP_CACHE_DIR=/workspace/.cache/pip
      fi
    '';

    nix = {
      gc = {
        automatic = lib.mkForce true;
        dates = "daily";
        options = "--delete-older-than 3d";
      };
      settings = {
        max-jobs = 16;
        cores = 0;
        # no "kvm": cloud-hypervisor does not expose nested /dev/kvm to the guest
        system-features = [
          "benchmark"
          "big-parallel"
        ];
        min-free = 8 * 1024 * 1024 * 1024;
        max-free = 20 * 1024 * 1024 * 1024;
      };
    };

    # Egress isolation is enforced outside the guest (immune to guest root privesc):
    # - E810 hardware PVID vlan201 on peer2peer (zero L2 adjacency to vlan200 or vlan100)
    # - Spectrum-1 hardware tc flower (blocks.microvm, skip_sw) + mangle FORWARD on ghostholding
    # - Host-side microvm0 INPUT + FORWARD drops on peer2peer
    # - Tailscale ACLs (tag:luna-compute has zero outbound grants)

    environment.systemPackages = with pkgs; [
      bashInteractive
      btop
      cargo
      clang
      cmake
      curl
      fd
      gcc
      git
      gnumake
      go
      gzip
      hyperfine
      jujutsu
      ninja
      nodejs
      pkg-config
      python3
      ripgrep
      rsync
      rustc
      strace
      unzip
      uv
      xz
      zstd
    ];
  };
}
