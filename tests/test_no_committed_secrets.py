"""No diagnostics secret is ever committed (plan section 8.6).

The test fails when a tracked file holds a Grafana Cloud token (``glc_``), a Sentry DSN with its
key, or a Firebase config file, and when the gitignore stops covering the files that hold those
values locally. When ``GRAFANA_API_KEY`` is set in the environment, it also fails if any tracked
file contains that value; the value is compared, never printed.

Test values that must look like secrets (in the diagnostics vectors, for instance) stay shorter
than the real formats checked here, so they never trip this test.
"""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent

#: Real Grafana Cloud access-policy tokens are glc_ plus a long base64 JSON blob.
GLC_RE = re.compile(rb"glc_[A-Za-z0-9+/=_-]{32,}")
#: A DSN carries a 32-hex public key (and, in old DSNs, a 32-hex secret) before the @.
DSN_RE = re.compile(rb"[a-z][a-z0-9+.-]*://[0-9a-f]{32}(?::[0-9a-f]{32})?@[A-Za-z0-9.-]+(?::[0-9]+)?/[0-9]+")
FIREBASE_NAMES = {"google-services.json", "GoogleService-Info.plist"}
FIREBASE_JSON_MARKERS = (b'"mobilesdk_app_id"', b'"current_key"')
FIREBASE_PLIST_MARKERS = (b"<key>GOOGLE_APP_ID</key>", b"<key>API_KEY</key>")

#: Files that hold these values locally; each must stay ignored.
SECRET_PATHS = [
    "mobile/secrets.properties",
    "mobile/app/google-services.json",
    "ios/Config/Secrets.local.xcconfig",
    "ios/Config/GoogleService-Info.plist",
]

MAX_SCAN_BYTES = 8 * 1024 * 1024


def _git(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, check=False)


def _tracked() -> list[str]:
    res = _git("ls-files", "-z")
    if res.returncode != 0:
        pytest.skip("not a git checkout")
    return [p for p in res.stdout.decode("utf-8", "surrogateescape").split("\0") if p]


def findings(path: str, data: bytes) -> list[str]:
    """What in ``data`` (the bytes of ``path``) looks like a committed secret."""
    out = []
    name = path.rsplit("/", 1)[-1]
    if name in FIREBASE_NAMES:
        out.append("firebase config file")
    if GLC_RE.search(data):
        out.append("glc_ token")
    if DSN_RE.search(data):
        out.append("sentry dsn with key")
    if path.endswith(".json") and all(m in data for m in FIREBASE_JSON_MARKERS):
        out.append("firebase config content")
    if path.endswith(".plist") and all(m in data for m in FIREBASE_PLIST_MARKERS):
        out.append("firebase config content")
    return out


def test_detectors_catch_real_shapes():
    # Built at run time so this file never holds a match itself.
    token = ("glc_" + "eyJvIjoiMTIzNDU2IiwibiI6ImZsaWdodHJpc2stYXBwcy0yMDI2MTEiLCJrIjoi" + "A" * 20).encode()
    dsn = ("https://" + "0123456789abcdef" * 2 + "@o123.ingest.sentry.io/4567").encode()
    assert findings("a.txt", b"x " + token + b" y") == ["glc_ token"]
    assert findings("a.kt", b'val dsn = "' + dsn + b'"') == ["sentry dsn with key"]
    assert findings("mobile/app/google-services.json", b"{}") == ["firebase config file"]
    assert findings("x/other.json", b'{"mobilesdk_app_id": "1", "current_key": "k"}') == ["firebase config content"]
    plist = b"<plist><dict><key>GOOGLE_APP_ID</key><string>1</string><key>API_KEY</key><string>k</string></dict></plist>"
    assert findings("x/Other.plist", plist) == ["firebase config content"]


def test_detectors_ignore_short_test_values():
    assert findings("v.json", b"glc_TESTONLY0123456789 https://TESTONLYkey0123@o1.ingest.sentry.io/42") == []


def test_no_tracked_file_holds_a_secret():
    bad = []
    for path in _tracked():
        full = ROOT / path
        if not full.is_file() or full.is_symlink():
            if path.rsplit("/", 1)[-1] in FIREBASE_NAMES:
                bad.append((path, ["firebase config file"]))
            continue
        if full.stat().st_size > MAX_SCAN_BYTES:
            continue
        found = findings(path, full.read_bytes())
        if found:
            bad.append((path, found))
    assert not bad, "secrets committed: %s" % bad


def test_secret_files_are_ignored():
    for path in SECRET_PATHS:
        res = _git("check-ignore", "-q", "--no-index", path)
        if res.returncode == 128:
            pytest.skip("not a git checkout")
        assert res.returncode == 0, "%s is not gitignored" % path


def test_grafana_admin_token_is_in_no_tracked_file():
    value = os.environ.get("GRAFANA_API_KEY", "")
    if len(value) < 16:
        pytest.skip("GRAFANA_API_KEY is not set")
    needle = value.encode()
    hits = []
    for path in _tracked():
        full = ROOT / path
        if full.is_file() and not full.is_symlink() and full.stat().st_size <= MAX_SCAN_BYTES and needle in full.read_bytes():
            hits.append(path)
    # Only the paths are reported; the value itself never appears in the output.
    assert not hits, "the GRAFANA_API_KEY value is in: %s" % hits
