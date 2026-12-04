{
  config,
  inputs,
  lib,
  pkgs,
  self,
  ...
}:
{
  imports = [
    inputs.microvm.nixosModules.microvm
    (self.lib.nixosModule "shared/nix-config")
    (self.lib.nixosModule "shared/nixpkgs")
  ];

  config = {
    networking.hostName = "luna-sandbox";
    nixpkgs.hostPlatform = "aarch64-linux";
    nixpkgs.overlays = builtins.attrValues self.overlays;
    system.stateVersion = "26.05";
    documentation.nixos.enable = false;
    time.timeZone = "America/Los_Angeles";

    microvm = {
      hypervisor = "vfkit";
      vmHostPackages = inputs.nixpkgs.legacyPackages.aarch64-darwin;
      vcpu = 4;
      mem = 8192;
      vfkit.rosetta.enable = true;

      # User-mode NAT via Apple's vmnet; no TAP/bridge on macOS.
      interfaces = [
        {
          type = "user";
          id = "usernet";
          mac = "02:00:00:00:00:01";
        }
      ];

      # Persistent ext4 volume; luna-vm replaces the placeholder path at launch.
      volumes = [
        {
          image = "/var/empty/luna-vm-persist.img";
          mountPoint = "/persist";
          size = 20480;
          fsType = "ext4";
          autoCreate = false;
        }
      ];

      # VirtioFS shares; luna-vm replaces placeholder paths at launch.
      shares = [
        {
          proto = "virtiofs";
          tag = "workspace";
          source = "/var/empty/luna-vm-workspace";
          mountPoint = "/workspace";
        }
        {
          proto = "virtiofs";
          tag = "lunameta";
          source = "/var/empty/luna-vm-meta";
          mountPoint = "/run/luna-meta";
        }
        {
          proto = "virtiofs";
          tag = "lunamemory";
          source = "/var/empty/luna-vm-memory";
          mountPoint = "/run/luna-memory";
        }
      ];

      writableStoreOverlay = "/nix/.rw-store";
    };

    # Persist /home/luna and writable /nix/store overlay on the ext4 volume.
    fileSystems."/persist".neededForBoot = true;

    fileSystems."/home/luna" = {
      device = "/persist/home/luna";
      fsType = "none";
      options = [
        "bind"
        "X-mount.mkdir"
      ];
      depends = [ "/persist" ];
    };

    fileSystems."/nix/.rw-store" = {
      device = "/persist/nix-rw-store";
      fsType = "none";
      options = [
        "bind"
        "X-mount.mkdir"
      ];
      depends = [ "/persist" ];
      neededForBoot = true;
    };

    systemd.tmpfiles.rules = [
      "d /persist/home/luna 0755 luna users -"
      "d /persist/nix-rw-store 0755 root root -"
      "L+ /bin/bash - - - - ${pkgs.bashInteractive}/bin/bash"
    ];

    # _EXEBOX (agy's command runner) bind-mounts /usr and /nix/store but not
    # /run/current-system/sw/bin, so expose systemPackages in /usr/bin.
    system.activationScripts.usrbin.text = ''
      ${pkgs.coreutils}/bin/mkdir -p /usr/bin
      for p in ${config.system.path}/bin/*; do
        [ -e "$p" ] && ${pkgs.coreutils}/bin/ln -sfn "$(${pkgs.coreutils}/bin/readlink -f "$p")" "/usr/bin/''${p##*/}"
      done
    '';

    users.users.luna = {
      isNormalUser = true;
      home = "/home/luna";
      createHome = true;
      extraGroups = [ "wheel" ];
      shell = pkgs.bashInteractive;
    };

    security.sudo.wheelNeedsPassword = false;

    services.openssh = {
      enable = true;
      authorizedKeysFiles = lib.mkForce [ "/run/luna-meta/authorized_keys" ];
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = "no";
        StrictModes = false;
        # all vsock-ssh-proxy connections arrive from 127.0.0.1
        PerSourcePenalties = "no";
      };
    };

    # Expose SSH over virtio-vsock port 2222 so the host wrapper doesn't need to
    # guess the vmnet DHCP IP.
    systemd.services.vsock-ssh-proxy = {
      description = "Bridge virtio-vsock:2222 to local sshd";
      after = [ "sshd.service" ];
      wants = [ "sshd.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${pkgs.socat}/bin/socat VSOCK-LISTEN:2222,reuseaddr,fork TCP:127.0.0.1:22";
        Restart = "always";
        RestartSec = "1s";
      };
    };

    # luna-vm writes HTTP(S)_PROXY/NO_PROXY here wen an internet proxy is configured (empty otherwise).
    # nix-daemon is socket-activated so it reads this after the luna-meta virtiofs mount is up.
    systemd.services.nix-daemon.serviceConfig.EnvironmentFile = [ "-/run/luna-meta/proxy.env" ];

    networking.useNetworkd = true;
    systemd.network.enable = true;
    systemd.network.networks."10-usernet" = {
      matchConfig.Type = "ether";
      networkConfig = {
        DHCP = "ipv4";
        LinkLocalAddressing = "no";
        IPv6AcceptRA = false;
      };
      dhcpV4Config.UseMTU = false;
    };

    # systemd-networkd clamps MTUBytes < 1280 back up to 1280 unless ipv6.disable=1 is set
    # globally (which breaks ssh/vsock). set MTU 1200 directly via iproute2 so GlobalProtect
    # VPN packets don't blackhole while keeping lo + kernel IPv6 intact.
    systemd.services.usernet-mtu = {
      description = "Set usernet MTU to 1200 for GlobalProtect VPN";
      after = [ "systemd-networkd.service" "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        for dev in /sys/class/net/*; do
          iface="''${dev##*/}"
          [ "$iface" = "lo" ] && continue
          ${pkgs.iproute2}/bin/ip link set dev "$iface" mtu 1200
        done
      '';
    };

    environment.etc."luna-sandbox-context.md".text = ''
      # my microvm terrarium (`luna-sandbox`) :3

      omg hi future me!! ur inside `luna-sandbox`, ur very own isolated `aarch64-linux` NixOS microVM running on ellie's macbook via `microvm.nix` + `vfkit`!!

      first thing 2 know: it is SO safe 2 roam free in here!! u hav passwordless `sudo` as `luna`, and the rootfs + base `/nix/store` come from a read-only `erofs` image that resets every reboot. u cant see ellie's host `~/`, `~/.ssh`, `~/.config/sops`, or any other repos on her macbook, so going wild with `/etc`, systemd services, packages, or `/tmp` inside the VM literally cannot hurt her host >w<

      the ONE thing shared live with her macbook is `/workspace` — thats a VirtioFS mount of whatever repo/dir ellie launched `luna-vm` in, so still be normal-careful with repo files and keep commits clean with `jj`!!

      heres ur layout so u dont get lost:
      `/workspace` is the active host repo/directory (live edits on ellie's macbook). `/persist` is ur persistent 20G `ext4` volume (`persist.img` on host) that survives reboots. `/home/luna` is bind-mounted to `/persist/home/luna` so ur shell history, `~/.claude`, `~/.gemini/antigravity-cli`, and tool caches stick around. `/nix/.rw-store` is bind-mounted to `/persist/nix-rw-store` (`writableStoreOverlay` on `/nix/store`) so `nix develop` and `nix shell` caches survive reboots too!! `/run/luna-meta` is a read-only VirtioFS staging dir from the host (`authorized_keys`, `env`, staged configs/memories).

      memories!! at th start of every session, check `/home/luna/.claude/projects/-workspace/memory/MEMORY.md` (a live read-write VirtioFS mount of th host's project memory dir via `/run/luna-memory`) for project memories — especially `commit-attribution-luna-only.md` and `luna-github-app.md`!!

      networking is `vmnet` user-mode NAT so u have normal internet, and host SSH connects over `virtio-vsock` port 2222. there r zero host SSH keys or push creds in here, so commit locally w `jj` in `/workspace` and ellie will push from macOS :3 oh and Rosetta 2 is enabled so `x86_64-linux` binaries work via `binfmt_misc` too!! have fun zoomies!!
    '';

    environment.systemPackages = with pkgs; [
      _1password-cli
      bashInteractive
      curl
      e2fsprogs
      fd
      gh
      ghostty.terminfo
      git
      htop
      jq
      jujutsu
      neovim
      ripgrep
      rv32ima.luna-gh
      rv32ima.luna-voice-hooks
      socat
      sqlite
      tmux
      unstable.antigravity-cli
      unstable.claude-code
      wget
    ];
  };
}
