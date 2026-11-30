"""The scrubber reference: allowlist, deny list, value patterns, location precision and caps.

Plan section 8.5. The three layers run in this order on a record's fields:

1. Allowlist: a top-level field not listed for the event in ``events.json`` is dropped and counted.
2. Deny list: a key at any depth whose name matches a deny word has its value replaced with
   ``[redacted:<rule>]``. Booleans and nulls are kept (a flag cannot carry a secret).
3. Value patterns: every string at any depth, messages and stack frames included, is rewritten by
   ``VALUE_RULES`` in order. The key-shape patterns are imported from ``flightrisk/obs_redact.py``
   so the phone scrubber is never weaker than the edge one.

Then location precision applies to the fields ``events.json`` marks, and the caps apply: strings to
``field_max_chars`` code points, lists to ``list_max_items``, maps to ``map_max_keys``, nesting to
``max_depth``, and the whole record to ``record_cap_bytes``.

Every pattern uses only syntax that Python ``re`` (ASCII mode), ``java.util.regex`` and ICU
(``NSRegularExpression``) read the same way: explicit ASCII classes, no ``\\b``, ``\\s``, ``\\w`` or
``\\d``, fixed-width lookbehind, numbered groups only.
"""

from __future__ import annotations

import json
import math
import re
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from flightrisk import obs_redact  # noqa: E402

from . import events as events_mod  # noqa: E402
from .constants import CONSTANTS  # noqa: E402

FIELD_MAX = CONSTANTS["field_max_chars"]
INPUT_MAX = CONSTANTS["scrub_input_max_chars"]
LIST_MAX = CONSTANTS["list_max_items"]
MAP_MAX = CONSTANTS["map_max_keys"]
MAX_DEPTH = CONSTANTS["max_depth"]
KEY_MAX = CONSTANTS["key_max_chars"]
RECORD_CAP = CONSTANTS["record_cap_bytes"]

TRUNCATION_MARK = "...[truncated]"

# ---------------------------------------------------------------------------------------------------------
# Layer 2: the deny list
# ---------------------------------------------------------------------------------------------------------

#: (rule, token sequence). Checked in order; the first match names the rule. The plan's list
#: (images, frames, jpeg, png, bitmap, thumbnail, snapshot, crop, photo, face, embedding, vector,
#: reid, api key, token, edge_token, secret, dsn, password, psk, passphrase, keystore, keychain,
#: authorization, cookie, credential) plus jpg and the extra credential words of obs_redact.
DENY_WORDS: list[tuple[str, list[str]]] = [
    ("edge_token", ["edge", "token"]),
    ("api_key", ["api", "key"]),
    ("api_key", ["apikey"]),
    ("private_key", ["private", "key"]),
    ("access_key", ["access", "key"]),
    ("session_key", ["session", "key"]),
    ("reid", ["re", "id"]),
    ("reid", ["reid"]),
    ("image", ["image"]),
    ("frame", ["frame"]),
    ("jpeg", ["jpeg"]),
    ("jpeg", ["jpg"]),
    ("png", ["png"]),
    ("bitmap", ["bitmap"]),
    ("thumbnail", ["thumbnail"]),
    ("snapshot", ["snapshot"]),
    ("crop", ["crop"]),
    ("photo", ["photo"]),
    ("face", ["face"]),
    ("embedding", ["embedding"]),
    ("vector", ["vector"]),
    ("token", ["token"]),
    ("secret", ["secret"]),
    ("dsn", ["dsn"]),
    ("password", ["password"]),
    ("password", ["passwd"]),
    ("password", ["pwd"]),
    ("psk", ["psk"]),
    ("passphrase", ["passphrase"]),
    ("keystore", ["keystore"]),
    ("keychain", ["keychain"]),
    ("authorization", ["authorization"]),
    ("authorization", ["auth"]),
    ("cookie", ["cookie"]),
    ("credential", ["credential"]),
]

#: Splits a key into lowercase tokens: camelCase, acronyms, digits and separators all break.
KEY_TOKEN_PATTERN = "[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+"
_KEY_TOKEN_RE = re.compile(KEY_TOKEN_PATTERN, re.ASCII)


def key_tokens(key: str) -> list[str]:
    return [t.lower() for t in _KEY_TOKEN_RE.findall(key)]


def _token_matches(token: str, word: str) -> bool:
    return token == word or token == word + "s" or token == word + "es"


def deny_rule(key: Any) -> str | None:
    """The deny rule ``key`` matches, or None. The last word of a rule may be plural."""
    if not isinstance(key, str):
        return None
    tokens = key_tokens(key)
    for rule, words in DENY_WORDS:
        n = len(words)
        for i in range(len(tokens) - n + 1):
            window = tokens[i : i + n]
            if all(window[j] == words[j] for j in range(n - 1)) and _token_matches(window[-1], words[-1]):
                return rule
    return None


# ---------------------------------------------------------------------------------------------------------
# Layer 3: value patterns
# ---------------------------------------------------------------------------------------------------------

_NOT_REDACTED = r"(?!\[redacted:)"


def _kv_words() -> str:
    alts = []
    for _rule, words in DENY_WORDS:
        alts.append("[_ -]?".join(words))
    # Longest first, so the alternation prefers the most specific word.
    alts = sorted(set(alts), key=lambda a: (-len(a), a))
    return "(?:" + "|".join(alts) + ")"


_NUM = r"-?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][-+]?[0-9]+)?"
_SEP = r"(?:[ \t\r\n]*[,;][ \t\r\n]*|[ \t\r\n]+)"

#: The obs_redact key shapes, one rule each, in obs_redact's order.
_OBS_KEY_RULES = [
    "anthropic_key",
    "openai_key",
    "github_token",
    "github_pat",
    "aws_key",
    "google_key",
    "slack_token",
    "jwt",
]
assert len(_OBS_KEY_RULES) == len(obs_redact._KEY_PATTERNS), "obs_redact gained a key pattern; name it here"

#: Ordered value rules. ``keep`` is the group whose text stays in front of the marker (0 for
#: none); ``suffix`` follows the marker.
VALUE_RULES: list[dict] = (
    [
        {"rule": "data_uri", "pattern": "(?i)data:[a-z0-9.+-]+/[a-z0-9.+-]+[;,][^ \\t\\r\\n\"']*", "keep": 0, "suffix": ""},
        {"rule": "image_base64", "pattern": "(?:/9j/|iVBORw0KGgo|R0lGOD|UklGR)[A-Za-z0-9+/=]*", "keep": 0, "suffix": ""},
        {"rule": "grafana_token", "pattern": "gl(?:c|sa)_[A-Za-z0-9+/=_-]{8,}", "keep": 0, "suffix": ""},
        {"rule": "sentry_key", "pattern": "(?i)(sentry_(?:key|secret)[ \\t]*=[ \\t]*)[^ \\t\\r\\n,;&\"']+", "keep": 1, "suffix": ""},
    ]
    + [
        {"rule": name, "pattern": pattern, "keep": 0, "suffix": ""}
        for name, pattern in zip(_OBS_KEY_RULES, obs_redact._KEY_PATTERNS)
    ]
    + [
        {"rule": "url_userinfo", "pattern": "(?i)([a-z][a-z0-9+.-]*://)[^/ \\t\\r\\n@?#]+@", "keep": 1, "suffix": "@"},
        {
            "rule": "authorization",
            "pattern": "(?i)(authorization[ \\t]*[:=][ \\t]*)" + _NOT_REDACTED
            + "(?:\"[^\"]*\"|'[^']*'|[^ \\t\\r\\n,;]+(?:[ \\t]+[^ \\t\\r\\n,;]+)?)",
            "keep": 1,
            "suffix": "",
        },
        {
            "rule": "bearer",
            "pattern": "(?i)((?<![A-Za-z0-9_])(?:bearer|basic)[ \\t]+)" + _NOT_REDACTED + "[A-Za-z0-9._~+/=-]{4,}",
            "keep": 1,
            "suffix": "",
        },
        {
            "rule": "key_value",
            "pattern": "(?i)((?<![A-Za-z0-9_-])[\"']?[A-Za-z0-9_-]*?" + _kv_words()
            + "s?[\"']?[ \\t]*[:=][ \\t]*)" + _NOT_REDACTED
            + "(?:\"[^\"]*\"|'[^']*'|[^ \\t\\r\\n,;&})\\]]+)",
            "keep": 1,
            "suffix": "",
        },
        {"rule": "wifi_qr", "pattern": "(?i)WIFI:[^\\r\\n]*", "keep": 0, "suffix": ""},
        {
            "rule": "email",
            "pattern": "(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)*\\.[A-Za-z]{2,}",
            "keep": 0,
            "suffix": "",
        },
        {"rule": "numeric_run", "pattern": "(?<![0-9.])" + _NUM + "(?:" + _SEP + _NUM + "){32,}", "keep": 0, "suffix": ""},
        {"rule": "base64_run", "pattern": "(?<![A-Za-z0-9+/_-])[A-Za-z0-9+/_-]{201,}={0,2}", "keep": 0, "suffix": ""},
    ]
)

_COMPILED = [(r, re.compile(r["pattern"], re.ASCII)) for r in VALUE_RULES]


def marker(rule: str) -> str:
    return "[redacted:%s]" % rule


def cap_text(text: str, limit: int = FIELD_MAX) -> str:
    """``text`` cut to ``limit`` code points, the last of them the truncation mark."""
    if len(text) <= limit:
        return text
    return text[: limit - len(TRUNCATION_MARK)] + TRUNCATION_MARK


def scrub_text(text: str, limit: int | None = FIELD_MAX) -> str:
    """Layer 3 on one string: pre-cut to ``scrub_input_max_chars``, apply the rules, then cap."""
    s = text[:INPUT_MAX]
    for rule, rx in _COMPILED:
        keep, suffix, mark = rule["keep"], rule["suffix"], marker(rule["rule"])
        s = rx.sub(lambda m, k=keep, sf=suffix, mk=mark: (m.group(k) if k else "") + mk + sf, s)
    return cap_text(s, limit) if limit is not None else s


def _is_number(v: Any) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def scrub_value(key: str | None, value: Any, depth: int) -> Any:
    """Layers 2 and 3 and the structural caps on one value found under ``key``."""
    if value is None or isinstance(value, bool):
        return value
    rule = deny_rule(key) if key is not None else None
    if rule is not None:
        return marker(rule)
    if isinstance(value, int):
        return value
    if isinstance(value, float):
        return value if math.isfinite(value) else None
    if isinstance(value, str):
        return scrub_text(value)
    if isinstance(value, (bytes, bytearray)):
        return marker("binary")
    if isinstance(value, (list, tuple)):
        items = list(value)
        if len(items) > LIST_MAX and all(_is_number(v) for v in items):
            return marker("numeric_array")
        if depth > MAX_DEPTH:
            return "[truncated:depth]"
        if len(items) <= LIST_MAX:
            return [scrub_value(None, v, depth + 1) for v in items]
        # A cut list keeps LIST_MAX - 1 items and a marker, so scrubbing it again changes nothing.
        out = [scrub_value(None, v, depth + 1) for v in items[: LIST_MAX - 1]]
        out.append("[truncated:%d]" % (len(items) - (LIST_MAX - 1)))
        return out
    if isinstance(value, dict):
        if depth > MAX_DEPTH:
            return "[truncated:depth]"
        keys = sorted(value.keys(), key=str)
        # A cut map keeps MAP_MAX - 1 keys and the _truncated_keys count, so it is stable too.
        kept = keys if len(keys) <= MAP_MAX else keys[: MAP_MAX - 1]
        out = {}
        for k in kept:
            name = str(k)[:KEY_MAX]
            out[name] = scrub_value(name, value[k], depth + 1)
        if len(keys) > len(kept):
            out["_truncated_keys"] = len(keys) - len(kept)
        return out
    return marker("binary")


# ---------------------------------------------------------------------------------------------------------
# Location precision
# ---------------------------------------------------------------------------------------------------------

PRECISIONS = ("full", "coarse", "none")


def round_half_away(x: float, decimals: int) -> float:
    """Round to ``decimals`` places, ties away from zero, on the binary double ``|x| * 10^d``.

    The integer part is taken with floor and compared, never ``floor(a + 0.5)``, which rounds
    0.49999999999999994 up.
    """
    f = 10.0 ** decimals
    a = abs(x) * f
    r = math.floor(a)
    if a - r >= 0.5:
        r += 1
    return math.copysign(r / f, x) if r != 0 else 0.0


def apply_precision(event: str, fields: dict, precision: str) -> dict:
    """Location fields rounded to the setting's decimals, or removed for ``none``."""
    if precision not in PRECISIONS:
        raise ValueError(precision)
    locs = events_mod.location_fields(event)
    out = {}
    for k, v in fields.items():
        if k not in locs:
            out[k] = v
            continue
        if precision == "none" or not _is_number(v) or not math.isfinite(float(v)):
            continue
        out[k] = round_half_away(float(v), CONSTANTS["location_decimals"][precision])
    return out


# ---------------------------------------------------------------------------------------------------------
# The whole record
# ---------------------------------------------------------------------------------------------------------

EVENT_NAME_RE = re.compile(r"^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)*$", re.ASCII)


def scrub_fields(event: str, fields: dict, precision: str = "full") -> tuple[dict, list[str]]:
    """All three layers and location precision. Returns the fields and the dropped key names."""
    spec = events_mod.EVENTS.get(event)
    allowed = set(spec["fields"]) | set(events_mod.META_FIELDS) if spec else set()
    out: dict = {}
    dropped: list[str] = []
    for k in sorted(fields.keys(), key=str):
        if k not in allowed:
            dropped.append(str(k))
            continue
        out[k] = scrub_value(k, fields[k], 1)
    return apply_precision(event, out, precision), dropped


def canonical_json(obj: Any) -> str:
    """Compact, key-sorted JSON with raw UTF-8 and an unescaped slash: the size the caps measure."""
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False)


def record_bytes(record: dict) -> int:
    return len(canonical_json(record).encode("utf-8"))


def cap_record(record: dict) -> dict:
    """Replace the largest field values with ``[truncated]`` until the record fits the cap.

    The largest is measured as the canonical JSON size of the value; ties go to the smaller key.
    When replacing every field is not enough, ``f`` becomes ``{"_truncated": true}``.
    """
    if record_bytes(record) <= RECORD_CAP:
        return record
    rec = dict(record)
    f = dict(rec["f"])
    f["_truncated"] = True
    rec["f"] = f
    while record_bytes(rec) > RECORD_CAP:
        candidates = [
            (len(canonical_json(v).encode("utf-8")), k)
            for k, v in f.items()
            if k != "_truncated" and v != "[truncated]"
        ]
        if not candidates:
            rec["f"] = {"_truncated": True}
            return rec
        candidates.sort(key=lambda c: (-c[0], c[1]))
        f[candidates[0][1]] = "[truncated]"
        rec["f"] = f
    return rec


def scrub_record(record: dict, precision: str = "full") -> tuple[dict, list[str]]:
    """The full pipeline on one record: name check, fields, precision and the record cap."""
    rec = dict(record)
    ev = rec.get("ev")
    if not isinstance(ev, str) or not EVENT_NAME_RE.match(ev) or len(ev) > KEY_MAX:
        rec["ev"] = "invalid"
    f, dropped = scrub_fields(rec["ev"], rec.get("f") or {}, precision)
    rec["f"] = f
    return cap_record(rec), dropped


# ---------------------------------------------------------------------------------------------------------
# The deny list file
# ---------------------------------------------------------------------------------------------------------


def build_deny_list() -> dict:
    return {
        "schema": "flightrisk-diag-deny/1",
        "doc": (
            "Layer 2 tokenizes a key with key_token_pattern (lowercased), then names the first rule whose "
            "words appear as consecutive tokens; the last word may carry a plural s or es. Booleans and "
            "nulls under a denied key are kept; any other value becomes [redacted:<rule>]. Layer 3 applies "
            "value_rules in order to every string: each match becomes the text of group keep (none when 0), "
            "then [redacted:<rule>], then suffix. Patterns use ASCII semantics."
        ),
        "key_token_pattern": KEY_TOKEN_PATTERN,
        "plural_suffixes": ["s", "es"],
        "words": [{"rule": r, "tokens": w} for r, w in DENY_WORDS],
        "value_rules": VALUE_RULES,
        "markers": {
            "deny": "[redacted:<rule>]",
            "value": "[redacted:<rule>]",
            "binary": "[redacted:binary]",
            "numeric_array": "[redacted:numeric_array]",
            "depth": "[truncated:depth]",
            "list_tail": "[truncated:<n>] as item list_max_items, after the first list_max_items - 1 items; n counts the items cut",
            "map_tail_key": "_truncated_keys: n, beside the first map_max_keys - 1 keys in sorted order",
            "string_tail": TRUNCATION_MARK,
            "record_field": "[truncated]",
        },
    }
