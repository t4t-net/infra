{
  lib,
  writeShellApplication,
  vm,
  e2fsprogs,
  flock,
  openssh,
  socat,
  gnused,
  coreutils,
}:
let
  runner = vm.config.microvm.runner.vfkit;
in
writeShellApplication {
  name = "luna-vm";
  runtimeInputs = [
    coreutils
    e2fsprogs
    flock
    gnused
    openssh
    socat
  ];
  text = ''
    set -euo pipefail

    STATE_DIR="''${XDG_DATA_HOME:-$HOME/.local/share}/luna-vm"
    PERSIST_IMG="$STATE_DIR/persist.img"
    LOCK_FILE="$STATE_DIR/persist.lock"
    PERSIST_SIZE="20G"
    MODE="claude"
    WORKDIR=""
    CLAUDE_ARGS=()

    usage() {
      cat <<'EOF'
    Usage: luna-vm [options] [-- claude-args...]

    Boot an isolated NixOS microVM (vfkit) with a persistent ext4 volume and
    mount the active repo/directory at /workspace inside the VM.

    Options:
      --shell             Drop into an interactive bash shell instead of claude
      --agy               Launch antigravity-cli (agy) instead of claude
      --workspace <dir>   Share <dir> as /workspace (default: jj/git root or $PWD)
      --size <size>       Initial size for persist.img if creating it (default: 20G)
      -h, --help          Show this help
    EOF
    }

    while [[ $# -gt 0 ]]; do
      case "$1" in
        --shell)
          MODE="shell"
          shift
          ;;
        --agy)
          MODE="agy"
          shift
          ;;
        --workspace)
          WORKDIR="$2"
          shift 2
          ;;
        --size)
          PERSIST_SIZE="$2"
          shift 2
          ;;
        -h|--help)
          usage
          exit 0
          ;;
        --)
          shift
          CLAUDE_ARGS+=("$@")
          break
          ;;
        *)
          CLAUDE_ARGS+=("$1")
          shift
          ;;
      esac
    done

    if [[ -z "$WORKDIR" ]]; then
      if command -v jj >/dev/null 2>&1 && jj root >/dev/null 2>&1; then
        WORKDIR="$(jj root)"
      elif command -v git >/dev/null 2>&1 && git rev-parse --show-toplevel >/dev/null 2>&1; then
        WORKDIR="$(git rev-parse --show-toplevel)"
      else
        WORKDIR="$PWD"
      fi
    fi
    WORKDIR="$(cd "$WORKDIR" && pwd -P)"

    mkdir -p "$STATE_DIR"

    # Only one VM can mount persist.img read-write at a time.
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
      echo "luna-vm: another luna-vm session is already holding $PERSIST_IMG" >&2
      exit 1
    fi

    if [[ ! -f "$PERSIST_IMG" ]]; then
      echo "luna-vm: creating $PERSIST_SIZE ext4 volume at $PERSIST_IMG..." >&2
      truncate -s "$PERSIST_SIZE" "$PERSIST_IMG"
      mkfs.ext4 -q -F -L luna-persist "$PERSIST_IMG"
    fi

    RUNTIME_DIR="$(mktemp -d "''${TMPDIR:-/tmp}/luna-vm.XXXXXX")"
    META_DIR="$RUNTIME_DIR/meta"
    SSH_SOCK="$RUNTIME_DIR/ssh.sock"
    SSH_KEY="$RUNTIME_DIR/id_ed25519"
    mkdir -p "$META_DIR"

    ssh-keygen -q -t ed25519 -N "" -f "$SSH_KEY" >/dev/null
    cp "$SSH_KEY.pub" "$META_DIR/authorized_keys"
    chmod 644 "$META_DIR/authorized_keys"

    : > "$META_DIR/env"
    chmod 600 "$META_DIR/env"
    if [[ -n "''${ANTHROPIC_API_KEY:-}" ]]; then
      printf 'export ANTHROPIC_API_KEY=%q\n' "$ANTHROPIC_API_KEY" >> "$META_DIR/env"
    fi

    # Stage personality + project memories from host (read-only into /run/luna-meta)
    if [[ -f "$HOME/.claude/CLAUDE.md" ]]; then
      mkdir -p "$META_DIR/claude"
      cp -L "$HOME/.claude/CLAUDE.md" "$META_DIR/claude/CLAUDE.md"
    fi
    PROJECT_SLUG="$(printf '%s' "$WORKDIR" | sed 's|/|-|g')"
    if [[ -d "$HOME/.claude/projects/$PROJECT_SLUG/memory" ]]; then
      mkdir -p "$META_DIR/claude-memory"
      cp -L "$HOME/.claude/projects/$PROJECT_SLUG/memory"/*.md "$META_DIR/claude-memory/" 2>/dev/null || true
    fi
    if [[ -f "$HOME/.gemini/GEMINI.md" ]]; then
      mkdir -p "$META_DIR/gemini"
      cp -L "$HOME/.gemini/GEMINI.md" "$META_DIR/gemini/GEMINI.md"
    fi
    if [[ -d "$HOME/.gemini/config" ]]; then
      cp -RL "$HOME/.gemini/config" "$META_DIR/gemini-config"
    fi
    if [[ -f "$HOME/.gemini/antigravity-cli/title.sh" ]]; then
      cp -L "$HOME/.gemini/antigravity-cli/title.sh" "$META_DIR/gemini-title.sh"
    fi

    RUNNER_SCRIPT="$RUNTIME_DIR/run-vm"
    sed -E \
      -e "s|/var/empty/luna-vm-persist\.img|$PERSIST_IMG|g" \
      -e "s|/var/empty/luna-vm-workspace|$WORKDIR|g" \
      -e "s|/var/empty/luna-vm-meta|$META_DIR|g" \
      -e "s|virtio-serial,stdio|virtio-serial,logFilePath=$RUNTIME_DIR/console.log|g" \
      -e "s|(bin/vfkit)|\1 --device virtio-vsock,port=2222,socketURL=$SSH_SOCK,connect|g" \
      "${runner}/bin/microvm-run" > "$RUNNER_SCRIPT"
    chmod +x "$RUNNER_SCRIPT"

    SSH_OPTS=(
      -i "$SSH_KEY"
      -o "StrictHostKeyChecking=no"
      -o "UserKnownHostsFile=/dev/null"
      -o "LogLevel=ERROR"
      -o "ProxyCommand=socat STDIO UNIX-CONNECT:$SSH_SOCK"
    )

    VM_PID=""
    cleanup() {
      set +e
      if [[ -n "$VM_PID" ]] && kill -0 "$VM_PID" 2>/dev/null; then
        if [[ -S "$SSH_SOCK" ]]; then
          ssh "''${SSH_OPTS[@]}" -o "ConnectTimeout=2" luna@localhost "sudo poweroff" >/dev/null 2>&1 || true
        fi
        for _ in $(seq 1 30); do
          kill -0 "$VM_PID" 2>/dev/null || break
          sleep 0.2
        done
        if kill -0 "$VM_PID" 2>/dev/null; then
          kill -TERM "$VM_PID" 2>/dev/null || true
          wait "$VM_PID" 2>/dev/null || true
        fi
      fi
      rm -rf "$RUNTIME_DIR"
    }
    trap cleanup EXIT

    echo "luna-vm: booting microvm (workspace: $WORKDIR)..." >&2
    # Run from $RUNTIME_DIR so vfkit's control socket (luna-sandbox.sock) lands in the
    # ephemeral runtime dir instead of polluting $WORKDIR (which breaks jj over VirtioFS).
    (cd "$RUNTIME_DIR" && exec "$RUNNER_SCRIPT") </dev/null >"$RUNTIME_DIR/vfkit.log" 2>&1 &
    VM_PID=$!

    READY=0
    for _ in $(seq 1 150); do
      if ! kill -0 "$VM_PID" 2>/dev/null; then
        echo "luna-vm: vfkit exited unexpectedly. log:" >&2
        cat "$RUNTIME_DIR/vfkit.log" >&2
        [[ -f "$RUNTIME_DIR/console.log" ]] && tail -n 40 "$RUNTIME_DIR/console.log" >&2
        exit 1
      fi
      if [[ -S "$SSH_SOCK" ]] && ssh "''${SSH_OPTS[@]}" -o "ConnectTimeout=1" luna@localhost true 2>/dev/null; then
        READY=1
        break
      fi
      sleep 0.2
    done

    if [[ "$READY" -ne 1 ]]; then
      echo "luna-vm: timed out waiting for ssh over vsock. log:" >&2
      cat "$RUNTIME_DIR/vfkit.log" >&2
      [[ -f "$RUNTIME_DIR/console.log" ]] && tail -n 40 "$RUNTIME_DIR/console.log" >&2
      exit 1
    fi

    SYNC_CMD='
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
      if [ -d /run/luna-meta/claude-memory ]; then
        mkdir -p ~/.claude/projects/-workspace/memory
        cp -f /run/luna-meta/claude-memory/*.md ~/.claude/projects/-workspace/memory/ 2>/dev/null || true
      fi
      : > ~/.gemini/GEMINI.md
      # Prepend sandbox context so agy's global-rule truncation limit doesn't chop it off.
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
    '

    if [[ "$MODE" == "shell" ]]; then
      ssh -t "''${SSH_OPTS[@]}" luna@localhost "
        $SYNC_CMD
        cd /workspace && exec bash -l
      "
    else
      TARGET_BIN="claude"
      if [[ "$MODE" == "agy" ]]; then
        TARGET_BIN="agy"
        # agy's built-in Linux namespace sandbox (sbox) assumes FHS and dies on NixOS with
        # `sbox: exec /proc/self/exe: no such file or directory`; the microVM is already the sandbox.
        HAS_SETTINGS=0
        if [[ ''${#CLAUDE_ARGS[@]} -gt 0 ]]; then
          for arg in "''${CLAUDE_ARGS[@]}"; do
            if [[ "$arg" == "--settings" || "$arg" == --settings=* ]]; then
              HAS_SETTINGS=1
              break
            fi
          done
        fi
        if [[ "$HAS_SETTINGS" -eq 0 ]]; then
          CLAUDE_ARGS=(--settings '{"enableTerminalSandbox": false}' "''${CLAUDE_ARGS[@]}")
        fi
      fi
      REMOTE_ARGS=""
      if [[ ''${#CLAUDE_ARGS[@]} -gt 0 ]]; then
        printf -v REMOTE_ARGS '%q ' "''${CLAUDE_ARGS[@]}"
      fi
      ssh -t "''${SSH_OPTS[@]}" luna@localhost "
        $SYNC_CMD
        cd /workspace && exec $TARGET_BIN $REMOTE_ARGS
      "
    fi
  '';
}
