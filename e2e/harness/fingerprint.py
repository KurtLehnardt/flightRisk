"""Finding fingerprints (E2E plan section 6).

fingerprint = first 12 hex digits of SHA-256 of "platform|kind|journey-or-explore|signature".
The signature depends on the kind; volatile parts (line numbers, lambda indexes, addresses)
are stripped so the same defect keeps the same fingerprint across builds.
"""
from __future__ import annotations

import hashlib
import re

APP_FRAME = re.compile(r"(?:com\.flightrisk|FlightRisk)")
_LINE = re.compile(r"(?::\d+)+(?=\)|\s|$)")           # Foo.kt:123 or Foo.kt:123:4
_LAMBDA = re.compile(r"\$\$?Lambda(?:\$\d+)*|\$\d+|\$lambda-?\d*", re.IGNORECASE)
_ADDR = re.compile(r"0x[0-9a-fA-F]+")
_OFFSET = re.compile(r"\+\s*\d+\b")
_WS = re.compile(r"\s+")


def normalize_frame(frame: str) -> str:
    """Strip line numbers, lambda indexes, addresses and offsets from one stack frame."""
    out = _ADDR.sub("", frame)
    out = _LINE.sub("", out)
    out = _LAMBDA.sub("", out)
    out = _OFFSET.sub("", out)
    return _WS.sub(" ", out).strip()


def app_frames(frames, limit=3):
    kept = [normalize_frame(f) for f in frames if APP_FRAME.search(f)]
    return kept[:limit]


def signature(finding: dict) -> str:
    """Signature part of the fingerprint, by kind."""
    kind = finding.get("kind")
    error = finding.get("error") or {}
    if kind in ("crash", "uncaught_exception", "anr_or_hang"):
        frames = app_frames(error.get("top_frames") or [])
        return "|".join([error.get("exception_class") or "", *frames])
    if kind == "assertion":
        repro = finding.get("repro") or {}
        flow = repro.get("flow") or ""
        selector = finding.get("selector") or error.get("selector") or ""
        if not selector:
            for step in finding.get("steps") or []:
                if step.get("result") == "failed":
                    selector = step.get("target") or ""
        return f"{flow}|{selector}"
    if kind == "timeout_or_stuck":
        return f"{finding.get('screen') or ''}|{finding.get('awaited') or ''}"
    if kind == "error_ui":
        return f"{finding.get('identifier') or ''}|{finding.get('screen') or ''}"
    if kind == "safety":
        return finding.get("oracle") or ""
    return finding.get("signature") or error.get("message") or ""


def fingerprint(platform: str, finding: dict) -> str:
    where = finding.get("journey") or "explore"
    raw = f"{platform}|{finding.get('kind')}|{where}|{signature(finding)}"
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:12]


def title_suffix(fp: str) -> str:
    return f"[e2e:{fp}]"


def body_marker(fp: str) -> str:
    return f"<!-- e2e-fingerprint: {fp} -->"


_TITLE_RE = re.compile(r"\[e2e:([0-9a-f]{12})\]")
_BODY_RE = re.compile(r"<!--\s*e2e-fingerprint:\s*([0-9a-f]{12})\s*-->")


def extract(title: str = "", body: str = ""):
    """Return the fingerprint found in an issue's title suffix or hidden body line, or None."""
    m = _BODY_RE.search(body or "") or _TITLE_RE.search(title or "")
    return m.group(1) if m else None
