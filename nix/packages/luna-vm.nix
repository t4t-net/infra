{
  lib,
  writers,
  inputs,
  e2fsprogs,
  openssh,
  socat,
  defaultOpRef ? "op://Employee/luna-sandbox-sa/credential",
  defaultBedrockProxyTarget ? "",
  defaultBedrockProxyHost ? "",
  defaultInternetProxyTarget ? "",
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
    import fcntl
    import os
    import pty
    import re
    import select
    import shlex
    import shutil
    import signal
    import socket
    import subprocess
    import sys
    import tempfile
    import termios
    import threading
    import time
    import tty

    MKFS_EXT4 = "${e2fsprogs}/bin/mkfs.ext4"
    SSH = "${openssh}/bin/ssh"
    SSH_KEYGEN = "${openssh}/bin/ssh-keygen"
    SOCAT = "${socat}/bin/socat"
    DEFAULT_OP_REF = "${defaultOpRef}"
    DEFAULT_BEDROCK_PROXY_TARGET = "${defaultBedrockProxyTarget}"
    DEFAULT_BEDROCK_PROXY_HOST = "${defaultBedrockProxyHost}"
    DEFAULT_INTERNET_PROXY_TARGET = "${defaultInternetProxyTarget}"
    MICROVM_RUN = "${runner}/bin/microvm-run"

    USAGE = """\
    Usage: luna-vm [options] [-- claude-args...]

    Boot an isolated NixOS microVM (vfkit) with a persistent ext4 volume and
    mount the active repo/directory at /workspace inside the VM.

    Options:
      --shell             Drop into an interactive bash shell instead of claude
      --agy               Launch antigravity-cli (agy) instead of claude
      --attach            Attach an interactive shell (or -- cmd...) to a running luna-vm
      --workspace <dir>   Share <dir> as /workspace (default: jj/git root or $PWD)
      --size <size>       Initial size for persist.img if creating it (default: 20G)
      -h, --help          Show this help"""


    def parse_args(argv):
        mode = "claude"
        workdir = ""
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
            elif arg == "--attach":
                mode = "attach"
                i += 1
            elif arg == "--workspace":
                if i + 1 >= len(argv):
                    sys.exit("luna-vm: --workspace requires an argument")
                workdir = argv[i + 1]
                i += 2
            elif arg == "--size":
                if i + 1 >= len(argv):
                    sys.exit("luna-vm: --size requires an argument")
                persist_size = argv[i + 1]
                i += 2
            elif arg in ("-h", "--help"):
                print(USAGE)
                sys.exit(0)
            elif arg == "--":
                extra_args.extend(argv[i + 1:])
                break
            else:
                extra_args.append(arg)
                i += 1
        return mode, workdir, persist_size, extra_args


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
        return os.path.realpath(workdir)


    def rewrite_request_head(head_bytes, host_header):
        lines = head_bytes.split(b"\r\n")
        if not lines:
            return head_bytes
        out = [lines[0]]
        saw_host = False
        saw_conn = False
        for line in lines[1:]:
            low = line.lower()
            if low.startswith(b"host:"):
                out.append(f"Host: {host_header}".encode("ascii"))
                saw_host = True
            elif low.startswith(b"connection:") or low.startswith(b"proxy-connection:"):
                if not saw_conn:
                    out.append(b"Connection: close")
                    saw_conn = True
            else:
                out.append(line)
        if not saw_host:
            out.append(f"Host: {host_header}".encode("ascii"))
        if not saw_conn:
            out.append(b"Connection: close")
        return b"\r\n".join(out)


    def _relay_half(src, dst):
        try:
            while True:
                chunk = src.recv(65536)
                if not chunk:
                    break
                dst.sendall(chunk)
        except OSError:
            pass
        finally:
            try:
                dst.shutdown(socket.SHUT_WR)
            except OSError:
                pass


    def _handle_proxy_conn(client, target_host, target_port, host_header):
        upstream = None
        try:
            buf = bytearray()
            while b"\r\n\r\n" not in buf:
                chunk = client.recv(65536)
                if not chunk:
                    return
                buf.extend(chunk)
                if len(buf) > 1024 * 1024:
                    return
            head, rest = bytes(buf).split(b"\r\n\r\n", 1)
            new_head = rewrite_request_head(head, host_header)
            upstream = socket.create_connection((target_host, target_port), timeout=10)
            upstream.settimeout(None)
            upstream.sendall(new_head + b"\r\n\r\n" + rest)
            up_thread = threading.Thread(target=_relay_half, args=(client, upstream), daemon=True)
            up_thread.start()
            _relay_half(upstream, client)
            up_thread.join(timeout=5)
        except OSError:
            pass
        finally:
            if upstream is not None:
                try:
                    upstream.close()
                except OSError:
                    pass
            try:
                client.close()
            except OSError:
                pass


    def start_host_rewrite_proxy(target_host, target_port, host_header):
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", 0))
        srv.listen(64)

        def accept_loop():
            while True:
                try:
                    client, _ = srv.accept()
                except OSError:
                    break
                threading.Thread(
                    target=_handle_proxy_conn,
                    args=(client, target_host, target_port, host_header),
                    daemon=True,
                ).start()

        threading.Thread(target=accept_loop, daemon=True).start()
        return srv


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


    def stage_meta(meta_dir, workdir):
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
                    '| .trustedWorkspaces = (((.trustedWorkspaces // []) + ["/workspace"]) | unique)\n'
                )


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
        mode, workdir, persist_size, claude_args = parse_args(sys.argv[1:])

        xdg_data = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
        state_dir = os.path.join(xdg_data, "luna-vm")
        if mode == "attach":
            attach_vm(state_dir, claude_args)

        workdir = detect_workdir(workdir)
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
        proxy_srv = None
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
            if proxy_srv is not None:
                try:
                    proxy_srv.close()
                except OSError:
                    pass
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

            proxy_target = os.environ.get("LUNA_VM_BEDROCK_PROXY_TARGET", DEFAULT_BEDROCK_PROXY_TARGET).strip()
            proxy_host = os.environ.get("LUNA_VM_BEDROCK_PROXY_HOST", DEFAULT_BEDROCK_PROXY_HOST).strip()
            guest_port = int(os.environ.get("LUNA_VM_BEDROCK_PROXY_GUEST_PORT", "9092"))
            if proxy_target:
                target_host, target_port_str = proxy_target.rsplit(":", 1)
                target_port = int(target_port_str)
                if proxy_host:
                    proxy_srv = start_host_rewrite_proxy(target_host, target_port, proxy_host)
                    local_port = proxy_srv.getsockname()[1]
                    ssh_forward_opts += ["-R", f"127.0.0.1:{guest_port}:127.0.0.1:{local_port}"]
                else:
                    ssh_forward_opts += ["-R", f"127.0.0.1:{guest_port}:{target_host}:{target_port}"]

            # host-side internet CONNECT proxy (e.g. ai-sandbox's restricted-local-proxy on 9093)
            inet_proxy_target = os.environ.get("LUNA_VM_INTERNET_PROXY_TARGET", DEFAULT_INTERNET_PROXY_TARGET).strip()
            inet_guest_port = int(os.environ.get("LUNA_VM_INTERNET_PROXY_GUEST_PORT", "9093"))
            proxy_vars = {}
            if inet_proxy_target:
                ssh_forward_opts += ["-R", f"127.0.0.1:{inet_guest_port}:{inet_proxy_target}"]
                inet_proxy_url = f"http://127.0.0.1:{inet_guest_port}"
                no_proxy = "localhost,127.0.0.1,::1"
                for name in ("HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"):
                    proxy_vars[name] = inet_proxy_url
                proxy_vars["NO_PROXY"] = no_proxy
                proxy_vars["no_proxy"] = no_proxy
            # systemd EnvironmentFile for nix-daemon; always written so stale vars never linger
            with open(os.path.join(meta_dir, "proxy.env"), "w", encoding="utf-8") as f:
                for name, val in proxy_vars.items():
                    f.write(f"{name}={val}\n")
            os.chmod(os.path.join(meta_dir, "proxy.env"), 0o644)

            env_path = os.path.join(meta_dir, "env")
            with open(env_path, "w", encoding="utf-8") as f:
                for var in (
                    "ANTHROPIC_API_KEY",
                    "OP_SERVICE_ACCOUNT_TOKEN",
                    "CLAUDE_CODE_USE_BEDROCK",
                    "CLAUDE_CODE_SKIP_BEDROCK_AUTH",
                    "AWS_REGION",
                    "ANTHROPIC_MODEL",
                    "ANTHROPIC_SMALL_FAST_MODEL",
                    "ANTHROPIC_DEFAULT_OPUS_MODEL",
                    "ANTHROPIC_DEFAULT_SONNET_MODEL",
                    "ANTHROPIC_DEFAULT_HAIKU_MODEL",
                ):
                    val = os.environ.get(var, "")
                    if val:
                        f.write(f"export {var}={shlex.quote(val)}\n")
                if proxy_target:
                    f.write(f"export ANTHROPIC_BEDROCK_BASE_URL={shlex.quote(f'http://127.0.0.1:{guest_port}')}\n")
                    if not os.environ.get("CLAUDE_CODE_USE_BEDROCK"):
                        f.write("export CLAUDE_CODE_USE_BEDROCK=1\n")
                    if not os.environ.get("CLAUDE_CODE_SKIP_BEDROCK_AUTH"):
                        f.write("export CLAUDE_CODE_SKIP_BEDROCK_AUTH=1\n")
                for name, val in proxy_vars.items():
                    f.write(f"export {name}={shlex.quote(val)}\n")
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
            os.chmod(env_path, 0o600)

            stage_meta(meta_dir, workdir)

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
            runner_text = re.sub(
                r"(bin/vfkit)",
                rf"\1 --device virtio-vsock,port=2222,socketURL={ssh_sock},connect",
                runner_text,
            )
            with open(runner_script, "w", encoding="utf-8") as f:
                f.write(runner_text)
            os.chmod(runner_script, 0o755)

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
                target_bin = "agy" if mode == "agy" else "claude"
                if mode == "agy":
                    has_settings = any(a == "--settings" or a.startswith("--settings=") for a in claude_args)
                    if not has_settings:
                        claude_args = ["--settings", '{"enableTerminalSandbox": false}', *claude_args]
                remote_args = " ".join(shlex.quote(a) for a in claude_args)
                remote_cmd = f"{SYNC_CMD}\ncd /workspace && exec {target_bin} {remote_args}"

            rc = run_pty([SSH, "-t", *ssh_opts, *ssh_forward_opts, "luna@localhost", remote_cmd])
            sys.exit(rc)
        finally:
            cleanup()


    if __name__ == "__main__":
        main()
  ''
