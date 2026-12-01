"""Tests for scripts/grafana_logs_token.py with a mocked Grafana Cloud API.

No test touches the network: every request goes to an in-process fake. The
tests also check that the admin token never reaches output, files or argv.
"""

from __future__ import annotations

import base64
import datetime as dt
import importlib.util
import io
import json
import secrets
import stat
import subprocess
import sys
import urllib.parse
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location("grafana_logs_token", ROOT / "scripts" / "grafana_logs_token.py")
glt = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = glt
_spec.loader.exec_module(glt)

NOW = dt.datetime(2026, 11, 27, 12, 0, tzinfo=dt.timezone.utc)
STACK = {"id": 1234, "slug": "frstack", "name": "frstack.grafana.net", "regionSlug": "prod-us-east-0",
         "status": "active", "hlInstanceId": 98765, "hlInstanceUrl": "https://logs-prod-006.grafana.net"}
ADMIN_POLICY = {"id": "pol-admin", "name": "owner-admin",
                "scopes": ["stacks:read", "accesspolicies:read", "accesspolicies:write"],
                "realms": [{"type": "org", "identifier": "55"}]}


def make_admin_token(name: str = "owner-admin-cli") -> str:
    blob = {"o": "55", "n": name, "k": secrets.token_hex(16), "m": {"r": "prod-us-east-0"}}
    return "glc_" + base64.b64encode(json.dumps(blob).encode()).decode()


class FakeGrafana:
    """Answers the Grafana Cloud calls the script makes and records each request."""

    def __init__(self) -> None:
        self.requests: list[dict] = []
        self.status: dict[tuple[str, str], int] = {}
        self.stacks = [dict(STACK)]
        self.policies = [dict(ADMIN_POLICY)]
        self.tokens = [{"id": "tok-admin", "name": "cli", "accessPolicyId": "pol-admin"}]
        self.new_token = "glc_" + secrets.token_urlsafe(24)

    def __call__(self, req, timeout):
        parts = urllib.parse.urlsplit(req.full_url)
        query = dict(urllib.parse.parse_qsl(parts.query))
        body = json.loads(req.data) if req.data else None
        self.requests.append({"method": req.get_method(), "url": req.full_url, "path": parts.path,
                              "query": query, "headers": dict(req.header_items()), "body": body})
        key = (req.get_method(), parts.path)
        if key in self.status:
            return self.status[key], json.dumps({"message": "forbidden"}).encode()
        if key == ("GET", "/api/instances"):
            return 200, json.dumps({"items": self.stacks}).encode()
        if key == ("GET", "/api/v1/accesspolicies"):
            items = [p for p in self.policies if "name" not in query or p["name"] == query["name"]]
            return 200, json.dumps({"items": items, "metadata": {"pagination": {}}}).encode()
        if key == ("GET", "/api/v1/tokens"):
            return 200, json.dumps({"items": self.tokens}).encode()
        if key == ("POST", "/api/v1/accesspolicies"):
            policy = dict(body, id="pol-new")
            self.policies.append(policy)
            return 200, json.dumps(policy).encode()
        if key == ("POST", "/api/v1/tokens"):
            return 200, json.dumps({"id": "tok-new", "name": body["name"], "token": self.new_token}).encode()
        return 404, b'{"message":"not found"}'

    def methods(self) -> set[str]:
        return {r["method"] for r in self.requests}


@pytest.fixture
def repo(tmp_path):
    subprocess.run(["git", "init", "-q", str(tmp_path)], check=True)
    (tmp_path / ".gitignore").write_text("mobile/secrets.properties\nios/Config/Secrets.local.xcconfig\n")
    (tmp_path / "ios" / "Config").mkdir(parents=True)
    (tmp_path / "mobile").mkdir()
    return tmp_path


@pytest.fixture
def git_argv(monkeypatch):
    """Records every subprocess argv and child environment the script uses."""
    seen: list[tuple[list[str], dict]] = []
    real = subprocess.run

    def spy(cmd, *a, **kw):
        seen.append((list(cmd), dict(kw.get("env") or {})))
        return real(cmd, *a, **kw)

    monkeypatch.setattr(glt.subprocess, "run", spy)
    return seen


def run(argv, fake, repo, token):
    out, err = io.StringIO(), io.StringIO()
    code = glt.run(argv, env={glt.ENV_VAR: token}, opener=fake, now=NOW, root=repo, stdout=out, stderr=err)
    return code, out.getvalue(), err.getvalue()


def assert_token_absent(token: str, *texts: str) -> None:
    secret_part = json.loads(base64.b64decode(token[4:]))["k"]
    for text in texts:
        assert token not in text
        assert secret_part not in text


def test_dry_run_reports_stack_and_makes_only_get_calls(repo, git_argv):
    token, fake = make_admin_token(), FakeGrafana()
    code, out, err = run(["--dry-run"], fake, repo, token)
    assert code == glt.EXIT_OK, err
    assert fake.methods() == {"GET"}
    for text in ("slug=frstack", "region=prod-us-east-0", "hlInstanceId=98765",
                 "hlInstanceUrl=https://logs-prod-006.grafana.net", "Ready for --apply: yes",
                 "accesspolicies:write yes", "flightrisk-apps-202611"):
        assert text in out
    assert all(r["headers"]["Authorization"] == f"Bearer {token}" for r in fake.requests)
    assert all(r["query"].get("region") == "prod-us-east-0" for r in fake.requests if "/v1/" in r["path"])
    assert not (repo / "mobile" / "secrets.properties").exists()
    assert not (repo / "ios" / "Config" / "Secrets.local.xcconfig").exists()
    assert_token_absent(token, out, err)
    for argv, child_env in git_argv:
        assert_token_absent(token, " ".join(argv))
        assert glt.ENV_VAR not in child_env


def test_read_only_client_refuses_writes():
    http = glt.Http(token="glc_x", read_only=True, redact=glt.Redactor(), opener=FakeGrafana())
    with pytest.raises(glt.ReadOnlyViolation):
        http.request("POST", "https://www.grafana.com/api/v1/tokens?region=us", "create token", ())
    assert http.calls == []


def test_client_refuses_non_grafana_hosts():
    fake = FakeGrafana()
    http = glt.Http(token="glc_x", read_only=True, redact=glt.Redactor(), opener=fake)
    with pytest.raises(glt.ApiError):
        http.request("GET", "https://evil.example.com/api/instances", "list stacks", ())
    assert fake.requests == []


def test_redirects_are_not_followed():
    assert glt._NoRedirect().redirect_request(None, None, 302, "Found", {}, "https://x.example") is None


def test_dry_run_names_missing_write_scope(repo, git_argv):
    token, fake = make_admin_token(), FakeGrafana()
    fake.policies[0]["scopes"] = ["stacks:read", "accesspolicies:read"]
    code, out, err = run(["--dry-run"], fake, repo, token)
    assert code == glt.EXIT_SCOPE
    assert "accesspolicies:write NO" in out
    assert "Add to that policy: accesspolicies:write" in out
    assert fake.methods() == {"GET"}
    assert_token_absent(token, out, err)


def test_dry_run_reports_files_not_ignored(repo, git_argv):
    (repo / ".gitignore").write_text("")
    token, fake = make_admin_token(), FakeGrafana()
    code, out, _ = run(["--dry-run"], fake, repo, token)
    assert code == glt.EXIT_NOT_IGNORED
    assert "NOT gitignored" in out and "Ready for --apply: no" in out


@pytest.mark.parametrize("path,scope", [("/api/instances", "stacks:read"),
                                        ("/api/v1/accesspolicies", "accesspolicies:read")])
@pytest.mark.parametrize("status", [401, 403])
def test_scope_report_on_refused_read(repo, git_argv, path, scope, status):
    token, fake = make_admin_token(), FakeGrafana()
    fake.status[("GET", path)] = status
    code, out, err = run(["--dry-run"], fake, repo, token)
    assert code == glt.EXIT_SCOPE
    assert f"HTTP {status}" in err
    assert f"Add to the admin token's access policy: {scope}" in err
    assert_token_absent(token, out, err)


def test_apply_creates_policy_token_and_files(repo, git_argv):
    token, fake = make_admin_token(), FakeGrafana()
    props = repo / "mobile" / "secrets.properties"
    props.write_text("flightrisk.sentryDsn=keep-me\nflightrisk.lokiUrl=old\n")
    code, out, err = run(["--apply"], fake, repo, token)
    assert code == glt.EXIT_OK, err

    posts = [r for r in fake.requests if r["method"] == "POST"]
    assert [r["path"] for r in posts] == ["/api/v1/accesspolicies", "/api/v1/tokens"]
    policy = posts[0]["body"]
    assert policy["name"] == "flightrisk-app-logs-write"
    assert policy["scopes"] == ["logs:write"]
    assert policy["realms"] == [{"type": "stack", "identifier": "1234", "labelPolicies": []}]
    tok = posts[1]["body"]
    assert tok["accessPolicyId"] == "pol-new"
    assert tok["name"] == "flightrisk-apps-202611"
    assert tok["expiresAt"] == "2027-11-27T12:00:00Z"
    assert all(r["query"]["region"] == "prod-us-east-0" for r in posts)

    xc = repo / "ios" / "Config" / "Secrets.local.xcconfig"
    for path in (props, xc):
        # Windows reports 0o666 or 0o444 for every file and cannot express owner-only modes, so the mode is checked
        # on POSIX only. The file content assertions below run everywhere.
        if sys.platform != "win32":
            assert stat.S_IMODE(path.stat().st_mode) == 0o600
    p_text, x_text = props.read_text(), xc.read_text()
    assert p_text.splitlines() == ["flightrisk.sentryDsn=keep-me",
                                   "flightrisk.lokiUrl=https://logs-prod-006.grafana.net",
                                   "flightrisk.lokiUser=98765", f"flightrisk.lokiToken={fake.new_token}"]
    assert x_text.splitlines() == ["FLIGHTRISK_LOKI_URL = https:/$()/logs-prod-006.grafana.net",
                                   "FLIGHTRISK_LOKI_USER = 98765", f"FLIGHTRISK_LOKI_TOKEN = {fake.new_token}"]
    assert_token_absent(token, out, err, p_text, x_text)
    assert fake.new_token not in out and fake.new_token not in err
    for argv, child_env in git_argv:
        assert_token_absent(token, " ".join(argv))
        assert glt.ENV_VAR not in child_env
    assert not list(repo.rglob(".*.tmp-*"))


def test_apply_reuses_matching_policy(repo, git_argv):
    token, fake = make_admin_token(), FakeGrafana()
    fake.policies.append({"id": "pol-old", "name": "flightrisk-app-logs-write", "scopes": ["logs:write"],
                          "realms": [{"type": "stack", "identifier": "1234", "labelPolicies": []}]})
    code, _, err = run(["--apply"], fake, repo, token)
    assert code == glt.EXIT_OK, err
    posts = [r for r in fake.requests if r["method"] == "POST"]
    assert [r["path"] for r in posts] == ["/api/v1/tokens"]
    assert posts[0]["body"]["accessPolicyId"] == "pol-old"


def test_apply_refuses_mismatched_policy(repo, git_argv):
    token, fake = make_admin_token(), FakeGrafana()
    fake.policies.append({"id": "pol-old", "name": "flightrisk-app-logs-write", "scopes": ["logs:write", "logs:read"],
                          "realms": [{"type": "stack", "identifier": "1234"}]})
    code, _, _ = run(["--apply"], fake, repo, token)
    assert code == glt.EXIT_POLICY_MISMATCH
    assert "POST" not in fake.methods()


def test_apply_refuses_when_files_not_ignored(repo, git_argv):
    (repo / ".gitignore").write_text("mobile/secrets.properties\n")
    token, fake = make_admin_token(), FakeGrafana()
    code, _, err = run(["--apply"], fake, repo, token)
    assert code == glt.EXIT_NOT_IGNORED
    assert "Nothing was created" in err
    assert "POST" not in fake.methods()
    assert not (repo / "mobile" / "secrets.properties").exists()


@pytest.mark.parametrize("path", ["/api/v1/accesspolicies", "/api/v1/tokens"])
def test_apply_scope_report_on_refused_write(repo, git_argv, path):
    token, fake = make_admin_token(), FakeGrafana()
    fake.status[("POST", path)] = 403
    code, out, err = run(["--apply"], fake, repo, token)
    assert code == glt.EXIT_SCOPE
    assert "Add to the admin token's access policy: accesspolicies:write" in err
    assert not (repo / "mobile" / "secrets.properties").exists()
    assert_token_absent(token, out, err)


def test_error_detail_is_scrubbed(repo, git_argv):
    token, fake = make_admin_token(), FakeGrafana()

    other = "glc_" + "otherSecret" + "123"

    def echo_token(req, timeout):
        return 500, json.dumps({"message": f"bad {token} and {other}"}).encode()

    code, out, err = run(["--dry-run"], echo_token, repo, token)
    assert code == glt.EXIT_API
    assert other not in err
    assert_token_absent(token, out, err)


def test_missing_env_var(repo):
    out, err = io.StringIO(), io.StringIO()
    code = glt.run(["--dry-run"], env={}, opener=FakeGrafana(), root=repo, stdout=out, stderr=err)
    assert code == glt.EXIT_USAGE
    assert glt.ENV_VAR in err.getvalue()


def test_several_stacks_need_a_slug(repo, git_argv):
    token, fake = make_admin_token(), FakeGrafana()
    fake.stacks.append(dict(STACK, id=1, slug="other"))
    assert run(["--dry-run"], fake, repo, token)[0] == glt.EXIT_USAGE
    assert run(["--dry-run", "--stack", "frstack"], fake, repo, token)[0] == glt.EXIT_OK


def test_token_identity_reads_name_and_region_only():
    token = make_admin_token("owner-admin-cli")
    assert glt.token_identity(token) == ("owner-admin-cli", "prod-us-east-0")
    assert glt.token_identity("not-a-glc-token") is None
    assert glt.token_identity("glc_%%%") is None
