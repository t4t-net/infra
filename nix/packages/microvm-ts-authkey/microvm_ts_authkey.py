#!/usr/bin/env python3
"""Host-side helper that mints a single-use, short-lived, pre-tagged Tailscale auth key
for a cattle microVM when its persisted tailscaled.state is not yet enrolled.

Keeps the Tailscale OAuth client credentials strictly on the host (never exposed to VMs).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import stat
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

DEFAULT_API_BASE = "https://api.tailscale.com"
MAX_STATE_FILE_BYTES = 1024 * 1024


def _read_regular_file_capped(path: Path, max_bytes: int) -> str:
    """Read a regular file without following symlinks, blocking on FIFOs, or reading unbounded data."""
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    fd = os.open(path, flags)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise OSError(f"{path} is not a regular file")
        if st.st_size > max_bytes:
            raise OSError(f"{path} exceeds {max_bytes} bytes")
        chunks: list[bytes] = []
        remaining = max_bytes + 1
        while remaining > 0:
            chunk = os.read(fd, min(65536, remaining))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        data = b"".join(chunks)
        if len(data) > max_bytes:
            raise OSError(f"{path} exceeds {max_bytes} bytes")
        return data.decode("utf-8")
    finally:
        os.close(fd)


def is_tailscale_enrolled(state_file: Path) -> bool:
    """Return True if tailscaled.state already holds an authenticated login profile."""
    try:
        raw = _read_regular_file_capped(state_file, MAX_STATE_FILE_BYTES).strip()
    except (OSError, UnicodeDecodeError):
        return False
    if not raw:
        return False
    try:
        data = json.loads(raw)
    except json.JSONDecodeError:
        return False
    if not isinstance(data, dict):
        return False
    current = data.get("_current-profile")
    if not current:
        return False
    return any(k.startswith("profile-") and data.get(k) for k in data)


def load_oauth_env(path: Path) -> tuple[str, str] | None:
    """Parse KEY=VALUE lines from an OpenBao-rendered env file; return None if missing/incomplete."""
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return None
    env: dict[str, str] = {}
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        env[k.strip()] = v.strip().strip('"').strip("'")
    cid = env.get("TS_OAUTH_CLIENT_ID", "")
    csec = env.get("TS_OAUTH_CLIENT_SECRET", "")
    if not cid or not csec:
        return None
    return cid, csec


def exchange_oauth_token(
    api_base: str, client_id: str, client_secret: str, timeout: float = 30.0
) -> str:
    url = f"{api_base.rstrip('/')}/api/v2/oauth/token"
    body = urllib.parse.urlencode(
        {
            "grant_type": "client_credentials",
            "client_id": client_id,
            "client_secret": client_secret,
        }
    ).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=body,
        headers={"Content-Type": "application/x-www-form-urlencoded"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        payload = json.loads(resp.read().decode("utf-8"))
    token = payload.get("access_token")
    if not token:
        raise RuntimeError("Tailscale OAuth response missing access_token")
    return token


def sanitize_description(description: str) -> str:
    """Tailscale API key descriptions allow only alphanumeric, space, and hyphen (max 50 chars)."""
    cleaned = re.sub(r"[^A-Za-z0-9 -]+", "-", description).strip()
    return (cleaned or "microvm-auto-enroll")[:50]


def mint_auth_key(
    api_base: str,
    tailnet: str,
    access_token: str,
    tags: list[str],
    expiry_seconds: int,
    description: str,
    timeout: float = 30.0,
) -> str:
    url = f"{api_base.rstrip('/')}/api/v2/tailnet/{urllib.parse.quote(tailnet, safe='')}/keys"
    body = json.dumps(
        {
            "capabilities": {
                "devices": {
                    "create": {
                        "reusable": False,
                        "ephemeral": False,
                        "preauthorized": True,
                        "tags": tags,
                    }
                }
            },
            "expirySeconds": expiry_seconds,
            "description": sanitize_description(description),
        }
    ).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=body,
        headers={
            "Authorization": f"Bearer {access_token}",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        payload = json.loads(resp.read().decode("utf-8"))
    key = payload.get("key")
    if not key:
        raise RuntimeError("Tailscale key creation response missing key")
    return key


def write_secret_atomic(output: Path, content: str) -> None:
    output.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(output.parent, 0o700)
    fd, tmp_name = tempfile.mkstemp(prefix=".ts-authkey-", dir=str(output.parent))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
            if not content.endswith("\n"):
                f.write("\n")
        os.replace(tmp_name, output)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def remove_if_exists(path: Path) -> None:
    try:
        path.unlink()
    except FileNotFoundError:
        pass


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state-file", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--oauth-env", type=Path)
    parser.add_argument("--tags", help="Comma-separated Tailscale tags (e.g. tag:infra)")
    parser.add_argument("--description", default="microvm-auto-enroll")
    parser.add_argument("--tailnet", default="-")
    parser.add_argument("--expiry-seconds", type=int, default=300)
    parser.add_argument("--api-base", default=DEFAULT_API_BASE)
    parser.add_argument("--cleanup", action="store_true", help="Remove the output authkey file and exit")
    parser.add_argument(
        "--cleanup-if-enrolled",
        action="store_true",
        help="Remove the output authkey file only if the state file is already enrolled, and exit without minting",
    )
    args = parser.parse_args(argv)

    if args.cleanup:
        remove_if_exists(args.output)
        return 0

    if args.cleanup_if_enrolled:
        if is_tailscale_enrolled(args.state_file):
            remove_if_exists(args.output)
            print(
                f"microvm-ts-authkey: {args.state_file} is enrolled; removed stale authkey",
                file=sys.stderr,
            )
        return 0

    if args.oauth_env is None:
        parser.error("--oauth-env is required unless cleaning up")
    if args.tags is None:
        parser.error("--tags is required unless cleaning up")

    args.output.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(args.output.parent, 0o700)

    if is_tailscale_enrolled(args.state_file):
        remove_if_exists(args.output)
        print(f"microvm-ts-authkey: {args.state_file} is already enrolled; skipping mint", file=sys.stderr)
        return 0

    tags = [t.strip() for t in args.tags.split(",") if t.strip()]
    if not tags:
        print("microvm-ts-authkey: at least one Tailscale tag is required for OAuth auth keys", file=sys.stderr)
        return 1

    creds = load_oauth_env(args.oauth_env)
    if creds is None:
        remove_if_exists(args.output)
        print(
            "microvm-ts-authkey: configured env file is missing or incomplete; skipping automatic enrollment",
            file=sys.stderr,
        )
        return 0

    client_id, client_secret = creds
    try:
        token = exchange_oauth_token(args.api_base, client_id, client_secret)
        key = mint_auth_key(
            args.api_base,
            args.tailnet,
            token,
            tags,
            args.expiry_seconds,
            args.description,
        )
    except urllib.error.HTTPError as exc:
        err_body = exc.read().decode("utf-8", errors="replace").strip()
        print(
            f"microvm-ts-authkey: Tailscale API error ({exc.code}): {err_body}",
            file=sys.stderr,
        )
        return 1
    except urllib.error.URLError as exc:
        print(f"microvm-ts-authkey: Tailscale API unreachable: {exc.reason}", file=sys.stderr)
        return 1

    write_secret_atomic(args.output, key)
    print(
        f"microvm-ts-authkey: minted {args.expiry_seconds}s single-use key for tags={','.join(tags)}",
        file=sys.stderr,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
