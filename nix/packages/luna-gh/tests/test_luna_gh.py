import base64
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
import urllib.error
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import luna_gh  # noqa: E402

OPENSSL = os.environ.get("LUNA_GH_OPENSSL", "openssl")


def unb64(part):
    return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))


class JwtTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # a throwaway key just 4 th test, never leaves th tempdir
        cls.dir = tempfile.TemporaryDirectory()
        d = Path(cls.dir.name)
        subprocess.run([OPENSSL, "genrsa", "-out", d / "k.pem", "2048"], check=True, capture_output=True)
        subprocess.run([OPENSSL, "rsa", "-in", d / "k.pem", "-pubout", "-out", d / "pub.pem"], check=True, capture_output=True)
        cls.key = (d / "k.pem").read_bytes()
        cls.pub = d / "pub.pem"

    @classmethod
    def tearDownClass(cls):
        cls.dir.cleanup()

    def test_claims_and_signature_verify(self):
        jwt = luna_gh.sign_jwt("5958174", self.key, 1_000_000, OPENSSL)
        head, body, sig = jwt.split(".")
        self.assertEqual(json.loads(unb64(head)), {"alg": "RS256", "typ": "JWT"})
        self.assertEqual(json.loads(unb64(body)), {"iat": 999_940, "exp": 1_000_540, "iss": "5958174"})
        with tempfile.NamedTemporaryFile() as s:
            s.write(unb64(sig))
            s.flush()
            ok = subprocess.run(
                [OPENSSL, "dgst", "-sha256", "-verify", self.pub, "-signature", s.name],
                input=f"{head}.{body}".encode(),
                capture_output=True,
            )
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)

    def test_installation_token_flow_org_fallback(self):
        calls = []

        def fake_api(method, path, bearer):
            calls.append((method, path))
            if path == "/orgs/t4t-net/installation":
                return {"id": 42, "account": {"login": "t4t-net"}}
            return {"token": "tok", "expires_at": "later", "permissions": {}}

        cfg = luna_gh.Config.from_env({"LUNA_GH_OPENSSL": OPENSSL})
        tok = luna_gh.installation_token(cfg, read_key=lambda _: self.key, api=fake_api, now=lambda: 1_000_000)
        self.assertEqual(tok["token"], "tok")
        self.assertEqual(tok["installation_id"], 42)
        self.assertEqual(tok["target"], "t4t-net")
        self.assertEqual(calls, [("GET", "/orgs/t4t-net/installation"), ("POST", "/app/installations/42/access_tokens")])

    def test_installation_token_flow_repo(self):
        calls = []

        def fake_api(method, path, bearer):
            calls.append((method, path))
            if path == "/repos/rv32ima/dotfiles/installation":
                return {"id": 99, "account": {"login": "rv32ima"}}
            return {"token": "dot-tok", "expires_at": "later", "permissions": {}}

        cfg = luna_gh.Config.from_env({"LUNA_GH_OPENSSL": OPENSSL})
        tok = luna_gh.installation_token(
            cfg, repo="rv32ima/dotfiles", read_key=lambda _: self.key, api=fake_api, now=lambda: 1_000_000
        )
        self.assertEqual(tok["token"], "dot-tok")
        self.assertEqual(tok["installation_id"], 99)
        self.assertEqual(tok["target"], "rv32ima")
        self.assertEqual(
            calls,
            [("GET", "/repos/rv32ima/dotfiles/installation"), ("POST", "/app/installations/99/access_tokens")],
        )

    def test_installation_token_flow_user_fallback_on_404(self):
        calls = []

        def fake_api(method, path, bearer):
            calls.append((method, path))
            if path == "/orgs/rv32ima/installation":
                raise urllib.error.HTTPError(path, 404, "Not Found", {}, io.BytesIO(b""))
            if path == "/users/rv32ima/installation":
                return {"id": 77, "account": {"login": "rv32ima"}}
            return {"token": "user-tok", "expires_at": "later", "permissions": {}}

        cfg = luna_gh.Config.from_env({"LUNA_GH_OPENSSL": OPENSSL, "LUNA_GH_ORG": "rv32ima"})
        tok = luna_gh.installation_token(cfg, read_key=lambda _: self.key, api=fake_api, now=lambda: 1_000_000)
        self.assertEqual(tok["token"], "user-tok")
        self.assertEqual(tok["installation_id"], 77)
        self.assertEqual(
            calls,
            [
                ("GET", "/orgs/rv32ima/installation"),
                ("GET", "/users/rv32ima/installation"),
                ("POST", "/app/installations/77/access_tokens"),
            ],
        )


class RepoParsingTest(unittest.TestCase):
    def test_parse_repo_formats(self):
        cases = {
            "t4t-net/infra": "t4t-net/infra",
            "rv32ima/dotfiles.git": "rv32ima/dotfiles",
            "/rv32ima/dotfiles.git": "rv32ima/dotfiles",
            "github.com/rv32ima/dotfiles": "rv32ima/dotfiles",
            "https://github.com/rv32ima/dotfiles.git": "rv32ima/dotfiles",
            "https://eford@github.com/rv32ima/dotfiles.git": "rv32ima/dotfiles",
            "git@github.com:t4t-net/infra.git": "t4t-net/infra",
            "org-299954772@github.com:t4t-net/infra.git": "t4t-net/infra",
            "ssh://git@github.com/t4t-net/infra.git": "t4t-net/infra",
            "rv32ima/dotfiles/info/refs": "rv32ima/dotfiles",
        }
        for raw, expected in cases.items():
            with self.subTest(raw=raw):
                self.assertEqual(luna_gh.parse_repo(raw), expected)

    def test_parse_repo_rejects_non_github(self):
        for raw in (
            "",
            None,
            "not-a-repo",
            "gitlab.com/foo/bar",
            "https://gitlab.com/foo/bar.git",
            "git@gitlab.com:foo/bar.git",
            "git@github-personal:rv32ima/dotfiles.git",
            "evilgithub.com/foo/bar",
            "github.com.evil.com/foo/bar",
            "../evil",
        ):
            with self.subTest(raw=raw):
                self.assertIsNone(luna_gh.parse_repo(raw))

    def test_extract_gh_repo(self):
        self.assertEqual(luna_gh.extract_gh_repo(["pr", "create", "--repo", "rv32ima/dotfiles"]), "rv32ima/dotfiles")
        self.assertEqual(luna_gh.extract_gh_repo(["pr", "list", "-R", "t4t-net/infra"]), "t4t-net/infra")
        self.assertEqual(luna_gh.extract_gh_repo(["pr", "view", "--repo=rv32ima/dotfiles"]), "rv32ima/dotfiles")
        self.assertEqual(luna_gh.extract_gh_repo(["pr", "view", "-Rrv32ima/dotfiles"]), "rv32ima/dotfiles")
        self.assertIsNone(luna_gh.extract_gh_repo(["pr", "create", "--", "--repo", "rv32ima/dotfiles"]))
        self.assertIsNone(luna_gh.extract_gh_repo(["pr", "status"]))

    def test_detect_git_repo_prefers_luna_remote(self):
        with tempfile.TemporaryDirectory() as d:
            subprocess.run(["git", "init", "-q", d], check=True)
            subprocess.run(["git", "-C", d, "remote", "add", "origin", "https://gitlab.com/foo/bar.git"], check=True)
            self.assertIsNone(luna_gh.detect_git_repo(d))
            subprocess.run(["git", "-C", d, "remote", "set-url", "origin", "https://github.com/other/repo.git"], check=True)
            self.assertEqual(luna_gh.detect_git_repo(d), "other/repo")
            subprocess.run(["git", "-C", d, "remote", "add", "luna", "https://github.com/rv32ima/dotfiles.git"], check=True)
            self.assertEqual(luna_gh.detect_git_repo(d), "rv32ima/dotfiles")


class CredentialTest(unittest.TestCase):
    def boom(self, _repo=None):
        raise AssertionError("minted a token it shouldnt have")

    def test_github_https_get_passes_repo(self):
        seen = []

        def fake_token(repo):
            seen.append(repo)
            return "tok"

        out = luna_gh.credential("get", "protocol=https\nhost=github.com\npath=rv32ima/dotfiles.git\n", fake_token)
        self.assertEqual(out, "username=x-access-token\npassword=tok\n")
        self.assertEqual(seen, ["rv32ima/dotfiles"])

    def test_github_https_get_without_path_passes_none(self):
        seen = []

        def fake_token(repo):
            seen.append(repo)
            return "tok"

        out = luna_gh.credential("get", "protocol=https\nhost=github.com\n", fake_token)
        self.assertEqual(out, "username=x-access-token\npassword=tok\n")
        self.assertEqual(seen, [None])

    def test_other_hosts_and_protocols_are_ignored(self):
        self.assertEqual(luna_gh.credential("get", "protocol=https\nhost=gitlab.com\n", self.boom), "")
        self.assertEqual(luna_gh.credential("get", "protocol=http\nhost=github.com\n", self.boom), "")

    def test_store_and_erase_are_noops(self):
        for action in ("store", "erase"):
            self.assertEqual(luna_gh.credential(action, "protocol=https\nhost=github.com\npassword=x\n", self.boom), "")


if __name__ == "__main__":
    unittest.main()
