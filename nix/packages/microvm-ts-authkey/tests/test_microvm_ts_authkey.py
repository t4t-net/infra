import json
import os
import stat
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs

import microvm_ts_authkey as mod


class FakeTailscaleHandler(BaseHTTPRequestHandler):
    requests_seen: list[dict] = []

    def log_message(self, format, *args):  # noqa: A002
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode("utf-8")
        if self.path == "/api/v2/oauth/token":
            form = parse_qs(raw)
            self.__class__.requests_seen.append({"path": self.path, "form": form})
            if form.get("client_id") == ["cid-1"] and form.get("client_secret") == ["csec-1"]:
                resp = json.dumps({"access_token": "tok-xyz"}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(resp)
            else:
                self.send_response(401)
                self.end_headers()
                self.wfile.write(b"bad creds")
        elif self.path == "/api/v2/tailnet/-/keys":
            payload = json.loads(raw)
            self.__class__.requests_seen.append(
                {
                    "path": self.path,
                    "auth": self.headers.get("Authorization"),
                    "payload": payload,
                }
            )
            resp = json.dumps({"id": "k1", "key": "tskey-auth-single-use-123"}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(resp)
        else:
            self.send_response(404)
            self.end_headers()


class TestMicrovmTsAuthkey(unittest.TestCase):
    def setUp(self):
        FakeTailscaleHandler.requests_seen = []
        self.server = HTTPServer(("127.0.0.1", 0), FakeTailscaleHandler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.tmp.cleanup()

    def test_is_tailscale_enrolled(self):
        missing = self.root / "missing.state"
        self.assertFalse(mod.is_tailscale_enrolled(missing))

        unauth = self.root / "unauth.state"
        unauth.write_text(json.dumps({"_machinekey": "privkey:..."}), encoding="utf-8")
        self.assertFalse(mod.is_tailscale_enrolled(unauth))

        enrolled = self.root / "enrolled.state"
        enrolled.write_text(
            json.dumps({"_machinekey": "privkey:...", "_current-profile": "YWJj", "profile-abc": "e30="}),
            encoding="utf-8",
        )
        self.assertTrue(mod.is_tailscale_enrolled(enrolled))

    def test_rejects_symlink_fifo_and_oversized_state(self):
        real = self.root / "real.state"
        real.write_text(
            json.dumps({"_current-profile": "YWJj", "profile-abc": "e30="}),
            encoding="utf-8",
        )
        link = self.root / "link.state"
        link.symlink_to(real)
        self.assertFalse(mod.is_tailscale_enrolled(link))

        fifo = self.root / "fifo.state"
        os.mkfifo(fifo)
        self.assertFalse(mod.is_tailscale_enrolled(fifo))

        huge = self.root / "huge.state"
        huge.write_bytes(b" " * (mod.MAX_STATE_FILE_BYTES + 1))
        self.assertFalse(mod.is_tailscale_enrolled(huge))

    def test_mints_single_use_key_when_unenrolled(self):
        state = self.root / "tailscaled.state"
        out = self.root / "creds" / "ts-authkey"
        oauth = self.root / "oauth.env"
        oauth.write_text("TS_OAUTH_CLIENT_ID=cid-1\nTS_OAUTH_CLIENT_SECRET=csec-1\n", encoding="utf-8")

        rc = mod.main(
            [
                "--state-file",
                str(state),
                "--output",
                str(out),
                "--oauth-env",
                str(oauth),
                "--tags",
                "tag:infra,tag:media",
                "--description",
                "microvm:peer2peer:canary",
                "--expiry-seconds",
                "180",
                "--api-base",
                f"http://127.0.0.1:{self.port}",
            ]
        )
        self.assertEqual(rc, 0)
        self.assertEqual(out.read_text(encoding="utf-8"), "tskey-auth-single-use-123\n")
        self.assertEqual(stat.S_IMODE(os.stat(out).st_mode), 0o600)
        self.assertEqual(len(FakeTailscaleHandler.requests_seen), 2)
        create = FakeTailscaleHandler.requests_seen[1]
        self.assertEqual(create["auth"], "Bearer tok-xyz")
        self.assertEqual(create["payload"]["description"], "microvm-peer2peer-canary")
        self.assertEqual(create["payload"]["expirySeconds"], 180)
        self.assertEqual(
            create["payload"]["capabilities"]["devices"]["create"],
            {
                "reusable": False,
                "ephemeral": False,
                "preauthorized": True,
                "tags": ["tag:infra", "tag:media"],
            },
        )

    def test_skips_and_cleans_stale_key_when_enrolled(self):
        state = self.root / "tailscaled.state"
        state.write_text(
            json.dumps({"_current-profile": "YWJj", "profile-abc": "e30="}),
            encoding="utf-8",
        )
        out = self.root / "creds" / "ts-authkey"
        out.parent.mkdir(parents=True)
        out.write_text("stale-key\n", encoding="utf-8")
        oauth = self.root / "oauth.env"
        oauth.write_text("TS_OAUTH_CLIENT_ID=cid-1\nTS_OAUTH_CLIENT_SECRET=csec-1\n", encoding="utf-8")

        rc = mod.main(
            [
                "--state-file",
                str(state),
                "--output",
                str(out),
                "--oauth-env",
                str(oauth),
                "--tags",
                "tag:infra",
                "--api-base",
                f"http://127.0.0.1:{self.port}",
            ]
        )
        self.assertEqual(rc, 0)
        self.assertFalse(out.exists())
        self.assertEqual(FakeTailscaleHandler.requests_seen, [])

    def test_cleanup_if_enrolled_removes_stale_key_only_when_enrolled(self):
        state = self.root / "tailscaled.state"
        out = self.root / "creds" / "ts-authkey"
        out.parent.mkdir(parents=True)
        out.write_text("still-needed-key\n", encoding="utf-8")

        # Not enrolled yet -> must leave the key in place (guest may still be reading it).
        rc = mod.main(
            [
                "--state-file",
                str(state),
                "--output",
                str(out),
                "--cleanup-if-enrolled",
            ]
        )
        self.assertEqual(rc, 0)
        self.assertTrue(out.exists())
        self.assertEqual(FakeTailscaleHandler.requests_seen, [])

        state.write_text(
            json.dumps({"_current-profile": "YWJj", "profile-abc": "e30="}),
            encoding="utf-8",
        )
        rc = mod.main(
            [
                "--state-file",
                str(state),
                "--output",
                str(out),
                "--cleanup-if-enrolled",
            ]
        )
        self.assertEqual(rc, 0)
        self.assertFalse(out.exists())
        self.assertEqual(FakeTailscaleHandler.requests_seen, [])

    def test_missing_oauth_env_exits_cleanly(self):
        state = self.root / "tailscaled.state"
        out = self.root / "creds" / "ts-authkey"
        oauth = self.root / "nonexistent.env"

        rc = mod.main(
            [
                "--state-file",
                str(state),
                "--output",
                str(out),
                "--oauth-env",
                str(oauth),
                "--tags",
                "tag:infra",
                "--api-base",
                f"http://127.0.0.1:{self.port}",
            ]
        )
        self.assertEqual(rc, 0)
        self.assertFalse(out.exists())
        self.assertEqual(FakeTailscaleHandler.requests_seen, [])


if __name__ == "__main__":
    unittest.main()
