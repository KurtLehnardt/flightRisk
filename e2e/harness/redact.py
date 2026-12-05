"""Redaction of text before it leaves the runner (E2E plan section 6, Privacy).

Literal secrets are replaced by value first (the per-run edge token, the dashboard key and the
dummy Claude key). Then bearer tokens, sk- keys and email addresses are masked by pattern.
"""
from __future__ import annotations

REDACTED = "<redacted>"

import re

_BEARER = re.compile(r"(?i)\b(bearer)\s+[A-Za-z0-9._~+/=-]{6,}")
_SK = re.compile(r"\bsk-[A-Za-z0-9_-]{8,}")
_EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+")


def redact(text, secrets=()):
    if not isinstance(text, str):
        return text
    # Longest first so a secret that contains another is replaced whole.
    for secret in sorted({s for s in secrets if s}, key=len, reverse=True):
        text = text.replace(secret, REDACTED)
    text = _BEARER.sub(lambda m: f"{m.group(1)} {REDACTED}", text)
    text = _SK.sub(REDACTED, text)
    text = _EMAIL.sub(REDACTED, text)
    return text


def redact_obj(obj, secrets=()):
    """Redact every string in a JSON-like structure, keys included."""
    if isinstance(obj, str):
        return redact(obj, secrets)
    if isinstance(obj, list):
        return [redact_obj(v, secrets) for v in obj]
    if isinstance(obj, dict):
        return {redact(k, secrets) if isinstance(k, str) else k: redact_obj(v, secrets)
                for k, v in obj.items()}
    return obj
