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
    self.nixosModules.shared-nix-config
    self.nixosModules.shared-nixpkgs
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
      vcpu = 6;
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

    # compressed in-RAM swap so big nix evals + multiple agents dont thrash page cache at 8G
    zramSwap = {
      enable = true;
      memoryPercent = 50;
    };

    # keep interactive herdr / ssh responsive wen nix copies flakes over virtiofs or builds
    nix = {
      daemonCPUSchedPolicy = "idle";
      daemonIOSchedClass = "idle";
      settings = {
        max-jobs = 2;
        cores = 2;
      };
    };

    # Persist /home/luna and writable /nix/store overlay on the ext4 volume.
    fileSystems."/persist".neededForBoot = true;

    # luna-meta is host-staged input (authorized_keys, env, etc.), never written from in here
    fileSystems."/run/luna-meta".options = [ "ro" ];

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
      "d /persist/home/luna/.config 0755 luna users -"
      "d /persist/home/luna/.config/jj 0755 luna users -"
      "d /persist/home/luna/.config/jj/conf.d 0755 luna users -"
      "L+ /persist/home/luna/.config/jj/conf.d/10-luna-vm.toml - - - - /run/luna-meta/jj-config.toml"
      "d /persist/nix-rw-store 0755 root root -"
      # guest end of th forwarded rex, rex-inbox, icm, nd read-only metrics sockets. 0700 luna so nothing else in th vm can dial em
      "d /run/luna-rex 0700 luna users -"
      "d /run/luna-rex-inbox 0700 luna users -"
      "d /run/luna-icm 0700 luna users -"
      "d /run/luna-metrics 0700 luna users -"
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

    # load host-staged env (OP_SERVICE_ACCOUNT_TOKEN, REX_SERVER, ANTHROPIC_*, etc.) nd /usr/bin
    # (needed by agy _EXEBOX). extraInit runs inside set-environment AFTER PATH is set so
    # set-environment doesnt clobber /usr/bin (programs.bash.shellInit ran before set-environment)
    environment.extraInit = ''
      [ -r /run/luna-meta/env ] && . /run/luna-meta/env
      case ":$PATH:" in
        *:/usr/bin:*) ;;
        *) export PATH="$PATH:/usr/bin:/bin" ;;
      esac
    '';

    security.sudo.wheelNeedsPassword = false;

    # no ssh keys or port 22 egress in here, so rewrite github ssh urls 2 https nd auth thru gh.
    # jj 0.41+ shells out 2 git 4 fetch/push, so this covers both git nd jj
    programs.git = {
      enable = true;
      config = {
        url."https://github.com/".insteadOf = [
          "git@github.com:"
          "ssh://git@github.com/"
          "ssh://git@github.com:22/"
          "git@github-personal:"
          "ssh://git@github-personal/"
        ];
        credential."https://github.com".helper = [
          ""
          "!/run/current-system/sw/bin/gh auth git-credential"
        ];
        credential."https://gist.github.com".helper = [
          ""
          "!/run/current-system/sw/bin/gh auth git-credential"
        ];
        include.path = "/run/luna-meta/gitconfig";
      };
    };

    services.openssh = {
      enable = true;
      authorizedKeysFiles = lib.mkForce [ "/run/luna-meta/authorized_keys" ];
      # only reached thru vsock-ssh-proxy, which dials 127.0.0.1:22
      listenAddresses = [
        {
          addr = "127.0.0.1";
          port = 22;
        }
      ];
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = "no";
        StrictModes = false;
        # all vsock-ssh-proxy connections arrive from 127.0.0.1
        PerSourcePenalties = "no";
        # luna-vm reverse-forwards ellie's rex socket 2 /run/luna-rex/server.sock. -R binds on this end,
        # so its sshd tht has 2 replace a stale socket left by a previous connection
        StreamLocalBindUnlink = "yes";
      };
    };

    # Expose SSH over virtio-vsock port 2222 so the host wrapper doesn't need to
    # guess the vmnet DHCP IP.

    # extra host folders passed to luna-vm via --share / --add-dir. luna-vm attaches a virtio-fs
    # device per share (tag extra0, extra1, ...) nd writes th manifest here; mount em before sshd
    # so they r ready b4 any session starts
    systemd.services.luna-sandbox-extra-shares = {
      description = "Mount additional VirtioFS shares from luna-meta";
      wantedBy = [ "multi-user.target" ];
      before = [ "sshd.service" ];
      after = [
        "systemd-modules-load.service"
        "local-fs.target"
      ];
      unitConfig = {
        RequiresMountsFor = [ "/run/luna-meta" ];
        ConditionPathExists = "/run/luna-meta/extra-shares.json";
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ${pkgs.python3}/bin/python3 - <<'EOF'
        import json
        import os
        import subprocess

        with open("/run/luna-meta/extra-shares.json", "r", encoding="utf-8") as f:
            shares = json.load(f)

        for share in shares:
            tag = share["tag"]
            mount_point = share["mountPoint"]
            read_only = bool(share.get("readOnly", False))
            os.makedirs(mount_point, exist_ok=True)
            if subprocess.run(["${pkgs.util-linux}/bin/mountpoint", "-q", mount_point]).returncode == 0:
                continue
            opts = "ro" if read_only else "defaults"
            subprocess.run(
                ["${pkgs.util-linux}/bin/mount", "-t", "virtiofs", "-o", opts, tag, mount_point],
                check=True,
            )
        EOF
      '';
    };

    systemd.services.vsock-ssh-proxy = {
      description = "Bridge virtio-vsock:2222 to local sshd";
      after = [ "sshd.service" ];
      wants = [ "sshd.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${pkgs.socat}/bin/socat VSOCK-LISTEN:2222,reuseaddr,fork TCP:127.0.0.1:22";
        Nice = -5;
        CPUWeight = 200;
        Restart = "always";
        RestartSec = "1s";
      };
    };

    networking.useNetworkd = true;
    systemd.network.enable = true;
    systemd.network.wait-online.enable = true;
    systemd.network.networks."10-usernet" = {
      matchConfig.Type = "ether";
      networkConfig = {
        DHCP = "ipv4";
        LinkLocalAddressing = "no";
        IPv6AcceptRA = false;
      };
    };

    # stable path 4 nix-packaged pi-subagents so ~/.pi/agent/settings.json doesnt hardcode store hashes
    environment.etc."luna-sandbox/pi-packages/pi-subagents".source =
      "${pkgs.rv32ima.pi-subagents}/lib/node_modules/pi-subagents";

    # stable path 4 rex-inbox skill copied into ~/.gemini/config/skills/rex-inbox/SKILL.md at boot
    environment.etc."luna-sandbox/rex-inbox-skill.md".source =
      "${pkgs.rv32ima.rex-inbox}/share/rex-inbox/SKILL.md";

    # rex's codex SessionStart hook (loads which rex terminal codex runs in). luna-vm's sync merges it
    # into ~/.codex/hooks.json. plain `rex` here goes 2 REX_SERVER, nd exits quietly wen rex isnt forwarded
    environment.etc."luna-sandbox/codex-hooks.json".text = builtins.toJSON {
      hooks.SessionStart = [
        {
          hooks = [
            {
              type = "command";
              command = "/bin/sh -c 'rex __internal session-start --agent codex 2>/dev/null || true'";
              timeout = 5;
              statusMessage = "Loading Rex terminal context";
            }
          ];
        }
      ];
    };

    environment.etc."luna-sandbox-context.md".text = ''
      # my microvm terrarium (`luna-sandbox`) :3

      omg hi future me!! ur inside `luna-sandbox`, ur very own isolated `aarch64-linux` NixOS microVM running on ellie's macbook via `microvm.nix` + `vfkit`!!

      first thing 2 know: it is SO safe 2 roam free in here!! u hav passwordless `sudo` as `luna`, and the rootfs + base `/nix/store` come from a read-only `erofs` image that resets every reboot. u cant see ellie's host `~/`, `~/.ssh`, `~/.config/sops`, or any other repos on her macbook, so going wild with `/etc`, systemd services, packages, or `/tmp` inside the VM literally cannot hurt her host >w<

      the host dirs shared live with her macbook are `/workspace` (the primary repo/dir ellie launched `luna-vm` in) plus any extra folders she passed at boot with `--share <dir>[:dest][:ro]` (alias `--add-dir`), so still be normal-careful with repo files in all shared folders and keep commits clean with `jj`!!

      heres ur layout so u dont get lost:
      `/workspace` is the active host repo/directory (live edits on ellie's macbook). extra shared host folders live under `/workspaces/<name>` by default (or a custom `<dest>` path, optionally mounted `:ro` read-only at the kernel VirtioFS layer), with their manifest at `/run/luna-meta/extra-shares.json` — if any are mounted this boot they're listed right below this section and already passed to claude/codex/agy via `--add-dir`. shares are attached by `vfkit` at boot (not hot-pluggable via `--attach`), so if u ever need another repo from ellie's mac, ask her to relaunch with `--share <dir>`!! `/persist` is ur persistent 20G `ext4` volume (`persist.img` on host) that survives reboots. `/home/luna` is bind-mounted to `/persist/home/luna` so ur shell history, `~/.claude`, `~/.gemini/antigravity-cli`, `~/.pi/agent`, and tool caches stick around. `/nix/.rw-store` is bind-mounted to `/persist/nix-rw-store` (`writableStoreOverlay` on `/nix/store`) so `nix develop` and `nix shell` caches survive reboots too!! `/run/luna-meta` is a read-only VirtioFS staging dir from the host (`authorized_keys`, `env`, `extra-shares.json`, staged configs/memories).

      memories!! at th start of every session, check `/home/luna/.claude/projects/-workspace/memory/MEMORY.md` (a live read-write VirtioFS mount of th host's project memory dir via `/run/luna-memory`) for project memories — especially `commit-attribution-luna-only.md` and `luna-github-app.md`!!

      networking is `vmnet` user-mode NAT so u have normal internet. rex!! luna-vm forwards ellie's mac rex server in as a unix socket at `/run/luna-rex/server.sock` nd sets `REX_SERVER` 2 it, so plain `rex` drives terminals on her mac (no tcp proxy, no `-S 127.0.0.1:3940` in here). th server sees ellie's ssh as th peer, not my block, so name targets explicitly: `$REX_BLOCK` is th mac block luna-vm runs in, so `-s "$REX_BLOCK"` 4 commands tht take a session. if `REX_SERVER` is unset, rex wasnt running wen ellie launched me nd theres no rex this boot. rex-inbox!! luna-vm also forwards ellie's mac `rex-inbox` hub socket in at `/run/luna-rex-inbox/hub.sock` (`REX_INBOX_SOCKET` + `REX_INBOX_VIA=local`), so u can coordinate w sibling puppies in other Rex panes via `rex-inbox agents`, `rex-inbox name <name>`, `rex-inbox send --to <peer|me>`, `rex-inbox reply <id>`, `rex-inbox inbox`, nd `rex-inbox wait` :3 icm!! luna-vm also bridges ellie's mac `icm serve` in at `/run/luna-icm/server.sock`, nd `/run/current-system/sw/bin/luna-icm-mcp` proxies stdio MCP straight 2 it (wired into claude, agy, nd codex) so memories + onnx embeddings stay unified w her mac without touching sqlite over virtiofs. metrics!! luna-vm bridges read-only VictoriaMetrics (`https://vm.tail09d5b.ts.net`, gated by `vmauth`) in at `/run/luna-metrics/vm.sock`, so `vm-query 'up'` or `curl --unix-socket /run/luna-metrics/vm.sock http://vm.tail09d5b.ts.net/api/v1/label/__name__/values` queries live fleet metrics straight from in here. herdr!! `herdr` is installed in here w claude/codex/antigravity-cli/pi integrations so multiple puppies can share one daemonized terrarium (`luna-vm up` / `herdr-vm` / `herdr --remote luna-sandbox`). host SSH connects over `virtio-vsock` port 2222. there r zero host SSH keys in here; `/etc/gitconfig` rewrites GitHub SSH URLs 2 HTTPS nd gets creds from `gh` so `jj git fetch` works out of th box, nd `jj`/`git` author identity is staged from ellie's mac per shared repo into `/run/luna-meta/jj-config.toml` + `/run/luna-meta/gitconfig` :3 oh and Rosetta 2 is enabled so `x86_64-linux` binaries work via `binfmt_misc` too!! have fun zoomies!!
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
      # used by guest services nd scripts (tomlkit 4 updating ~/.codex/config.toml cleanly)
      (python3.withPackages (ps: [ ps.tomlkit ]))
      ripgrep
      rv32ima.herdr
      rv32ima.luna-gh
      rv32ima.luna-voice-hooks
      rv32ima.rex-inbox
      # stdio MCP proxy 2 ellie's host-side `icm serve` forwarded at /run/luna-icm/server.sock
      (writeShellScriptBin "luna-icm-mcp" ''
        set -euo pipefail
        if [[ ! -S /run/luna-icm/server.sock ]]; then
          echo "luna-icm-mcp: /run/luna-icm/server.sock not available (host icm bridge not running)" >&2
          exit 1
        fi
        exec ${socat}/bin/socat STDIO UNIX-CONNECT:/run/luna-icm/server.sock
      '')
      # read-only VictoriaMetrics query helper over th host-forwarded unix socket
      (writeShellScriptBin "vm-query" ''
        set -euo pipefail
        sock="/run/luna-metrics/vm.sock"
        base="http://vm.tail09d5b.ts.net"
        if [[ ! -S "$sock" ]]; then
          echo "vm-query: $sock not available (host metrics bridge not running)" >&2
          exit 1
        fi
        if [[ $# -eq 0 ]]; then
          echo "usage: vm-query <promql> [curl-args...] | vm-query -p <api-path> [curl-args...]" >&2
          exit 2
        fi
        if [[ "$1" == "-p" ]]; then
          if [[ $# -lt 2 ]]; then
            echo "vm-query: -p requires a path like /api/v1/label/__name__/values" >&2
            exit 2
          fi
          path="$2"
          shift 2
          exec ${curl}/bin/curl -fsSG --unix-socket "$sock" "$base$path" "$@"
        fi
        expr="$1"
        shift
        exec ${curl}/bin/curl -fsSG --unix-socket "$sock" "$base/api/v1/query" --data-urlencode "query=$expr" "$@"
      '')
      socat
      sqlite
      tmux
      unstable.antigravity-cli
      unstable.claude-code
      unstable.codex
      unstable.pi-coding-agent
      inputs.rex.packages.${pkgs.stdenv.hostPlatform.system}.default
      wget
    ];
  };
}
