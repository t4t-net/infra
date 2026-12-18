{
  writers,
  inputs,
  e2fsprogs,
  openssh,
  socat,
  defaultOpRef ? "op://Employee/luna-sandbox-sa/credential",
}:
let
  runner = inputs.self.nixosConfigurations.luna-sandbox.config.microvm.runner.vfkit;
in
writers.writePython3Bin "luna-vm"
  {
    doCheck = false;
  }
  ''
    import errno
    import json
    import fcntl
    import os
    import pty
    import re
    import select
    import shlex
    import shutil
    import signal
    import subprocess
    import sys
    import tempfile
    import termios
    import time
    import tty

    MKFS_EXT4 = "${e2fsprogs}/bin/mkfs.ext4"
    SSH = "${openssh}/bin/ssh"
    SSH_KEYGEN = "${openssh}/bin/ssh-keygen"
    SOCAT = "${socat}/bin/socat"
    DEFAULT_OP_REF = "${defaultOpRef}"
    MICROVM_RUN = "${runner}/bin/microvm-run"

    # guest end of th forwarded rex socket (dir made 0700 luna by tmpfiles in luna-sandbox.nix)
    REX_GUEST_SOCK = "/run/luna-rex/server.sock"

    USAGE = """\
    Usage: luna-vm [options] [-- claude-args...]

    Boot an isolated NixOS microVM (vfkit) with a persistent ext4 volume and
    mount the active repo/directory at /workspace inside the VM.

    Options:
      --shell                    Drop into an interactive bash shell instead of claude
      --agy                      Launch antigravity-cli (agy) instead of claude
      --codex                    Launch codex instead of claude
      --pi                       Launch pi (pi.dev) instead of claude
      --attach                   Attach an interactive shell (or -- cmd...) to a running luna-vm
      --workspace <dir>          Share <dir> as /workspace (default: jj/git root or $PWD)
      --share <dir>[:dest][:ro]  Share an extra folder at /workspaces/<name> or <dest>
                                 (repeatable; alias: --add-dir)
      --size <size>              Initial size for persist.img if creating it (default: 20G)
      -h, --help                 Show this help"""

    RESERVED_MOUNT_EXACT = {
        "/",
        "/workspace",
        "/workspaces",
        "/persist",
        "/nix",
        "/run",
        "/etc",
        "/proc",
        "/sys",
        "/dev",
        "/home",
        "/home/luna",
        "/bin",
        "/usr",
        "/lib",
        "/var",
        "/root",
    }
    RESERVED_MOUNT_PREFIXES = (
        "/workspace/",
        "/persist/",
        "/nix/",
        "/run/luna-meta",
        "/run/luna-memory",
        "/run/luna-rex",
        "/run/rosetta",
        "/proc/",
        "/sys/",
        "/dev/",
    )


    def parse_args(argv):
        mode = "claude"
        workdir = ""
        share_specs = []
        persist_size = "20G"
        extra_args = []
        i = 0
        while i < len(argv):
            arg = argv[i]
            if arg == "--shell":
                mode = "shell"
                i += 1
            elif arg == "--agy":
                mode = "agy"
                i += 1
            elif arg == "--codex":
                mode = "codex"
                i += 1
            elif arg == "--pi":
                mode = "pi"
                i += 1
            elif arg == "--attach":
                mode = "attach"
                i += 1
            elif arg == "--workspace":
                if i + 1 >= len(argv):
                    sys.exit("luna-vm: --workspace requires an argument")
                workdir = argv[i + 1]
                i += 2
            elif arg.startswith("--workspace="):
                workdir = arg.split("=", 1)[1]
                i += 1
            elif arg in ("--share", "--add-dir"):
                if i + 1 >= len(argv):
                    sys.exit(f"luna-vm: {arg} requires an argument")
                share_specs.append(argv[i + 1])
                i += 2
            elif arg.startswith("--share="):
                share_specs.append(arg.split("=", 1)[1])
                i += 1
            elif arg.startswith("--add-dir="):
                share_specs.append(arg.split("=", 1)[1])
                i += 1
            elif arg == "--size":
                if i + 1 >= len(argv):
                    sys.exit("luna-vm: --size requires an argument")
                persist_size = argv[i + 1]
                i += 2
            elif arg.startswith("--size="):
                persist_size = arg.split("=", 1)[1]
                i += 1
            elif arg in ("-h", "--help"):
                print(USAGE)
                sys.exit(0)
            elif arg == "--":
                extra_args.extend(argv[i + 1:])
                break
            else:
                extra_args.append(arg)
                i += 1
        return mode, workdir, share_specs, persist_size, extra_args


    def parse_size(spec):
        units = {"K": 1024, "M": 1024**2, "G": 1024**3, "T": 1024**4}
        if spec and spec[-1].upper() in units:
            return int(spec[:-1]) * units[spec[-1].upper()]
        return int(spec)


    def detect_workdir(workdir):
        if not workdir:
            for cmd in (["jj", "root"], ["git", "rev-parse", "--show-toplevel"]):
                try:
                    res = subprocess.run(
                        cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=True
                    )
                    out = res.stdout.strip()
                    if out:
                        workdir = out
                        break
                except (FileNotFoundError, subprocess.CalledProcessError):
                    pass
            if not workdir:
                workdir = os.getcwd()
        resolved = os.path.realpath(os.path.expanduser(workdir))
        if not os.path.isdir(resolved):
            sys.exit(f"luna-vm: workspace directory does not exist: {workdir}")
        return resolved


    def parse_share_spec(spec):
        if not spec:
            sys.exit("luna-vm: --share requires a non-empty directory path")

        read_only = False
        dest_part = None
        if os.path.isdir(os.path.expanduser(spec)):
            path_part = spec
        else:
            rest = spec
            if rest.endswith(":ro"):
                read_only = True
                rest = rest[:-3]
            elif rest.endswith(":rw"):
                rest = rest[:-3]

            if not rest:
                sys.exit(f"luna-vm: --share requires a directory path (got {spec!r})")

            if os.path.isdir(os.path.expanduser(rest)):
                path_part = rest
            elif ":" in rest:
                path_part, dest_part = rest.rsplit(":", 1)
            else:
                path_part = rest

        if not path_part:
            sys.exit(f"luna-vm: --share requires a directory path (got {spec!r})")

        host_path = os.path.realpath(os.path.expanduser(path_part))
        if not os.path.isdir(host_path):
            sys.exit(f"luna-vm: shared directory does not exist (or is not a directory): {path_part}")
        if "," in host_path:
            sys.exit(f"luna-vm: shared directory path cannot contain commas (vfkit limitation): {host_path}")

        if dest_part is None:
            name = os.path.basename(host_path)
            if not name:
                sys.exit(f"luna-vm: cannot derive mount name for {host_path}; specify <dir>:<name>")
            mount_point = f"/workspaces/{name}"
        elif dest_part.startswith("/"):
            mount_point = os.path.normpath(dest_part)
        else:
            if "/" in dest_part or dest_part in ("", ".", ".."):
                sys.exit(
                    f"luna-vm: invalid share destination {dest_part!r}; "
                    "use a plain name (mounted at /workspaces/<name>) or an absolute path"
                )
            mount_point = f"/workspaces/{dest_part}"

        if mount_point in RESERVED_MOUNT_EXACT or mount_point.startswith(RESERVED_MOUNT_PREFIXES):
            sys.exit(f"luna-vm: cannot mount extra share at reserved guest path: {mount_point}")

        return {
            "hostPath": host_path,
            "mountPoint": mount_point,
            "readOnly": read_only,
        }


    def resolve_shares(share_specs):
        shares = []
        by_mount = {}
        for index, spec in enumerate(share_specs):
            share = parse_share_spec(spec)
            mount_point = share["mountPoint"]
            if mount_point in by_mount:
                sys.exit(
                    f"luna-vm: duplicate mount point {mount_point} "
                    f"(from {by_mount[mount_point]} and {share['hostPath']}); "
                    "pass <dir>:<name> to disambiguate"
                )
            for existing_mp in by_mount:
                if mount_point.startswith(existing_mp + "/") or existing_mp.startswith(mount_point + "/"):
                    sys.exit(
                        f"luna-vm: nested share mount points are not allowed: "
                        f"{existing_mp} and {mount_point}"
                    )
            by_mount[mount_point] = share["hostPath"]
            share["tag"] = f"extra{index}"
            shares.append(share)
        return shares


    def quote_in_bash_c(arg):
        """Quote a single argument for placement inside microvm-run's single-quoted `bash -c '...'`."""
        return shlex.quote(arg).replace("'", "'\\'" + "'")


    def run_pty(cmd):
        """Run cmd in a child PTY so the outer terminal sees luna-vm, not ssh."""
        stdin_fd = sys.stdin.fileno()
        stdout_fd = sys.stdout.fileno()
        is_tty = os.isatty(stdin_fd)
        old_termios = termios.tcgetattr(stdin_fd) if is_tty else None

        pid, master_fd = pty.fork()
        if pid == 0:
            os.execvp(cmd[0], cmd)

        def sync_winsize(*_args):
            if is_tty:
                try:
                    winsz = fcntl.ioctl(stdin_fd, termios.TIOCGWINSZ, b"\x00" * 8)
                    fcntl.ioctl(master_fd, termios.TIOCSWINSZ, winsz)
                except OSError:
                    pass

        old_winch = signal.signal(signal.SIGWINCH, sync_winsize)
        sync_winsize()

        try:
            if is_tty:
                tty.setraw(stdin_fd)
            fds = [master_fd, stdin_fd] if is_tty else [master_fd]
            while True:
                try:
                    rfds, _, _ = select.select(fds, [], [])
                except InterruptedError:
                    continue
                if master_fd in rfds:
                    try:
                        data = os.read(master_fd, 4096)
                    except OSError as exc:
                        if exc.errno == errno.EIO:
                            break
                        raise
                    if not data:
                        break
                    os.write(stdout_fd, data)
                if stdin_fd in rfds:
                    data = os.read(stdin_fd, 4096)
                    if not data:
                        if stdin_fd in fds:
                            fds.remove(stdin_fd)
                        continue
                    os.write(master_fd, data)
        finally:
            signal.signal(signal.SIGWINCH, old_winch)
            if old_termios is not None:
                termios.tcsetattr(stdin_fd, termios.TCSAFLUSH, old_termios)
            os.close(master_fd)

        _, status = os.waitpid(pid, 0)
        return os.waitstatus_to_exitcode(status)


    def detect_vcs_identity(cwd):
        """Ask host jj (falling back to git) for user.name and user.email in cwd."""
        for cmd_name, cmd_email in (
            (["jj", "config", "get", "user.name"], ["jj", "config", "get", "user.email"]),
            (["git", "config", "--get", "user.name"], ["git", "config", "--get", "user.email"]),
        ):
            try:
                name = subprocess.check_output(
                    cmd_name, cwd=cwd, stderr=subprocess.DEVNULL, text=True
                ).strip()
                email = subprocess.check_output(
                    cmd_email, cwd=cwd, stderr=subprocess.DEVNULL, text=True
                ).strip()
                if name and email:
                    return name, email
            except (FileNotFoundError, subprocess.CalledProcessError):
                continue
        return None, None


    def stage_vcs_config(meta_dir, workdir, extra_shares):
        home = os.path.expanduser("~")
        primary_name, primary_email = detect_vcs_identity(workdir)
        if not (primary_name and primary_email):
            primary_name, primary_email = detect_vcs_identity(home)
        if not (primary_name and primary_email):
            primary_name, primary_email = "luna", "362112044+luna-t4t[bot]@users.noreply.github.com"

        with open(os.path.join(meta_dir, "gitconfig"), "w", encoding="utf-8") as f:
            f.write("[user]\n")
            f.write(f"\tname = {primary_name}\n")
            f.write(f"\temail = {primary_email}\n")

        jj_lines = [
            "[user]",
            f"name = {json.dumps(primary_name)}",
            f"email = {json.dumps(primary_email)}",
        ]
        for share in extra_shares:
            s_name, s_email = detect_vcs_identity(share["hostPath"])
            if s_name and s_email and (s_name, s_email) != (primary_name, primary_email):
                jj_lines.extend([
                    "",
                    "[[--scope]]",
                    f"--when.repositories = [{json.dumps(share['mountPoint'])}]",
                    "[--scope.user]",
                    f"name = {json.dumps(s_name)}",
                    f"email = {json.dumps(s_email)}",
                ])
        jj_lines.append("")
        with open(os.path.join(meta_dir, "jj-config.toml"), "w", encoding="utf-8") as f:
            f.write("\n".join(jj_lines))


    def stage_meta(meta_dir, workdir, extra_shares):
        home = os.path.expanduser("~")
        claude_md = os.path.join(home, ".claude", "CLAUDE.md")
        if os.path.isfile(claude_md):
            os.makedirs(os.path.join(meta_dir, "claude"), exist_ok=True)
            shutil.copyfile(claude_md, os.path.join(meta_dir, "claude", "CLAUDE.md"))

        gemini_md = os.path.join(home, ".gemini", "GEMINI.md")
        if os.path.isfile(gemini_md):
            os.makedirs(os.path.join(meta_dir, "gemini"), exist_ok=True)
            shutil.copyfile(gemini_md, os.path.join(meta_dir, "gemini", "GEMINI.md"))

        gemini_cfg = os.path.join(home, ".gemini", "config")
        if os.path.isdir(gemini_cfg):
            shutil.copytree(gemini_cfg, os.path.join(meta_dir, "gemini-config"), symlinks=False)

        title_sh = os.path.join(home, ".gemini", "antigravity-cli", "title.sh")
        if os.path.isfile(title_sh):
            shutil.copyfile(title_sh, os.path.join(meta_dir, "gemini-title.sh"))

        trusted_workspaces = ["/workspace", *(s["mountPoint"] for s in extra_shares)]
        settings_json = os.path.join(home, ".gemini", "antigravity-cli", "settings.json")
        if os.path.isfile(settings_json):
            with open(settings_json, "r", encoding="utf-8") as f:
                data = f.read().replace(home, "/home/luna")
            with open(os.path.join(meta_dir, "gemini-settings.json"), "w", encoding="utf-8") as f:
                f.write(data)
            with open(os.path.join(meta_dir, "merge-settings.jq"), "w", encoding="utf-8") as f:
                f.write(
                    "($host[0] * $cur)\n"
                    "| .title = ($host[0].title // $cur.title)\n"
                    f"| .trustedWorkspaces = (((.trustedWorkspaces // []) + {json.dumps(trusted_workspaces)}) | unique)\n"
                )

        if extra_shares:
            with open(os.path.join(meta_dir, "extra-shares.json"), "w", encoding="utf-8") as f:
                json.dump(extra_shares, f, indent=2)
            lines = [
                f"extra host folders mounted live in this session (primary `/workspace` is `{workdir}`):",
                *(
                    f"- `{s['mountPoint']}` (from `{s['hostPath']}`, {'ro' if s['readOnly'] else 'rw'})"
                    for s in extra_shares
                ),
                "",
            ]
            with open(os.path.join(meta_dir, "extra-shares-context.md"), "w", encoding="utf-8") as f:
                f.write("\n".join(lines))

        stage_vcs_config(meta_dir, workdir, extra_shares)


    SYNC_CMD = r"""
      [ -r /run/luna-meta/env ] && . /run/luna-meta/env
      mkdir -p ~/.claude ~/.gemini
      if [ -f /run/luna-meta/claude/CLAUDE.md ]; then
        cp -f /run/luna-meta/claude/CLAUDE.md ~/.claude/CLAUDE.md
      else
        : > ~/.claude/CLAUDE.md
      fi
      if [ -r /etc/luna-sandbox-context.md ]; then
        printf "\n" >> ~/.claude/CLAUDE.md
        cat /etc/luna-sandbox-context.md >> ~/.claude/CLAUDE.md
      fi
      if [ -r /run/luna-meta/extra-shares-context.md ]; then
        printf "\n" >> ~/.claude/CLAUDE.md
        cat /run/luna-meta/extra-shares-context.md >> ~/.claude/CLAUDE.md
      fi
      # same brain 4 codex: ~/.codex/AGENTS.md is its global instructions. project_doc_max_bytes
      # only caps project AGENTS.md files, so th whole thing loads (codex just warns abt th size)
      mkdir -p ~/.codex
      cp -f ~/.claude/CLAUDE.md ~/.codex/AGENTS.md
      # same brain 4 pi: ~/.pi/agent/AGENTS.md is its global context file
      mkdir -p ~/.pi/agent/extensions
      cp -f ~/.claude/CLAUDE.md ~/.pi/agent/AGENTS.md
      pi_subagents=/etc/luna-sandbox/pi-packages/pi-subagents
      if [ -d "$pi_subagents" ]; then
        pi_settings="$HOME/.pi/agent/settings.json"
        existing=$(cat "$pi_settings" 2>/dev/null || echo "{}")
        if printf '%s\n' "$existing" | jq -e --arg pkg "$pi_subagents" '
          type == "object" and
          ((.packages // []) | map(if type == "object" then .source else . end) | index($pkg) == null)
        ' >/dev/null 2>&1; then
          printf '%s\n' "$existing" | jq --arg pkg "$pi_subagents" \
            '.packages = ((.packages // []) + [$pkg])' > "$pi_settings.tmp" &&
            mv -f "$pi_settings.tmp" "$pi_settings"
        fi
      fi
      # memories live outside codex's workspace-write sandbox, so make th memory mount a writable root.
      # top-level dotted key, so it gets prepended (b4 any [table]); only once, so codex's own edits stay
      # rex's codex SessionStart hook: merged in (not overwritten) so other hooks in th file stay
      want=/etc/luna-sandbox/codex-hooks.json
      if [ -r "$want" ] && ! grep -qs "rex __internal session-start" ~/.codex/hooks.json; then
        if [ -s ~/.codex/hooks.json ]; then
          jq -s '.[0] | .hooks.SessionStart = ((.hooks.SessionStart // []) + $want[0].hooks.SessionStart)' \
            --slurpfile want "$want" ~/.codex/hooks.json > ~/.codex/hooks.json.new &&
            mv -f ~/.codex/hooks.json.new ~/.codex/hooks.json
        else
          cp -f "$want" ~/.codex/hooks.json
        fi
      fi
      if [ -d /run/luna-memory ] && ! grep -qs luna-memory ~/.codex/config.toml; then
        {
          printf "%s\n" "# luna-vm: let codex save memories" \
            "sandbox_workspace_write.writable_roots = [\"/run/luna-memory\"]" ""
          cat ~/.codex/config.toml 2>/dev/null || true
        } > ~/.codex/config.toml.new
        mv -f ~/.codex/config.toml.new ~/.codex/config.toml
      fi
      if [ -d /run/luna-memory ]; then
        mkdir -p ~/.claude/projects/-workspace
        if [ -d ~/.claude/projects/-workspace/memory ] && [ ! -L ~/.claude/projects/-workspace/memory ]; then
          rm -rf ~/.claude/projects/-workspace/memory
        fi
        ln -sfn /run/luna-memory ~/.claude/projects/-workspace/memory
      fi
      : > ~/.gemini/GEMINI.md
      if [ -r /etc/luna-sandbox-context.md ]; then
        cat /etc/luna-sandbox-context.md >> ~/.gemini/GEMINI.md
        printf "\n" >> ~/.gemini/GEMINI.md
      fi
      if [ -r /run/luna-meta/extra-shares-context.md ]; then
        cat /run/luna-meta/extra-shares-context.md >> ~/.gemini/GEMINI.md
        printf "\n" >> ~/.gemini/GEMINI.md
      fi
      if [ -f /run/luna-meta/gemini/GEMINI.md ]; then
        cat /run/luna-meta/gemini/GEMINI.md >> ~/.gemini/GEMINI.md
      fi
      if [ -d /run/luna-meta/gemini-config ]; then
        mkdir -p ~/.gemini/config
        cp -rf /run/luna-meta/gemini-config/. ~/.gemini/config/
      fi
      if [ -f /run/luna-meta/gemini-title.sh ]; then
        mkdir -p ~/.gemini/antigravity-cli
        cp -f /run/luna-meta/gemini-title.sh ~/.gemini/antigravity-cli/title.sh
        chmod +x ~/.gemini/antigravity-cli/title.sh
      fi
      if [ -f /run/luna-meta/gemini-settings.json ]; then
        mkdir -p ~/.gemini/antigravity-cli
        existing=$(cat ~/.gemini/antigravity-cli/settings.json 2>/dev/null || echo "{}")
        jq -n --argjson cur "$existing" --slurpfile host /run/luna-meta/gemini-settings.json \
          -f /run/luna-meta/merge-settings.jq > ~/.gemini/antigravity-cli/settings.json.tmp
        mv ~/.gemini/antigravity-cli/settings.json.tmp ~/.gemini/antigravity-cli/settings.json
      fi
      export PATH="$PATH:/usr/bin:/bin"
    """


    def find_running_runtime_dir(state_dir):
        marker = os.path.join(state_dir, "runtime_dir")
        if os.path.isfile(marker):
            with open(marker, "r", encoding="utf-8") as f:
                cand = f.read().strip()
            if (
                cand
                and os.path.exists(os.path.join(cand, "ssh.sock"))
                and os.path.isfile(os.path.join(cand, "id_ed25519"))
            ):
                return cand
        tmpdir = tempfile.gettempdir()
        candidates = []
        for name in os.listdir(tmpdir):
            if name.startswith("luna-vm."):
                cand = os.path.join(tmpdir, name)
                sock = os.path.join(cand, "ssh.sock")
                key = os.path.join(cand, "id_ed25519")
                if os.path.exists(sock) and os.path.isfile(key):
                    candidates.append((os.path.getmtime(sock), cand))
        if candidates:
            candidates.sort(reverse=True)
            return candidates[0][1]
        return ""


    def attach_vm(state_dir, extra_args):
        runtime_dir = find_running_runtime_dir(state_dir)
        if not runtime_dir:
            sys.exit("luna-vm: no running luna-vm found")
        ssh_sock = os.path.join(runtime_dir, "ssh.sock")
        ssh_key = os.path.join(runtime_dir, "id_ed25519")
        ssh_opts = [
            "-i", ssh_key,
            "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", f"ProxyCommand={SOCAT} STDIO UNIX-CONNECT:{ssh_sock}",
        ]
        if extra_args:
            remote_cmd = "cd /workspace && " + " ".join(shlex.quote(a) for a in extra_args)
        else:
            remote_cmd = "cd /workspace && exec bash -l"
        sys.exit(run_pty([SSH, "-t", *ssh_opts, "luna@localhost", remote_cmd]))


    def main():
        mode, workdir, share_specs, persist_size, claude_args = parse_args(sys.argv[1:])

        xdg_data = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
        state_dir = os.path.join(xdg_data, "luna-vm")
        if mode == "attach":
            if share_specs:
                sys.exit("luna-vm: --share cannot be used with --attach (shares must be attached at VM boot)")
            attach_vm(state_dir, claude_args)

        workdir = detect_workdir(workdir)
        extra_shares = resolve_shares(share_specs)
        persist_img = os.path.join(state_dir, "persist.img")
        lock_file = os.path.join(state_dir, "persist.lock")
        os.makedirs(state_dir, exist_ok=True)

        lock_fd = open(lock_file, "w")
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit(f"luna-vm: another luna-vm session is already holding {persist_img}")

        if not os.path.exists(persist_img):
            print(f"luna-vm: creating {persist_size} ext4 volume at {persist_img}...", file=sys.stderr)
            with open(persist_img, "wb") as f:
                f.truncate(parse_size(persist_size))
            subprocess.run([MKFS_EXT4, "-q", "-F", "-L", "luna-persist", persist_img], check=True)

        runtime_dir = tempfile.mkdtemp(prefix="luna-vm.")
        meta_dir = os.path.join(runtime_dir, "meta")
        ssh_sock = os.path.join(runtime_dir, "ssh.sock")
        ssh_key = os.path.join(runtime_dir, "id_ed25519")
        runtime_marker = os.path.join(state_dir, "runtime_dir")
        os.makedirs(meta_dir, exist_ok=True)
        with open(runtime_marker, "w", encoding="utf-8") as f:
            f.write(runtime_dir)

        vm_proc = None
        ssh_forward_opts = []
        ssh_opts = [
            "-i", ssh_key,
            "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", f"ProxyCommand={SOCAT} STDIO UNIX-CONNECT:{ssh_sock}",
        ]

        def cleanup():
            if vm_proc is not None and vm_proc.poll() is None:
                if os.path.exists(ssh_sock):
                    subprocess.run(
                        [SSH, *ssh_opts, "-o", "ConnectTimeout=2", "luna@localhost", "sudo poweroff"],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
                for _ in range(30):
                    if vm_proc.poll() is not None:
                        break
                    time.sleep(0.2)
                if vm_proc.poll() is None:
                    vm_proc.terminate()
                    try:
                        vm_proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        vm_proc.kill()
            if os.path.isfile(runtime_marker):
                try:
                    with open(runtime_marker, "r", encoding="utf-8") as f:
                        if f.read().strip() == runtime_dir:
                            os.unlink(runtime_marker)
                except OSError:
                    pass
            shutil.rmtree(runtime_dir, ignore_errors=True)

        def on_signal(signum, _frame):
            cleanup()
            sys.exit(128 + signum)

        signal.signal(signal.SIGTERM, on_signal)
        signal.signal(signal.SIGHUP, on_signal)

        try:
            subprocess.run(
                [SSH_KEYGEN, "-q", "-t", "ed25519", "-N", "", "-f", ssh_key],
                stdout=subprocess.DEVNULL,
                check=True,
            )
            shutil.copyfile(f"{ssh_key}.pub", os.path.join(meta_dir, "authorized_keys"))
            os.chmod(os.path.join(meta_dir, "authorized_keys"), 0o644)

            # ellie's rex server, so i can drive terminals on th mac. forwarded as a unix socket, not tcp:
            # th guest end is a 0600 socket in a 0700 luna dir, so only luna (nd root) can reach it,
            # instead of th unauthenticated 127.0.0.1:3940 proxy tht anything on localhost could dial
            rex_host_sock = os.environ.get(
                "LUNA_VM_REX_SOCKET", os.path.expanduser("~/Library/Application Support/rex/server.sock")
            ).strip()
            rex_forward = bool(rex_host_sock) and os.path.exists(rex_host_sock)
            if rex_forward:
                ssh_forward_opts += ["-R", f"{REX_GUEST_SOCK}:{rex_host_sock}"]
            elif rex_host_sock:
                print(f"luna-vm: warning: no rex server socket at {rex_host_sock}, not forwarding rex", file=sys.stderr)

            env_path = os.path.join(meta_dir, "env")
            with open(env_path, "w", encoding="utf-8") as f:
                for var in (
                    "ANTHROPIC_API_KEY",
                    "OP_SERVICE_ACCOUNT_TOKEN",
                    "ANTHROPIC_MODEL",
                    "ANTHROPIC_SMALL_FAST_MODEL",
                    "ANTHROPIC_DEFAULT_OPUS_MODEL",
                    "ANTHROPIC_DEFAULT_SONNET_MODEL",
                    "ANTHROPIC_DEFAULT_HAIKU_MODEL",
                ):
                    val = os.environ.get(var, "")
                    if val:
                        f.write(f"export {var}={shlex.quote(val)}\n")
                if not os.environ.get("OP_SERVICE_ACCOUNT_TOKEN"):
                    op_ref = os.environ.get("LUNA_VM_OP_REF", DEFAULT_OP_REF).strip()
                    if op_ref and op_ref.lower() not in ("none", "0", "false"):
                        try:
                            op_val = subprocess.check_output(
                                ["op", "read", op_ref], text=True, stderr=subprocess.PIPE
                            ).strip()
                            if op_val:
                                f.write(f"export OP_SERVICE_ACCOUNT_TOKEN={shlex.quote(op_val)}\n")
                        except (FileNotFoundError, subprocess.CalledProcessError) as exc:
                            print(f"luna-vm: warning: could not read {op_ref} via op: {exc}", file=sys.stderr)
                if rex_forward:
                    # REX_SERVER (an explicit path) also means th guest rex never autostarts a server of its own.
                    # th rex server sees ellie's ssh as th peer, so pass th mac block luna-vm runs in 4 -s
                    f.write(f"export REX_SERVER={shlex.quote(REX_GUEST_SOCK)}\n")
                    if os.environ.get("REX_BLOCK"):
                        f.write(f"export REX_BLOCK={shlex.quote(os.environ['REX_BLOCK'])}\n")
            os.chmod(env_path, 0o600)

            stage_meta(meta_dir, workdir, extra_shares)

            home = os.path.expanduser("~")
            project_slug = workdir.replace("/", "-")
            memory_dir = os.path.join(home, ".claude", "projects", project_slug, "memory")
            os.makedirs(memory_dir, exist_ok=True)
            memory_dir = os.path.realpath(memory_dir)

            runner_script = os.path.join(runtime_dir, "run-vm")
            with open(MICROVM_RUN, "r", encoding="utf-8") as f:
                runner_text = f.read()
            runner_text = (
                runner_text.replace("/var/empty/luna-vm-persist.img", persist_img)
                .replace("/var/empty/luna-vm-workspace", workdir)
                .replace("/var/empty/luna-vm-meta", meta_dir)
                .replace("/var/empty/luna-vm-memory", memory_dir)
                .replace("virtio-serial,stdio", f"virtio-serial,logFilePath={runtime_dir}/console.log")
            )
            extra_vfkit_devices = [
                f"--device {quote_in_bash_c(f'virtio-vsock,port=2222,socketURL={ssh_sock},connect')}",
            ]
            for share in extra_shares:
                dev_spec = f"virtio-fs,sharedDir={share['hostPath']},mountTag={share['tag']}"
                extra_vfkit_devices.append(f"--device {quote_in_bash_c(dev_spec)}")
            extra_vfkit_str = " ".join(extra_vfkit_devices)
            runner_text = re.sub(
                r"(bin/vfkit)",
                lambda match: f"{match.group(1)} {extra_vfkit_str}",
                runner_text,
                count=1,
            )
            with open(runner_script, "w", encoding="utf-8") as f:
                f.write(runner_text)
            os.chmod(runner_script, 0o755)

            if extra_shares:
                extras_desc = ", ".join(
                    f"{s['mountPoint']}={s['hostPath']}" + (":ro" if s["readOnly"] else "")
                    for s in extra_shares
                )
                print(
                    f"luna-vm: booting microvm (workspace: {workdir}; extra: {extras_desc})...",
                    file=sys.stderr,
                )
            else:
                print(f"luna-vm: booting microvm (workspace: {workdir})...", file=sys.stderr)
            vfkit_log_path = os.path.join(runtime_dir, "vfkit.log")
            console_log_path = os.path.join(runtime_dir, "console.log")
            with open(vfkit_log_path, "wb") as vflog:
                vm_proc = subprocess.Popen(
                    [runner_script],
                    cwd=runtime_dir,
                    stdin=subprocess.DEVNULL,
                    stdout=vflog,
                    stderr=subprocess.STDOUT,
                )

            ready = False
            for _ in range(150):
                if vm_proc.poll() is not None:
                    print("luna-vm: vfkit exited unexpectedly. log:", file=sys.stderr)
                    with open(vfkit_log_path, "r", encoding="utf-8", errors="replace") as f:
                        sys.stderr.write(f.read())
                    if os.path.isfile(console_log_path):
                        with open(console_log_path, "r", encoding="utf-8", errors="replace") as f:
                            sys.stderr.write("".join(f.readlines()[-40:]))
                    sys.exit(1)
                if os.path.exists(ssh_sock):
                    probe = subprocess.run(
                        [SSH, *ssh_opts, "-o", "ConnectTimeout=1", "luna@localhost", "true"],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
                    if probe.returncode == 0:
                        ready = True
                        break
                time.sleep(0.2)

            if not ready:
                print("luna-vm: timed out waiting for ssh over vsock. log:", file=sys.stderr)
                with open(vfkit_log_path, "r", encoding="utf-8", errors="replace") as f:
                    sys.stderr.write(f.read())
                if os.path.isfile(console_log_path):
                    with open(console_log_path, "r", encoding="utf-8", errors="replace") as f:
                        sys.stderr.write("".join(f.readlines()[-40:]))
                sys.exit(1)

            if mode == "shell":
                remote_cmd = f"{SYNC_CMD}\ncd /workspace && exec bash -l"
            else:
                target_bin = {"agy": "agy", "codex": "codex", "pi": "pi"}.get(mode, "claude")
                if mode == "agy":
                    has_settings = any(a == "--settings" or a.startswith("--settings=") for a in claude_args)
                    if not has_settings:
                        claude_args = ["--settings", '{"enableTerminalSandbox": false}', *claude_args]
                    has_agent = any(a == "--agent" or a.startswith("--agent=") for a in claude_args)
                    has_resume = any(
                        a in ("-c", "--continue", "--conversation") or a.startswith("--conversation=")
                        for a in claude_args
                    )
                    if (
                        not has_agent
                        and not has_resume
                        and os.path.isfile(os.path.join(meta_dir, "gemini-config", "agents", "luna.md"))
                    ):
                        claude_args = ["--agent", "luna", *claude_args]
                if extra_shares and mode != "pi":
                    add_dir_args = [f"--add-dir={s['mountPoint']}" for s in extra_shares]
                    claude_args = [*add_dir_args, *claude_args]
                remote_args = " ".join(shlex.quote(a) for a in claude_args)
                remote_cmd = f"{SYNC_CMD}\ncd /workspace && exec {target_bin} {remote_args}"

            rc = run_pty([SSH, "-t", *ssh_opts, *ssh_forward_opts, "luna@localhost", remote_cmd])
            sys.exit(rc)
        finally:
            cleanup()


    if __name__ == "__main__":
        main()
  ''
