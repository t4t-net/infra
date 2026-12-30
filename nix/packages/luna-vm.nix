{
  writers,
  inputs,
  cacert,
  e2fsprogs,
  openssh,
  socat,
  icm,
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
    import fcntl
    import json
    import os
    import re
    import shlex
    import shutil
    import signal
    import subprocess
    import sys
    import tempfile
    import time

    CA_BUNDLE = "${cacert}/etc/ssl/certs/ca-bundle.crt"
    MKFS_EXT4 = "${e2fsprogs}/bin/mkfs.ext4"
    SSH = "${openssh}/bin/ssh"
    SSH_KEYGEN = "${openssh}/bin/ssh-keygen"
    SOCAT = "${socat}/bin/socat"
    DEFAULT_ICM = "${icm}/bin/icm"
    DEFAULT_OP_REF = "${defaultOpRef}"
    DEFAULT_METRICS_HOST = "vm.tail09d5b.ts.net"
    MICROVM_RUN = "${runner}/bin/microvm-run"

    # guest ends of th forwarded rex, rex-inbox, icm, nd metrics sockets (dirs made 0700 luna by tmpfiles in luna-sandbox.nix)
    REX_GUEST_SOCK = "/run/luna-rex/server.sock"
    REX_INBOX_GUEST_SOCK = "/run/luna-rex-inbox/hub.sock"
    ICM_GUEST_SOCK = "/run/luna-icm/server.sock"
    ICM_GUEST_PROXY = "/run/current-system/sw/bin/luna-icm-mcp"
    METRICS_GUEST_SOCK = "/run/luna-metrics/vm.sock"
    VOICE_REMINDER_GUEST = "/run/current-system/sw/bin/luna-voice-reminder"
    VOICE_LINT_GUEST = "/run/current-system/sw/bin/luna-voice-lint"
    VOICE_AGY_GUEST = "/run/current-system/sw/bin/luna-voice-agy"
    # non-login ssh shells skip /etc/profile nd shellInit, so load host-staged env + /usr/bin (needed by agy _EXEBOX)
    ENV_PREFIX = '[ -r /run/luna-meta/env ] && . /run/luna-meta/env; export PATH="$PATH:/usr/bin:/bin"; '

    USAGE = """\
    Usage: luna-vm [command] [options] [-- agent-args...]

    Boot an isolated NixOS microVM (vfkit) with a persistent ext4 volume and
    mount the active repo/directory at /workspace inside the VM.

    Commands:
      up                         Boot the VM in the background (with rex + icm + metrics bridges)
      down                       Stop a running background VM cleanly
      status                     Show running VM state, workspace, shares, and bridges

    Options:
      --herdr                    Attach to herdr inside the VM (auto-starts daemon if needed)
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
        "/run/luna-rex-inbox",
        "/run/luna-icm",
        "/run/luna-metrics",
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
        supervise_spec = ""
        i = 0

        if argv and argv[0] in ("up", "down", "status"):
            mode = argv[0]
            i = 1

        while i < len(argv):
            arg = argv[i]
            if arg == "--_supervise":
                if i + 1 >= len(argv):
                    sys.exit("luna-vm: --_supervise requires a spec path")
                mode = "_supervise"
                supervise_spec = argv[i + 1]
                i += 2
            elif arg == "--herdr":
                mode = "herdr"
                i += 1
            elif arg == "--shell":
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
        return mode, workdir, share_specs, persist_size, extra_args, supervise_spec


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
                    "| .enableTerminalSandbox = false\n"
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
      mkdir -p ~/.claude ~/.gemini ~/.gemini/config ~/.codex ~/.pi/agent/extensions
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
      cp -f ~/.claude/CLAUDE.md ~/.codex/AGENTS.md
      # same brain 4 pi: ~/.pi/agent/AGENTS.md is its global context file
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
      # wire guest agents 2 th host-forwarded icm stdio bridge (replaces any copied macos store path)
      icm_proxy=""" + shlex.quote(ICM_GUEST_PROXY) + r"""
      if [ -x "$icm_proxy" ]; then
        claude_json="$HOME/.claude.json"
        existing=$(cat "$claude_json" 2>/dev/null || echo "{}")
        [ -n "$existing" ] || existing="{}"
        printf '%s\n' "$existing" | jq --arg cmd "$icm_proxy" \
          '.mcpServers = ((.mcpServers // {}) + { icm: { type: "stdio", command: $cmd, args: [] } })' \
          > "$claude_json.tmp" && mv -f "$claude_json.tmp" "$claude_json"

        agy_mcp="$HOME/.gemini/config/mcp_config.json"
        existing=$(cat "$agy_mcp" 2>/dev/null || echo "{}")
        [ -n "$existing" ] || existing="{}"
        printf '%s\n' "$existing" | jq --arg cmd "$icm_proxy" \
          '.mcpServers = ((.mcpServers // {}) + { icm: { command: $cmd, args: [], disabled: false } })' \
          > "$agy_mcp.tmp" && mv -f "$agy_mcp.tmp" "$agy_mcp"

        python3 -c 'import os, sys, tomlkit; p, c = sys.argv[1:3]; d = tomlkit.parse(open(p, encoding="utf-8").read()) if os.path.exists(p) else tomlkit.document(); s = d.setdefault("mcp_servers", tomlkit.table(is_super_table=True)); e = tomlkit.table(); e["command"] = c; e["args"] = []; s["icm"] = e; open(p + ".tmp", "w", encoding="utf-8").write(tomlkit.dumps(d)); os.replace(p + ".tmp", p)' "$HOME/.codex/config.toml" "$icm_proxy"
      fi
      # install herdr integrations idempotently (after copying gemini-config nd codex hooks so nothing gets clobbered)
      if command -v herdr >/dev/null 2>&1; then
        for _agent in claude codex antigravity-cli pi; do
          herdr integration install "$_agent" >/dev/null 2>&1 || true
        done
      fi
      # install rex-inbox skill (claude, codex, agy) nd Stop hooks (claude, codex) idempotently
      if command -v rex-inbox >/dev/null 2>&1; then
        rex-inbox skill install >/dev/null 2>&1 || true
        rex-inbox hooks install >/dev/null 2>&1 || true
      fi
      if [ -r /etc/luna-sandbox/rex-inbox-skill.md ]; then
        mkdir -p ~/.gemini/config/skills/rex-inbox
        cp -f /etc/luna-sandbox/rex-inbox-skill.md ~/.gemini/config/skills/rex-inbox/SKILL.md
      fi
      # wire guest voice hooks 4 agy nd claude code (replaces any copied macos store path, keeps herdr + rex-inbox intact)
      voice_agy=""" + shlex.quote(VOICE_AGY_GUEST) + r"""
      if [ -x "$voice_agy" ]; then
        agy_hooks="$HOME/.gemini/config/hooks.json"
        existing=$(cat "$agy_hooks" 2>/dev/null || echo "{}")
        [ -n "$existing" ] || existing="{}"
        printf '%s\n' "$existing" | jq --arg cmd "$voice_agy" \
          '. + { "luna-voice": { PreInvocation: [{ type: "command", command: $cmd, timeout: 10 }] } }' \
          > "$agy_hooks.tmp" && mv -f "$agy_hooks.tmp" "$agy_hooks"
      fi
      voice_reminder=""" + shlex.quote(VOICE_REMINDER_GUEST) + r"""
      voice_lint=""" + shlex.quote(VOICE_LINT_GUEST) + r"""
      if [ -x "$voice_reminder" ] && [ -x "$voice_lint" ]; then
        claude_settings="$HOME/.claude/settings.json"
        existing=$(cat "$claude_settings" 2>/dev/null || echo "{}")
        [ -n "$existing" ] || existing="{}"
        printf '%s\n' "$existing" | jq --arg rem "$voice_reminder" --arg lint "$voice_lint" '
          .hooks = ((.hooks // {})
            | .UserPromptSubmit = (
                [(.UserPromptSubmit // [])[] | select(((.hooks // []) | any((.command // "") | contains("luna-voice-reminder"))) | not)]
                + [{ hooks: [{ type: "command", command: $rem, timeout: 5 }] }]
              )
            | .Stop = (
                [(.Stop // [])[] | select(((.hooks // []) | any((.command // "") | contains("luna-voice-lint"))) | not)]
                + [{ hooks: [{ type: "command", command: $lint, async: true }] }]
              )
          )' > "$claude_settings.tmp" && mv -f "$claude_settings.tmp" "$claude_settings"
      fi
      export PATH="$PATH:/usr/bin:/bin"
    """


    def make_ssh_opts(ssh_sock, ssh_key):
        return [
            "-i", ssh_key,
            "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", f"ProxyCommand={SOCAT} STDIO UNIX-CONNECT:{ssh_sock}",
        ]


    def pid_alive(pid):
        if not pid or pid <= 0:
            return False
        try:
            os.kill(pid, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            return True


    def load_running_state(state_dir):
        state_file = os.path.join(state_dir, "state.json")
        if os.path.isfile(state_file):
            try:
                with open(state_file, "r", encoding="utf-8") as f:
                    data = json.load(f)
                runtime_dir = data.get("runtime_dir", "")
                if (
                    pid_alive(data.get("pid"))
                    and runtime_dir
                    and os.path.exists(os.path.join(runtime_dir, "ssh.sock"))
                    and os.path.isfile(os.path.join(runtime_dir, "id_ed25519"))
                ):
                    return data
            except (OSError, ValueError):
                pass
        return None


    def find_running_runtime_dir(state_dir):
        state = load_running_state(state_dir)
        if state:
            return state["runtime_dir"]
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


    def write_ssh_config(state_dir, ssh_sock, ssh_key):
        cfg_path = os.path.join(state_dir, "ssh_config")
        content = (
            "# managed by luna-vm while luna-sandbox is running\n"
            "Host luna-sandbox\n"
            "  HostName localhost\n"
            "  User luna\n"
            f"  IdentityFile {ssh_key}\n"
            "  IdentitiesOnly yes\n"
            "  IdentityAgent none\n"
            "  StrictHostKeyChecking no\n"
            "  UserKnownHostsFile /dev/null\n"
            "  LogLevel ERROR\n"
            f"  ProxyCommand {SOCAT} STDIO UNIX-CONNECT:{ssh_sock}\n"
        )
        tmp_path = cfg_path + ".tmp"
        with open(tmp_path, "w", encoding="utf-8") as f:
            f.write(content)
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, cfg_path)


    def map_host_path_to_guest(host_path, state):
        host_real = os.path.realpath(host_path)
        ws = os.path.realpath(state["workdir"])
        if host_real == ws:
            return "/workspace"
        if host_real.startswith(ws + os.sep):
            return "/workspace/" + os.path.relpath(host_real, ws).replace(os.sep, "/")
        for share in state.get("extra_shares", []):
            sp = os.path.realpath(share["hostPath"])
            if host_real == sp:
                return share["mountPoint"]
            if host_real.startswith(sp + os.sep):
                return share["mountPoint"] + "/" + os.path.relpath(host_real, sp).replace(os.sep, "/")
        return None


    def caller_rex_env_prefix():
        # per-session Rex pane identity from th attaching Mac tab so multiple *-vm tabs
        # in Rex dont all collide on whichever pane originally booted luna-sandbox
        parts = []
        for var in ("REX_BLOCK", "REX_SESSION"):
            val = os.environ.get(var, "")
            if val:
                parts.append(f"export {var}={shlex.quote(val)}; ")
        return "".join(parts)


    def build_agent_cmd(mode, guest_cwd, extra_shares, meta_dir, claude_args, include_sync=False):
        prefix = (f"{SYNC_CMD}\n" if include_sync else ENV_PREFIX) + caller_rex_env_prefix()
        if mode == "shell":
            return f"{prefix}cd {shlex.quote(guest_cwd)} && exec bash -l"
        if mode == "herdr":
            remote_args = " ".join(shlex.quote(a) for a in claude_args)
            cmd = f"herdr {remote_args}".strip()
            return f"{prefix}cd {shlex.quote(guest_cwd)} && exec {cmd}"

        args = list(claude_args)
        target_bin = {"agy": "agy", "codex": "codex", "pi": "pi"}.get(mode, "claude")
        if mode == "agy":
            has_settings = any(a == "--settings" or a.startswith("--settings=") for a in args)
            if not has_settings:
                args = ["--settings", '{"enableTerminalSandbox": false}', *args]
            has_agent = any(a == "--agent" or a.startswith("--agent=") for a in args)
            has_resume = any(
                a in ("-c", "--continue", "--conversation") or a.startswith("--conversation=")
                for a in args
            )
            if (
                not has_agent
                and not has_resume
                and os.path.isfile(os.path.join(meta_dir, "gemini-config", "agents", "luna.md"))
            ):
                args = ["--agent", "luna", *args]
        if extra_shares and mode != "pi":
            add_dir_args = [f"--add-dir={s['mountPoint']}" for s in extra_shares]
            args = [*add_dir_args, *args]
        remote_args = " ".join(shlex.quote(a) for a in args)
        return f"{prefix}cd {shlex.quote(guest_cwd)} && exec {target_bin} {remote_args}".rstrip()


    def attach_vm(state_dir, extra_args):
        runtime_dir = find_running_runtime_dir(state_dir)
        if not runtime_dir:
            sys.exit("luna-vm: no running luna-vm found")
        ssh_sock = os.path.join(runtime_dir, "ssh.sock")
        ssh_key = os.path.join(runtime_dir, "id_ed25519")
        ssh_opts = make_ssh_opts(ssh_sock, ssh_key)
        rex_env = caller_rex_env_prefix()
        if extra_args:
            remote_cmd = ENV_PREFIX + rex_env + "cd /workspace && " + " ".join(shlex.quote(a) for a in extra_args)
        else:
            remote_cmd = rex_env + "cd /workspace && exec bash -l"
        os.execvp(SSH, [SSH, "-t", *ssh_opts, "luna@localhost", remote_cmd])


    def attach_mode_to_running(state, mode, requested_workdir, share_specs, claude_args):
        if share_specs:
            sys.exit(
                f"luna-vm: VM is already running on {state['workdir']}; "
                "--share requires a fresh boot (run 'luna-vm down' first)"
            )
        if requested_workdir:
            target_host = detect_workdir(requested_workdir)
            guest_cwd = map_host_path_to_guest(target_host, state)
            if guest_cwd is None:
                sys.exit(
                    f"luna-vm: running VM is mounted on {state['workdir']}, not {target_host}.\n"
                    "Run 'luna-vm down' to switch workspaces, or 'luna-vm --attach' to enter it anyway."
                )
        else:
            guest_cwd = map_host_path_to_guest(os.getcwd(), state)
            if guest_cwd is None:
                if mode == "herdr":
                    guest_cwd = "/workspace"
                else:
                    detected = detect_workdir("")
                    guest_cwd = map_host_path_to_guest(detected, state)
                    if guest_cwd is None:
                        sys.exit(
                            f"luna-vm: running VM is mounted on {state['workdir']}, not {detected}.\n"
                            "Run 'luna-vm down' to switch workspaces, or 'luna-vm --attach' to enter it anyway."
                        )

        runtime_dir = state["runtime_dir"]
        ssh_sock = os.path.join(runtime_dir, "ssh.sock")
        ssh_key = os.path.join(runtime_dir, "id_ed25519")
        meta_dir = os.path.join(runtime_dir, "meta")
        ssh_opts = make_ssh_opts(ssh_sock, ssh_key)
        remote_cmd = build_agent_cmd(
            mode, guest_cwd, state.get("extra_shares", []), meta_dir, claude_args, include_sync=False
        )
        os.execvp(SSH, [SSH, "-t", *ssh_opts, "luna@localhost", remote_cmd])


    def resolve_icm_bin():
        flag = os.environ.get("LUNA_VM_ICM", "1").strip().lower()
        if flag in ("0", "false", "none", "no"):
            return ""
        cand = os.environ.get("LUNA_VM_ICM_BIN", DEFAULT_ICM).strip()
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
        return shutil.which("icm") or ""


    def resolve_metrics_target():
        flag = os.environ.get("LUNA_VM_METRICS", "1").strip().lower()
        if flag in ("0", "false", "none", "no"):
            return "", 0
        host = os.environ.get("LUNA_VM_METRICS_HOST", DEFAULT_METRICS_HOST).strip()
        if not host:
            return "", 0
        if ":" in host:
            h, p = host.rsplit(":", 1)
            return h, int(p)
        return host, 443


    def terminate_proc(proc, timeout=5):
        if proc is None or proc.poll() is not None:
            return
        proc.terminate()
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


    def run_vm_supervisor(state_dir, workdir, extra_shares, persist_size, daemon, on_ready=None, ready_file=""):
        persist_img = os.path.join(state_dir, "persist.img")
        lock_file = os.path.join(state_dir, "persist.lock")
        state_file = os.path.join(state_dir, "state.json")
        ssh_cfg_file = os.path.join(state_dir, "ssh_config")
        runtime_marker = os.path.join(state_dir, "runtime_dir")
        os.makedirs(state_dir, exist_ok=True)

        def report_ready(msg):
            if ready_file:
                tmp = ready_file + ".tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    f.write(msg + "\n")
                os.replace(tmp, ready_file)

        lock_fd = open(lock_file, "w")
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            err = f"luna-vm: another luna-vm session is already holding {persist_img}"
            report_ready(f"err:{err}")
            sys.exit(err)

        if not os.path.exists(persist_img):
            print(f"luna-vm: creating {persist_size} ext4 volume at {persist_img}...", file=sys.stderr)
            with open(persist_img, "wb") as f:
                f.truncate(parse_size(persist_size))
            subprocess.run([MKFS_EXT4, "-q", "-F", "-L", "luna-persist", persist_img], check=True)

        runtime_dir = tempfile.mkdtemp(prefix="luna-vm.")
        meta_dir = os.path.join(runtime_dir, "meta")
        ssh_sock = os.path.join(runtime_dir, "ssh.sock")
        ssh_key = os.path.join(runtime_dir, "id_ed25519")
        icm_host_sock = os.path.join(runtime_dir, "icm.sock")
        metrics_host_sock = os.path.join(runtime_dir, "vm.sock")
        os.makedirs(meta_dir, exist_ok=True)
        with open(runtime_marker, "w", encoding="utf-8") as f:
            f.write(runtime_dir)

        vm_proc = None
        icm_proc = None
        metrics_proc = None
        bridge_proc = None
        shutting_down = False
        ssh_opts = make_ssh_opts(ssh_sock, ssh_key)

        def cleanup():
            nonlocal shutting_down
            if shutting_down:
                return
            shutting_down = True
            terminate_proc(bridge_proc, timeout=3)
            terminate_proc(metrics_proc, timeout=3)
            terminate_proc(icm_proc, timeout=3)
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
                terminate_proc(vm_proc, timeout=5)
            for path in (runtime_marker, state_file, ssh_cfg_file):
                if os.path.isfile(path):
                    try:
                        with open(path, "r", encoding="utf-8") as f:
                            text = f.read()
                        if runtime_dir in text:
                            os.unlink(path)
                    except OSError:
                        pass
            shutil.rmtree(runtime_dir, ignore_errors=True)

        def on_signal(signum, _frame):
            cleanup()
            sys.exit(0 if daemon and signum in (signal.SIGTERM, signal.SIGINT) else 128 + signum)

        signal.signal(signal.SIGTERM, on_signal)
        signal.signal(signal.SIGHUP, on_signal)
        if daemon:
            signal.signal(signal.SIGINT, on_signal)

        try:
            subprocess.run(
                [SSH_KEYGEN, "-q", "-t", "ed25519", "-N", "", "-f", ssh_key],
                stdout=subprocess.DEVNULL,
                check=True,
            )
            shutil.copyfile(f"{ssh_key}.pub", os.path.join(meta_dir, "authorized_keys"))
            os.chmod(os.path.join(meta_dir, "authorized_keys"), 0o644)

            # ellie's rex server, so i can drive terminals on th mac. forwarded as a unix socket, not tcp:
            # th guest end is a 0600 socket in a 0700 luna dir, so only luna (nd root) can reach it
            rex_host_sock = os.environ.get(
                "LUNA_VM_REX_SOCKET", os.path.expanduser("~/Library/Application Support/rex/server.sock")
            ).strip()
            rex_forward = bool(rex_host_sock) and os.path.exists(rex_host_sock)
            if not rex_forward and rex_host_sock:
                print(f"luna-vm: warning: no rex server socket at {rex_host_sock}, not forwarding rex", file=sys.stderr)

            # ellie's mac rex-inbox hub socket so guest agents can message sibling Rex panes directly
            rex_inbox_host_sock = os.environ.get(
                "LUNA_VM_REX_INBOX_SOCKET",
                os.path.expanduser("~/.local/state/rex-inbox/hub.sock"),
            ).strip()
            rex_inbox_forward = bool(rex_inbox_host_sock) and os.path.exists(rex_inbox_host_sock)

            # host-side icm stdio MCP bridge: each guest connection forks a real `icm serve` on th mac
            icm_bin = resolve_icm_bin()
            icm_forward = False
            if icm_bin:
                icm_log = open(os.path.join(runtime_dir, "icm-bridge.log"), "wb")
                icm_proc = subprocess.Popen(
                    [SOCAT, f"UNIX-LISTEN:{icm_host_sock},mode=0600,fork", f"EXEC:{icm_bin} serve"],
                    stdin=subprocess.DEVNULL,
                    stdout=icm_log,
                    stderr=subprocess.STDOUT,
                )
                icm_log.close()
                for _ in range(40):
                    if os.path.exists(icm_host_sock):
                        icm_forward = True
                        break
                    if icm_proc.poll() is not None:
                        break
                    time.sleep(0.05)
                if not icm_forward:
                    print("luna-vm: warning: host icm socat bridge failed to start", file=sys.stderr)
                    terminate_proc(icm_proc, timeout=2)
                    icm_proc = None

            # host-side socat TLS bridge 2 tailnet vmauth (read-only enforced server-side by vmauth)
            metrics_host, metrics_port = resolve_metrics_target()
            metrics_forward = False
            if metrics_host:
                metrics_log = open(os.path.join(runtime_dir, "metrics-bridge.log"), "wb")
                metrics_proc = subprocess.Popen(
                    [
                        SOCAT,
                        f"UNIX-LISTEN:{metrics_host_sock},mode=0600,fork",
                        f"OPENSSL:{metrics_host}:{metrics_port},cafile={CA_BUNDLE},snihost={metrics_host}",
                    ],
                    stdin=subprocess.DEVNULL,
                    stdout=metrics_log,
                    stderr=subprocess.STDOUT,
                )
                metrics_log.close()
                for _ in range(40):
                    if os.path.exists(metrics_host_sock):
                        metrics_forward = True
                        break
                    if metrics_proc.poll() is not None:
                        break
                    time.sleep(0.05)
                if not metrics_forward:
                    print("luna-vm: warning: host metrics socat bridge failed to start", file=sys.stderr)
                    terminate_proc(metrics_proc, timeout=2)
                    metrics_proc = None

            bridge_forward_opts = []
            if rex_forward:
                bridge_forward_opts += ["-R", f"{REX_GUEST_SOCK}:{rex_host_sock}"]
            if rex_inbox_forward:
                bridge_forward_opts += ["-R", f"{REX_INBOX_GUEST_SOCK}:{rex_inbox_host_sock}"]
            if icm_forward:
                bridge_forward_opts += ["-R", f"{ICM_GUEST_SOCK}:{icm_host_sock}"]
            if metrics_forward:
                bridge_forward_opts += ["-R", f"{METRICS_GUEST_SOCK}:{metrics_host_sock}"]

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
                    # preserve per-session REX_* from attaching Mac tabs or a guest rex server
                    f.write(
                        'if [ -z "''${REX_SERVER:-}" ]; then export REX_SERVER='
                        + shlex.quote(REX_GUEST_SOCK)
                        + '; fi\n'
                    )
                    if os.environ.get("REX_BLOCK"):
                        f.write(
                            'if [ -z "''${REX_BLOCK:-}" ]; then export REX_BLOCK='
                            + shlex.quote(os.environ["REX_BLOCK"])
                            + '; fi\n'
                        )
                    if os.environ.get("REX_SESSION"):
                        f.write(
                            'if [ -z "''${REX_SESSION:-}" ]; then export REX_SESSION='
                            + shlex.quote(os.environ["REX_SESSION"])
                            + '; fi\n'
                        )
                if rex_inbox_forward:
                    f.write(f"export REX_INBOX_SOCKET={shlex.quote(REX_INBOX_GUEST_SOCK)}\n")
                    f.write("export REX_INBOX_VIA=local\n")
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

            if not daemon:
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
                    msg = "luna-vm: vfkit exited unexpectedly."
                    with open(vfkit_log_path, "r", encoding="utf-8", errors="replace") as f:
                        msg += "\n" + f.read()
                    if os.path.isfile(console_log_path):
                        with open(console_log_path, "r", encoding="utf-8", errors="replace") as f:
                            msg += "".join(f.readlines()[-40:])
                    report_ready(f"err:{msg}")
                    sys.exit(msg)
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
                msg = "luna-vm: timed out waiting for ssh over vsock."
                with open(vfkit_log_path, "r", encoding="utf-8", errors="replace") as f:
                    msg += "\n" + f.read()
                if os.path.isfile(console_log_path):
                    with open(console_log_path, "r", encoding="utf-8", errors="replace") as f:
                        msg += "".join(f.readlines()[-40:])
                report_ready(f"err:{msg}")
                sys.exit(msg)

            def start_bridge():
                if not bridge_forward_opts:
                    return None
                bridge_log = open(os.path.join(runtime_dir, "ssh-bridge.log"), "wb")
                proc = subprocess.Popen(
                    [
                        SSH,
                        "-N",
                        "-o", "ExitOnForwardFailure=yes",
                        "-o", "ServerAliveInterval=15",
                        "-o", "ServerAliveCountMax=3",
                        *ssh_opts,
                        *bridge_forward_opts,
                        "luna@localhost",
                    ],
                    stdin=subprocess.DEVNULL,
                    stdout=bridge_log,
                    stderr=subprocess.STDOUT,
                )
                bridge_log.close()
                return proc

            bridge_proc = start_bridge()

            # sync brain, mcp configs (luna-icm-mcp), and herdr integrations once at boot
            sync_res = subprocess.run(
                [SSH, *ssh_opts, "luna@localhost", SYNC_CMD],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
            )
            if sync_res.returncode != 0:
                msg = f"luna-vm: guest sync failed:\n{sync_res.stdout}"
                report_ready(f"err:{msg}")
                sys.exit(msg)

            write_ssh_config(state_dir, ssh_sock, ssh_key)
            state_data = {
                "pid": os.getpid(),
                "vm_pid": vm_proc.pid,
                "runtime_dir": runtime_dir,
                "workdir": workdir,
                "extra_shares": extra_shares,
                "daemon": daemon,
                "rex_forward": rex_forward,
                "rex_inbox_forward": rex_inbox_forward,
                "icm_forward": icm_forward,
                "metrics_forward": metrics_forward,
            }
            tmp_state = state_file + ".tmp"
            with open(tmp_state, "w", encoding="utf-8") as f:
                json.dump(state_data, f, indent=2)
            os.replace(tmp_state, state_file)

            report_ready("ok")

            if daemon:
                while vm_proc.poll() is None:
                    if bridge_forward_opts and (bridge_proc is None or bridge_proc.poll() is not None):
                        bridge_proc = start_bridge()
                    time.sleep(1.0)
                return 0

            if on_ready is not None:
                return on_ready(state_data, ssh_opts, meta_dir)
            return 0
        finally:
            cleanup()


    def start_daemon(state_dir, workdir, extra_shares, persist_size):
        existing = load_running_state(state_dir)
        if existing:
            if os.path.realpath(existing["workdir"]) != os.path.realpath(workdir):
                sys.exit(
                    f"luna-vm: already running on {existing['workdir']} (requested {workdir}).\n"
                    "Run 'luna-vm down' first to switch workspaces."
                )
            return existing, False

        os.makedirs(state_dir, exist_ok=True)
        spec_dir = tempfile.mkdtemp(prefix="luna-vm-boot.")
        spec_path = os.path.join(spec_dir, "spec.json")
        ready_file = os.path.join(spec_dir, "ready")
        log_path = os.path.join(state_dir, "daemon.log")
        with open(spec_path, "w", encoding="utf-8") as f:
            json.dump(
                {
                    "workdir": workdir,
                    "extra_shares": extra_shares,
                    "persist_size": persist_size,
                    "ready_file": ready_file,
                },
                f,
            )

        if extra_shares:
            extras_desc = ", ".join(
                f"{s['mountPoint']}={s['hostPath']}" + (":ro" if s["readOnly"] else "")
                for s in extra_shares
            )
            print(
                f"luna-vm: booting background microvm (workspace: {workdir}; extra: {extras_desc})...",
                file=sys.stderr,
            )
        else:
            print(f"luna-vm: booting background microvm (workspace: {workdir})...", file=sys.stderr)

        with open(log_path, "wb") as logf:
            proc = subprocess.Popen(
                [sys.executable, sys.argv[0], "--_supervise", spec_path],
                stdin=subprocess.DEVNULL,
                stdout=logf,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )

        try:
            for _ in range(300):
                if os.path.isfile(ready_file):
                    with open(ready_file, "r", encoding="utf-8") as f:
                        status = f.read().strip()
                    if status == "ok":
                        state = load_running_state(state_dir)
                        if state:
                            return state, True
                        sys.exit("luna-vm: daemon reported ready but state.json is missing")
                    if status.startswith("err:"):
                        sys.exit(status[4:])
                if proc.poll() is not None:
                    with open(log_path, "r", encoding="utf-8", errors="replace") as f:
                        sys.exit(f"luna-vm: background daemon exited unexpectedly:\n{f.read()}")
                time.sleep(0.2)
            sys.exit(f"luna-vm: timed out waiting for background daemon (see {log_path})")
        finally:
            shutil.rmtree(spec_dir, ignore_errors=True)


    def stop_daemon(state_dir):
        state = load_running_state(state_dir)
        if not state:
            print("luna-vm: not running", file=sys.stderr)
            return
        pid = state["pid"]
        print(f"luna-vm: stopping microvm (pid {pid}, workspace {state['workdir']})...", file=sys.stderr)
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            return
        for _ in range(100):
            if not pid_alive(pid):
                print("luna-vm: stopped", file=sys.stderr)
                return
            time.sleep(0.2)
        sys.exit(f"luna-vm: timed out waiting for pid {pid} to exit")


    def print_status(state_dir):
        state = load_running_state(state_dir)
        if not state:
            print("luna-vm: not running")
            sys.exit(1)
        bridges = []
        if state.get("rex_forward"):
            bridges.append("rex")
        if state.get("rex_inbox_forward"):
            bridges.append("rex-inbox")
        if state.get("icm_forward"):
            bridges.append("icm")
        if state.get("metrics_forward"):
            bridges.append("metrics")
        mode_str = "daemon" if state.get("daemon") else "foreground"
        print(f"luna-vm: running ({mode_str}, pid {state['pid']})")
        print(f"  workspace:  {state['workdir']}")
        for s in state.get("extra_shares", []):
            ro = ":ro" if s.get("readOnly") else ""
            print(f"  share:      {s['mountPoint']} -> {s['hostPath']}{ro}")
        print(f"  bridges:    {', '.join(bridges) if bridges else 'none'}")
        print(f"  ssh config: {os.path.join(state_dir, 'ssh_config')} (Host luna-sandbox)")


    def main():
        mode, workdir, share_specs, persist_size, claude_args, supervise_spec = parse_args(sys.argv[1:])

        xdg_data = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
        state_dir = os.path.join(xdg_data, "luna-vm")

        if mode == "_supervise":
            with open(supervise_spec, "r", encoding="utf-8") as f:
                spec = json.load(f)
            rc = run_vm_supervisor(
                state_dir=state_dir,
                workdir=spec["workdir"],
                extra_shares=spec["extra_shares"],
                persist_size=spec["persist_size"],
                daemon=True,
                ready_file=spec["ready_file"],
            )
            sys.exit(rc)

        if mode == "status":
            print_status(state_dir)
            sys.exit(0)

        if mode == "down":
            stop_daemon(state_dir)
            sys.exit(0)

        if mode == "attach":
            if share_specs:
                sys.exit("luna-vm: --share cannot be used with --attach (shares must be attached at VM boot)")
            attach_vm(state_dir, claude_args)

        if mode == "up":
            resolved_workdir = detect_workdir(workdir)
            extra_shares = resolve_shares(share_specs)
            state, started = start_daemon(state_dir, resolved_workdir, extra_shares, persist_size)
            if not started:
                print(f"luna-vm: already running on {state['workdir']}", file=sys.stderr)
            print_status(state_dir)
            sys.exit(0)

        running = load_running_state(state_dir)
        if running is not None:
            attach_mode_to_running(running, mode, workdir, share_specs, claude_args)

        resolved_workdir = detect_workdir(workdir)
        extra_shares = resolve_shares(share_specs)

        if mode == "herdr":
            state, _ = start_daemon(state_dir, resolved_workdir, extra_shares, persist_size)
            attach_mode_to_running(state, "herdr", "", [], claude_args)

        def run_foreground(_state_data, ssh_opts, meta_dir):
            remote_cmd = build_agent_cmd(
                mode, "/workspace", extra_shares, meta_dir, claude_args, include_sync=False
            )
            return subprocess.run([SSH, "-t", *ssh_opts, "luna@localhost", remote_cmd]).returncode

        rc = run_vm_supervisor(
            state_dir=state_dir,
            workdir=resolved_workdir,
            extra_shares=extra_shares,
            persist_size=persist_size,
            daemon=False,
            on_ready=run_foreground,
        )
        sys.exit(rc)


    if __name__ == "__main__":
        main()
  ''
