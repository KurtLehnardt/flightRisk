#!/usr/bin/env python3
"""Create the write-only Grafana Cloud Loki token that the FlightRisk apps use.

The owner's Grafana Cloud admin token is read from the ``GRAFANA_API_KEY``
environment variable only. This script never prints, logs or writes that
token, never passes it on a command line, and never reads shell start-up
files. It also never prints the new logs token; that value goes only into
the two gitignored secrets files.

    python scripts/grafana_logs_token.py --dry-run
    python scripts/grafana_logs_token.py --dry-run --stack mystack
    python scripts/grafana_logs_token.py --apply --stack mystack

``--dry-run`` makes read-only calls (a guard refuses anything but GET): it
lists the stacks the admin token can see, prints each stack's slug, region,
``hlInstanceId`` and ``hlInstanceUrl``, checks that the admin token can read
access policies, reports the admin token's own scopes when it can find them,
and reports whether the two target files are gitignored.

``--apply`` changes the owner's Grafana account. It creates (or reuses) the
access policy ``flightrisk-app-logs-write`` with the single scope
``logs:write`` on the chosen stack, then a token ``flightrisk-apps-<yyyymm>``
that expires after one year. It writes the Loki URL, the Loki user and the
new token to ``mobile/secrets.properties`` and
``ios/Config/Secrets.local.xcconfig`` with mode 600, and only after
``git check-ignore`` confirms that both files are ignored. Nothing is
created in Grafana when that check fails.

On HTTP 401 or 403 the script stops and names the scope to add to the admin
token's access policy: ``stacks:read`` for the stack list, and
``accesspolicies:read`` plus ``accesspolicies:write`` for the policy and the
token.

Exit codes: 0 done (dry run: ready for --apply), 1 API or network error,
2 usage or configuration error, 3 missing scope, 4 the target files are not
gitignored, 5 an existing policy of the same name does not match.
"""

from __future__ import annotations

import argparse
import base64
import binascii
import datetime as dt
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, TextIO

ROOT = Path(__file__).resolve().parent.parent
ENV_VAR = "GRAFANA_API_KEY"
STACKS_URL = "https://grafana.com/api/instances"
API_BASE = "https://www.grafana.com"
ALLOWED_HOSTS = frozenset({"grafana.com", "www.grafana.com"})
POLICY_NAME = "flightrisk-app-logs-write"
POLICY_DISPLAY_NAME = "FlightRisk app logs (write only)"
LOGS_SCOPES = ("logs:write",)
TOKEN_PREFIX = "flightrisk-apps-"
TOKEN_LIFETIME = dt.timedelta(days=365)
TIMEOUT_S = 20
MAX_PAGES = 20

ANDROID_SECRETS = Path("mobile/secrets.properties")
IOS_SECRETS = Path("ios/Config/Secrets.local.xcconfig")
ANDROID_KEYS = ("flightrisk.lokiUrl", "flightrisk.lokiUser", "flightrisk.lokiToken")
IOS_KEYS = ("FLIGHTRISK_LOKI_URL", "FLIGHTRISK_LOKI_USER", "FLIGHTRISK_LOKI_TOKEN")

STACKS_SCOPE = "stacks:read"
POLICIES_READ_SCOPE = "accesspolicies:read"
POLICIES_WRITE_SCOPE = "accesspolicies:write"
REQUIRED_ADMIN_SCOPES = (STACKS_SCOPE, POLICIES_READ_SCOPE, POLICIES_WRITE_SCOPE)

EXIT_OK, EXIT_API, EXIT_USAGE, EXIT_SCOPE, EXIT_NOT_IGNORED, EXIT_POLICY_MISMATCH = 0, 1, 2, 3, 4, 5

_GLC_RE = re.compile(r"glc_[A-Za-z0-9+/=_-]+")


class ApiError(Exception):
    """A Grafana Cloud API call failed. The message never holds a token."""

    def __init__(self, step: str, status: int, detail: str) -> None:
        super().__init__(f"{step}: HTTP {status} {detail}".strip())
        self.step = step
        self.status = status
        self.detail = detail


class ScopeError(ApiError):
    """The admin token was refused (HTTP 401 or 403) for one step."""

    def __init__(self, step: str, status: int, detail: str, scopes: tuple[str, ...]) -> None:
        super().__init__(step, status, detail)
        self.scopes = scopes


class ReadOnlyViolation(RuntimeError):
    """A write call was attempted while the client was in read-only mode."""


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Refuses redirects, so the Authorization header never follows one."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: D102, ANN001
        return None


Opener = Callable[[urllib.request.Request, float], "tuple[int, bytes]"]


def _default_opener(req: urllib.request.Request, timeout: float) -> tuple[int, bytes]:
    opener = urllib.request.build_opener(_NoRedirect())
    try:
        with opener.open(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read() if exc.fp else b""


class Redactor:
    """Replaces every known secret value, and any glc_ token, in a string."""

    def __init__(self) -> None:
        self._secrets: list[str] = []

    def add(self, value: str) -> None:
        if value and value not in self._secrets:
            self._secrets.append(value)

    def __call__(self, text: str) -> str:
        for secret in self._secrets:
            text = text.replace(secret, "[redacted]")
        return _GLC_RE.sub("glc_[redacted]", text)


@dataclass
class Http:
    """Minimal Grafana Cloud API client. The token lives only in a header."""

    token: str
    read_only: bool
    redact: Redactor
    opener: Opener = _default_opener
    calls: list[tuple[str, str]] = field(default_factory=list)

    def request(self, method: str, url: str, step: str, scopes: tuple[str, ...],
                body: dict[str, Any] | None = None) -> Any:
        if self.read_only and method != "GET":
            raise ReadOnlyViolation(f"{method} refused in dry-run mode ({step})")
        host = urllib.parse.urlsplit(url).hostname or ""
        if urllib.parse.urlsplit(url).scheme != "https" or host not in ALLOWED_HOSTS:
            raise ApiError(step, 0, f"refused non-Grafana URL host {host!r}")
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        req.add_header("Accept", "application/json")
        req.add_header("User-Agent", "flightrisk-grafana-logs-token/1")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        self.calls.append((method, url))
        try:
            status, raw = self.opener(req, TIMEOUT_S)
        except (urllib.error.URLError, OSError) as exc:
            raise ApiError(step, 0, self.redact(f"network error: {exc}")) from None
        if status in (401, 403):
            raise ScopeError(step, status, self._detail(raw), scopes)
        if not 200 <= status < 300:
            raise ApiError(step, status, self._detail(raw))
        try:
            return json.loads(raw.decode() or "null")
        except (UnicodeDecodeError, json.JSONDecodeError):
            raise ApiError(step, status, "response was not JSON") from None

    def _detail(self, raw: bytes) -> str:
        text = raw.decode(errors="replace")
        try:
            parsed = json.loads(text)
            if isinstance(parsed, dict):
                text = str(parsed.get("message") or parsed.get("error") or parsed)
        except json.JSONDecodeError:
            pass
        text = " ".join(text.split())
        return self.redact(text)[:200]


def _items(payload: Any) -> list[dict[str, Any]]:
    if isinstance(payload, list):
        return [x for x in payload if isinstance(x, dict)]
    if isinstance(payload, dict) and isinstance(payload.get("items"), list):
        return [x for x in payload["items"] if isinstance(x, dict)]
    return []


def _list_all(http: Http, url: str, step: str, scopes: tuple[str, ...]) -> list[dict[str, Any]]:
    """GETs a paged list, following metadata.pagination.nextPage on Grafana hosts only."""
    out: list[dict[str, Any]] = []
    for _ in range(MAX_PAGES):
        payload = http.request("GET", url, step, scopes)
        out.extend(_items(payload))
        meta = payload.get("metadata") if isinstance(payload, dict) else None
        pagination = meta.get("pagination") if isinstance(meta, dict) else None
        nxt = pagination.get("nextPage") if isinstance(pagination, dict) else None
        if not isinstance(nxt, str) or not nxt:
            break
        url = nxt if nxt.startswith("https://") else API_BASE + "/" + nxt.lstrip("/")
    return out


def _v1_url(path: str, region: str, **params: str) -> str:
    query = urllib.parse.urlencode({"region": region, **params})
    return f"{API_BASE}/api/v1/{path}?{query}"


def token_identity(token: str) -> tuple[str, str] | None:
    """Returns (token name, region) from a glc_ token, or None.

    A glc_ token is base64 of a small JSON object. Only its name ("n") and
    region ("m.r") are read; the secret part is never returned.
    """
    if not token.startswith("glc_"):
        return None
    raw = token[4:]
    raw += "=" * (-len(raw) % 4)
    for decode in (base64.b64decode, base64.urlsafe_b64decode):
        try:
            obj = json.loads(decode(raw).decode())
        except (binascii.Error, ValueError, UnicodeDecodeError):
            continue
        if isinstance(obj, dict) and isinstance(obj.get("n"), str):
            meta = obj.get("m") if isinstance(obj.get("m"), dict) else {}
            region = meta.get("r") if isinstance(meta.get("r"), str) else ""
            return obj["n"], region
    return None


def _has_scope(held: set[str], scope: str) -> bool:
    return scope in held or f"{scope.split(':', 1)[0]}:*" in held


@dataclass
class AdminScopes:
    policy_name: str
    region: str
    held: set[str]

    def missing(self) -> list[str]:
        return [s for s in REQUIRED_ADMIN_SCOPES if not _has_scope(self.held, s)]


def find_admin_scopes(http: Http, fallback_region: str) -> AdminScopes | None:
    """Best-effort read of the admin token's own policy scopes (read-only)."""
    ident = token_identity(http.token)
    if ident is None:
        return None
    name, region = ident
    region = region or fallback_region
    try:
        policies = _list_all(http, _v1_url("accesspolicies", region, pageSize="500"),
                             "read the admin token's policy", (POLICIES_READ_SCOPE,))
        tokens = _list_all(http, _v1_url("tokens", region, pageSize="500"),
                           "read the admin token's policy", (POLICIES_READ_SCOPE,))
    except ApiError:
        return None
    by_id = {str(p.get("id")): p for p in policies}
    for tok in tokens:
        policy = by_id.get(str(tok.get("accessPolicyId")))
        if policy is None:
            continue
        if tok.get("name") == name or f"{policy.get('name')}-{tok.get('name')}" == name:
            held = {s for s in policy.get("scopes") or [] if isinstance(s, str)}
            return AdminScopes(str(policy.get("name")), region, held)
    return None


def git_check_ignore(root: Path, rel: Path) -> bool:
    """True when git ignores the path. The child process never sees the admin token."""
    env = {k: v for k, v in os.environ.items() if k != ENV_VAR}
    result = subprocess.run(["git", "-C", str(root), "check-ignore", "-q", "--", str(rel)],
                            env=env, capture_output=True, check=False)
    return result.returncode == 0


def _properties_value(value: str) -> str:
    return value.replace("\\", "\\\\")


def _xcconfig_value(value: str) -> str:
    # "//" starts a comment in an xcconfig file, so URLs are split with an empty $().
    return value.replace("//", "/$()/")


def update_secrets_file(path: Path, pairs: list[tuple[str, str]], render: Callable[[str], str],
                        sep: str) -> None:
    """Sets the keys in a key=value file, keeps other lines, writes with mode 600."""
    lines = path.read_text().splitlines() if path.exists() else []
    pending = dict(pairs)
    out: list[str] = []
    for line in lines:
        match = re.match(r"\s*([A-Za-z0-9_.\-]+)\s*=", line)
        key = match.group(1) if match else None
        if key in pending:
            out.append(f"{key}{sep}{render(pending.pop(key))}")
        else:
            out.append(line)
    for key, value in pairs:
        if key in pending:
            out.append(f"{key}{sep}{render(value)}")
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write("\n".join(out) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    finally:
        if tmp.exists():
            tmp.unlink()
    os.chmod(path, 0o600)


def _stack_line(s: dict[str, Any]) -> str:
    return (f"slug={s.get('slug')}  region={s.get('regionSlug')}  id={s.get('id')}  "
            f"status={s.get('status')}  hlInstanceId={s.get('hlInstanceId')}  "
            f"hlInstanceUrl={s.get('hlInstanceUrl')}")


def _scope_report(exc: ScopeError, out: Callable[[str], None]) -> int:
    reason = "refused the admin token" if exc.status == 403 else \
        "rejected the admin token (it may be invalid or expired, or lack a scope)"
    out(f"Grafana Cloud {reason} at step '{exc.step}' (HTTP {exc.status}).")
    if exc.detail:
        out(f"  Server said: {exc.detail}")
    out(f"Add to the admin token's access policy: {', '.join(exc.scopes)}")
    out(f"This script needs all of: {', '.join(REQUIRED_ADMIN_SCOPES)}")
    return EXIT_SCOPE


def _pick_stack(stacks: list[dict[str, Any]], slug: str | None,
                out: Callable[[str], None]) -> dict[str, Any] | None:
    if slug:
        match = [s for s in stacks if s.get("slug") == slug]
        if not match:
            out(f"No stack with slug '{slug}'.")
            return None
        return match[0]
    if len(stacks) == 1:
        return stacks[0]
    out("Several stacks are visible; pass --stack <slug>." if stacks else "No stacks are visible.")
    return None


def _policy_matches(policy: dict[str, Any], stack_id: str) -> bool:
    scopes = sorted(s for s in policy.get("scopes") or [] if isinstance(s, str))
    realms = policy.get("realms") or []
    return scopes == sorted(LOGS_SCOPES) and len(realms) == 1 and \
        realms[0].get("type") == "stack" and str(realms[0].get("identifier")) == stack_id


def run(argv: list[str] | None = None, *, env: dict[str, str] | None = None,
        opener: Opener = _default_opener, now: dt.datetime | None = None, root: Path = ROOT,
        stdout: TextIO | None = None, stderr: TextIO | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--dry-run", action="store_true", help="read-only report")
    mode.add_argument("--apply", action="store_true", help="create the policy, token and files")
    parser.add_argument("--stack", help="stack slug; needed when several stacks are visible")
    parser.add_argument("--token-name", help=f"token name (default {TOKEN_PREFIX}<yyyymm>)")
    args = parser.parse_args(argv)

    env = os.environ if env is None else env
    stdout = stdout or sys.stdout
    stderr = stderr or sys.stderr
    redact = Redactor()

    def out(msg: str) -> None:
        print(redact(msg), file=stdout, flush=True)

    def err(msg: str) -> None:
        print(redact(msg), file=stderr, flush=True)

    token = (env.get(ENV_VAR) or "").strip()
    if not token:
        err(f"{ENV_VAR} is not set in the environment. Run this from the owner's shell.")
        return EXIT_USAGE
    redact.add(token)
    if not token.startswith("glc_"):
        err(f"Warning: {ENV_VAR} does not look like a Grafana Cloud access policy token (glc_).")
    now = (now or dt.datetime.now(dt.timezone.utc)).astimezone(dt.timezone.utc)
    token_name = args.token_name or f"{TOKEN_PREFIX}{now:%Y%m}"
    if not re.fullmatch(r"[a-z0-9_-]{1,255}", token_name):
        err("--token-name may hold only a-z, 0-9, '-' and '_'.")
        return EXIT_USAGE
    http = Http(token=token, read_only=not args.apply, redact=redact, opener=opener)

    try:
        return _run(args, http, now, token_name, root, out, err, redact)
    except ScopeError as exc:
        return _scope_report(exc, err)
    except ApiError as exc:
        err(f"Grafana Cloud API error at step '{exc.step}' (HTTP {exc.status}): {exc.detail}")
        return EXIT_API


def _run(args: argparse.Namespace, http: Http, now: dt.datetime, token_name: str, root: Path,
         out: Callable[[str], None], err: Callable[[str], None], redact: Redactor) -> int:
    out("Mode: " + ("APPLY (changes the Grafana account)" if args.apply
                    else "dry run (read-only; nothing is changed)"))
    stacks = _items(http.request("GET", STACKS_URL, "list stacks", (STACKS_SCOPE,)))
    out(f"Stacks visible to {ENV_VAR}: {len(stacks)}")
    for s in stacks:
        out("  " + _stack_line(s))
    stack = _pick_stack(stacks, args.stack, err)
    if stack is None:
        return EXIT_USAGE
    stack_id, region = str(stack.get("id")), str(stack.get("regionSlug") or "")
    loki_url = str(stack.get("hlInstanceUrl") or "").rstrip("/")
    loki_user = str(stack.get("hlInstanceId") or "")
    if not (region and loki_url and loki_user and stack_id):
        err("The chosen stack has no region or no Loki instance (hlInstanceId, hlInstanceUrl).")
        return EXIT_USAGE
    out(f"Chosen stack: {stack.get('slug')} (region {region}); Loki push URL "
        f"{loki_url}/loki/api/v1/push, user {loki_user}")

    policies = _list_all(http, _v1_url("accesspolicies", region, name=POLICY_NAME, pageSize="500"),
                         "read access policies", (POLICIES_READ_SCOPE, POLICIES_WRITE_SCOPE))
    existing = next((p for p in policies if p.get("name") == POLICY_NAME), None)
    if existing is None:
        out(f"Access policy {POLICY_NAME}: not found; --apply creates it "
            f"(scopes {', '.join(LOGS_SCOPES)}, realm stack {stack_id}).")
    elif _policy_matches(existing, stack_id):
        out(f"Access policy {POLICY_NAME}: exists (id {existing.get('id')}) and matches; --apply reuses it.")
    else:
        err(f"Access policy {POLICY_NAME} exists (id {existing.get('id')}) but its scopes or realm differ "
            f"from {list(LOGS_SCOPES)} on stack {stack_id}. Fix or delete it in the Grafana Cloud portal.")
        return EXIT_POLICY_MISMATCH

    ignored = {rel: git_check_ignore(root, rel) for rel in (ANDROID_SECRETS, IOS_SECRETS)}
    for rel, ok in ignored.items():
        out(f"Target file {rel}: {'gitignored' if ok else 'NOT gitignored'}")
    files_ok = all(ignored.values())

    if not args.apply:
        admin = find_admin_scopes(http, region)
        missing: list[str] = []
        if admin is None:
            out(f"Admin token scopes: {STACKS_SCOPE} and {POLICIES_READ_SCOPE} confirmed; "
                f"{POLICIES_WRITE_SCOPE} cannot be confirmed read-only (its policy was not found).")
        else:
            missing = admin.missing()
            flags = ", ".join(f"{s} {'yes' if _has_scope(admin.held, s) else 'NO'}"
                              for s in REQUIRED_ADMIN_SCOPES)
            out(f"Admin token policy: {admin.policy_name} (region {admin.region}); {flags}")
            if missing:
                out(f"Add to that policy: {', '.join(missing)}")
        expires = now + TOKEN_LIFETIME
        out(f"--apply would create token {token_name} expiring {expires:%Y-%m-%dT%H:%M:%SZ} and write "
            f"{ANDROID_SECRETS} and {IOS_SECRETS} with mode 600.")
        blockers = ([f"missing scopes {', '.join(missing)}"] if missing else []) + \
            ([] if files_ok else ["target files not gitignored (the .gitignore entries come from task L1)"])
        out("Ready for --apply: " + ("yes" if not blockers else "no (" + "; ".join(blockers) + ")"))
        return EXIT_SCOPE if missing else (EXIT_OK if files_ok else EXIT_NOT_IGNORED)

    if not files_ok:
        err("Refusing --apply: both target files must be gitignored first. Nothing was created.")
        return EXIT_NOT_IGNORED

    if existing is None:
        created = http.request("POST", _v1_url("accesspolicies", region), "create access policy",
                               (POLICIES_WRITE_SCOPE,), body={
                                   "name": POLICY_NAME,
                                   "displayName": POLICY_DISPLAY_NAME,
                                   "scopes": list(LOGS_SCOPES),
                                   "realms": [{"type": "stack", "identifier": stack_id,
                                               "labelPolicies": []}],
                               })
        policy_id = str((created or {}).get("id") or "")
        if not policy_id:
            err("Grafana did not return an id for the new access policy.")
            return EXIT_API
        out(f"Created access policy {POLICY_NAME} (id {policy_id}).")
    else:
        policy_id = str(existing.get("id"))

    expires = now + TOKEN_LIFETIME
    try:
        made = http.request("POST", _v1_url("tokens", region), "create token", (POLICIES_WRITE_SCOPE,),
                            body={"accessPolicyId": policy_id, "name": token_name,
                                  "displayName": f"FlightRisk apps {now:%Y-%m}",
                                  "expiresAt": f"{expires:%Y-%m-%dT%H:%M:%SZ}"})
    except ApiError as exc:
        if exc.status == 409:
            err(f"Token {token_name} already exists and its value cannot be read back. "
                "Delete it in the Grafana Cloud portal or pass --token-name.")
            return EXIT_API
        raise
    new_token = str((made or {}).get("token") or "")
    if not new_token:
        err("Grafana did not return the new token value.")
        return EXIT_API
    redact.add(new_token)

    update_secrets_file(root / ANDROID_SECRETS, list(zip(ANDROID_KEYS, (loki_url, loki_user, new_token))),
                        _properties_value, "=")
    update_secrets_file(root / IOS_SECRETS, list(zip(IOS_KEYS, (loki_url, loki_user, new_token))),
                        _xcconfig_value, " = ")
    out(f"Created token {token_name} (expires {expires:%Y-%m-%d}).")
    out(f"Wrote Loki URL, user and token to {ANDROID_SECRETS} and {IOS_SECRETS} (mode 600).")
    return EXIT_OK


def main() -> int:
    return run()


if __name__ == "__main__":
    sys.exit(main())
