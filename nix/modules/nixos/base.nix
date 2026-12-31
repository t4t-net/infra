# Set of sanity-keeping configurations.
# All machines should import this module.

{
  lib,
  self,
  pkgs,
  vars',
  inputs,
  ...
}:

{
  imports = [
    inputs.disko.nixosModules.disko
    inputs.home-manager.nixosModules.home-manager
    inputs.systemd-nix.nixosModules.default
    ../shared/nix-config.nix
    ../shared/nixpkgs.nix
    ./default.nix
  ];

  options = {
    # Define this for parity with nix-darwin, which has this defined.
    system.primaryUser = lib.mkOption {
      type = lib.types.str;
    };
  };

  config = {
    systemd.settings.Manager = {
      # Don't wait too long for services to stop:
      DefaultTimeoutStopSec = "15s";
      # Prevent the system from hanging:
      RuntimeWatchdogSec = "5m";
      ShutdownWatchdogSec = "15m";
    };

    services.journald.settings.Journal = {
      SystemMaxUse = "2G";
      MaxRetentionSec = "3month";
    };

    services.openssh.extraConfig = ''
      TrustedUserCAKeys ${../../../certificates/ssh-user-ca-p384.pub}
    '';

    # both, cuz with UsePAM keyboard-interactive is a password prompt by another name. console logins
    # r unaffected
    services.openssh.settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      KexAlgorithms = [
        "mlkem768x25519-sha256"
        "sntrup761x25519-sha512@openssh.com"
      ];
      Ciphers = [
        "chacha20-poly1305@openssh.com"
        "aes256-gcm@openssh.com"
      ];
      CASignatureAlgorithms = "ecdsa-sha2-nistp384";
      AllowAgentForwarding = false;
      AllowTcpForwarding = false;
      AllowStreamLocalForwarding = false;
      AuthorizedKeysFile = "/etc/ssh/authorized_keys.d/%u";
    };
    # settings.AuthorizedKeysFile above takes precedence, but also stop nixpkgs from adding
    # %h/.ssh/authorized_keys to the extraConfig line
    services.openssh.authorizedKeysInHomedir = false;

    boot.kernel.sysctl = {
      "kernel.yama.ptrace_scope" = 2;
      "kernel.kptr_restrict" = 2;
      "kernel.dmesg_restrict" = 1;
      "kernel.unprivileged_bpf_disabled" = 1;
      "net.core.bpf_jit_harden" = 2;
      "fs.suid_dumpable" = 0;
      "kernel.kexec_load_disabled" = 1;
      "fs.protected_fifos" = 2;
      "fs.protected_regular" = 2;
      "kernel.panic" = 10;
    };
    security.sudo.execWheelOnly = true;
    systemd.coredump.enable = false;

    # th nixos manual (man configuration.nix, nixos-help) evals every option on every host eval,
    # nd nobody reads it on a server
    documentation.nixos.enable = false;

    # Probably needed in some systems:
    hardware.enableRedistributableFirmware = true;

    # All overlays.
    nixpkgs.overlays = [
      (final: prev: {
        disko = inputs.disko.packages.${pkgs.system}.default;
      })
    ]
    ++ builtins.attrValues self.overlays;

    # Useful tools.
    environment.systemPackages = with pkgs; [
      htop
      jq
      vim
      wget
      sbctl
      # persistent terminal sessions for ssh
      tmux
      # useful for getting metal host information
      dmidecode
      # so TERM=xterm-ghostty works wen sshing in from ghostty
      ghostty.terminfo
    ];

    # Where we are roughly:
    time.timeZone = "America/Los_Angeles";

    # Since impermanence currently screws up machine-id, manually override it to
    # whatever is in vars:
    environment.etc =
      (lib.optionalAttrs (vars' ? machineID) { machine-id.text = "${vars'.machineID}\n"; })
      // {
        "ca.t4t.net.crt".text = builtins.readFile ../../../certificates/root-ca-pqc.crt;
      };
    boot.kernelParams = lib.optional (vars' ? machineID) "systemd.machine_id=${vars'.machineID}" ++ [ "panic=10" ];
    # an id from the kernel cmdline counts as transient, so systemd mounts it over /etc/machine-id and
    # then machine-id-commit tries to write it back into the read-only store file. fails every boot and
    # every switch (stc exit 4), and there's nothing to commit anyway since the cmdline is stable
    # (the newline in machine-id.text matters 2: systemd's transient overmount writes "<id>\n", so without
    # it the store path reads back w a different nar hash nd substituting it from that host fails)
    systemd.suppressedSystemUnits = lib.optional (vars' ? machineID) "systemd-machine-id-commit.service";

    security.pki.certificates = [
      ''
        ca.t4t.net (ML-DSA-87)
        ======================
        ${builtins.readFile ../../../certificates/root-ca-pqc.crt}
      ''
    ];

    security.pki.caCertificateBlacklist = [
      # CVE-2026-111943
      "Comodo AAA Services root"
    ];

    # Enable node-exporter by default for Prometheus monitoring, with textfile collector
    # shared by hydra-deploy, restic backup metrics, etc.
    systemd.tmpfiles.rules = [
      "d /var/lib/prometheus-node-exporter-text-files 0755 root root -"
    ];
    services.prometheus.exporters.node = {
      enable = true;
      enabledCollectors = [ "systemd" ];
      extraFlags = [
        "--collector.textfile.directory=/var/lib/prometheus-node-exporter-text-files"
      ];
    };

    # a switch reloads root's user units, nd w/o linger root's user manager only exists while a
    # root session is open. one ending mid-switch failed th switch w "Failed to get GID for root"
    # (iris 2026-11-07, peer2peer 2026-11-25), so keep it running 4 good
    users.users.root.linger = true;

    users.groups.trusted = { };
    # users in trusted group are trusted by the nix-daemon
    nix.settings.trusted-users = [ "@trusted" ];

    nix.settings.substituters = [
      "https://cache.t4t.net"
    ];

    nix.settings.trusted-public-keys = [
      "cache.t4t.net-1:7NimrD/skv9tL7c3UjgwMxpup/RNcvzd7yrH0QNnlF0="
      "cache.t4t.net-2:hVEPAL1c8rOWJ/Nvh265pkwu7AWcLKxeQbZUPX0MFRE="
    ];

    # Manage users atomically
    users.mutableUsers = false;

    # The notion of "online" is a broken concept
    # https://github.com/systemd/systemd/blob/e1b45a756f71deac8c1aa9a008bd0dab47f64777/NEWS#L13
    #     services.networkma
    networking.networkmanager.enable = lib.mkForce false;
    systemd.services.NetworkManager-wait-online.enable = false;
    systemd.network.wait-online.enable = false;

    # Adopt 26.11's safer ZFS default explicitly (all ZFS hosts have static networking.hostId)
    boot.zfs.forceImportRoot = lib.mkDefault false;

    nixpkgs.hostPlatform = vars'.system;
    system.stateVersion = vars'.stateVersion;
  };
}
