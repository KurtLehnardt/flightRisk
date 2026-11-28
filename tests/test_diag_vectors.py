"""The diagnostics vectors in tests/fixtures/diag/ and the Python reference that produces them.

The Kotlin and Swift diagnostics pipelines are tested against these files, so these tests guard
the vectors themselves: they regenerate identically, they cover the plan's deny list and region
rules, the reference scrubber never leaks a planted secret, image bytes or an embedding, and
scrubbing twice changes nothing (the pipeline scrubs before the local ring and again in each sink).
"""

from __future__ import annotations

import base64
import difflib
import json
import random
import re
import secrets
import struct
import sys
import zoneinfo
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "tests" / "fixtures" / "diag"
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT))

import make_diag_vectors  # noqa: E402
from diag_reference import consent, region, scrub  # noqa: E402
from diag_reference import events as events_mod  # noqa: E402
from flightrisk import obs_redact  # noqa: E402


def _load(name: str) -> dict:
    return json.loads((FIXTURES / name).read_text(encoding="utf-8"))


#: The deny list of plan section 8.5, word for word. Changing it is a privacy decision.
PLAN_DENY_WORDS = [
    "images", "frames", "jpeg", "png", "bitmap", "thumbnail", "snapshot", "crop", "photo", "face",
    "embedding", "vector", "reid", "api key", "token", "edge_token", "secret", "dsn", "password", "psk",
    "passphrase", "keystore", "keychain", "authorization", "cookie", "credential",
]

PORTABILITY_BANNED = [r"\b", r"\s", r"\w", r"\d", r"\S", r"\W", r"\D", "(?P", "(?<name>", r"\Z", r"\z"]


# ---------------------------------------------------------------------------------------------------------
# Regeneration and shape
# ---------------------------------------------------------------------------------------------------------


def test_vectors_regenerate_identically():
    assert make_diag_vectors.main(["--check"]) == 0


def test_every_output_file_is_committed_and_nothing_else():
    built = set(make_diag_vectors.outputs())
    on_disk = {p.name for p in FIXTURES.glob("*.json")}
    assert built == on_disk


def test_events_are_well_formed():
    doc = _load("events.json")
    name_re = re.compile(doc["event_name_pattern"])
    types = {"string", "int", "number", "bool", "string[]"}
    for name, spec in doc["events"].items():
        assert name_re.match(name), name
        assert spec["level"] in ("d", "i", "e"), name
        locs = [f["location"] for f in spec["fields"].values() if "location" in f]
        assert sorted(locs) in ([], ["lat", "lon"]), name
        for field, fs in spec["fields"].items():
            assert fs["type"] in types, (name, field)
            assert re.match(r"^[a-z][a-z0-9_]*$", field), (name, field)
            assert "location" not in fs or fs["type"] == "number", (name, field)


def test_no_allowed_field_name_hits_the_deny_list():
    """An allowed field whose name were denied would always be redacted: a schema bug."""
    for name, spec in events_mod.EVENTS.items():
        for field in spec["fields"]:
            assert scrub.deny_rule(field) is None, (name, field)


def test_plan_instrumentation_points_exist():
    names = set(_load("events.json")["events"])
    for required in ["ui.action", "fn.enter", "fn.exit", "machine.transition", "drone.tx", "drone.rx",
                     "timer.start", "timer.fire", "timer.cancel", "retry", "net.change", "error",
                     "alert", "mission.land_all", "link.lost", "link.restored", "diag.upload",
                     "diag.dropped", "refusal", "failsafe", "preflight.result", "mission.state"]:
        assert required in names, required


def test_alerts_carry_score_and_place_only():
    assert set(events_mod.EVENTS["alert"]["fields"]) == {"score", "lat", "lon"}


def test_constants_match_the_plan():
    c = _load("constants.json")
    assert c["record_cap_bytes"] == 4096
    assert c["rate"]["d"] == {"per_s": 100, "burst": 500}
    assert c["rate"]["i"]["per_s"] == 20 and c["rate"]["e"]["per_s"] == 10
    assert c["local_ring_bytes"] == 8 * 1024 * 1024 and c["upload_queue_bytes"] == 4 * 1024 * 1024
    assert c["daily_upload_cap_bytes"] == 10 * 1024 * 1024
    assert (c["batch_max_records"], c["batch_max_bytes"], c["batch_max_age_ms"]) == (200, 256 * 1024, 30_000)
    assert c["sink_min_interval_ms"] == 10_000
    assert (c["backoff_base_ms"], c["backoff_max_ms"]) == (5_000, 15 * 60 * 1000)
    assert c["stack_max_frames"] == 30 and c["correlation_id_hex_chars"] == 16
    assert c["location_decimals"] == {"full": 6, "coarse": 2}
    assert c["detailed_revert_ms"] == 24 * 3600 * 1000


# ---------------------------------------------------------------------------------------------------------
# Deny list and value rules
# ---------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("word", PLAN_DENY_WORDS)
def test_plan_deny_word_is_denied_in_every_spelling(word):
    parts = re.split(r"[ _]", word)
    camel = parts[0] + "".join(p.capitalize() for p in parts[1:])
    for key in {word.replace(" ", "_"), camel, word.upper().replace(" ", "_"), "target_" + word.replace(" ", "_"),
                "my" + camel[0].upper() + camel[1:], word.replace(" ", "-")}:
        assert scrub.deny_rule(key) is not None, key


def test_value_rules_are_portable():
    for rule in _load("deny_list.json")["value_rules"]:
        for banned in PORTABILITY_BANNED:
            assert banned not in rule["pattern"], (rule["rule"], banned)
        re.compile(rule["pattern"], re.ASCII)


def test_obs_redact_key_patterns_are_reused_verbatim():
    patterns = [r["pattern"] for r in _load("deny_list.json")["value_rules"]]
    for p in obs_redact._KEY_PATTERNS:
        assert p in patterns


def test_text_cases_hold():
    for case in _load("scrub_cases.json")["text_cases"]:
        assert scrub.scrub_text(case["input"]) == case["expect"], case["name"]
        for bad in case["must_not_contain"]:
            assert bad not in case["expect"], case["name"]
        assert len(case["expect"]) <= 500


def _removed_spans(original: str, redacted: str) -> list[str]:
    sm = difflib.SequenceMatcher(a=original, b=redacted, autojunk=False)
    return [original[i1:i2] for tag, i1, i2, _j1, _j2 in sm.get_opcodes() if tag in ("replace", "delete") and i2 - i1 >= 6]


def test_scrubber_removes_whatever_obs_redact_removes():
    for case in _load("scrub_cases.json")["text_cases"]:
        text = case["input"]
        for span in _removed_spans(text, obs_redact.redact_text(text, limit=None)):
            core = span.strip(" \"'")
            if len(core) >= 6 and core in text[: 500 - 14]:
                assert case["expect"].count(core) < text.count(core), (case["name"], core)


def test_scrubbing_twice_changes_nothing():
    doc = _load("scrub_cases.json")
    for case in doc["text_cases"]:
        assert scrub.scrub_text(case["expect"]) == case["expect"], case["name"]
    for case in doc["field_cases"]:
        fields = case["expect"]["fields"]
        again, dropped = scrub.scrub_fields(case["event"], fields, case["precision"])
        assert again == fields and dropped == [], case["name"]


def test_record_cases_fit_the_cap():
    for case in _load("scrub_cases.json")["record_cases"]:
        assert case["expect"]["bytes"] <= 4096
        assert scrub.record_bytes(case["expect"]["record"]) == case["expect"]["bytes"]


# ---------------------------------------------------------------------------------------------------------
# Leak tests on the reference (L3 and L4 repeat them on Kotlin and Swift)
# ---------------------------------------------------------------------------------------------------------


def _key_variants() -> list[str]:
    out = set()
    for _rule, words in scrub.DENY_WORDS:
        snake = "_".join(words)
        camel = words[0] + "".join(w.capitalize() for w in words[1:])
        out |= {snake, camel, snake.upper(), "target_" + snake, "my" + camel[0].upper() + camel[1:], snake + "s",
                "-".join(words)}
    return sorted(out)


def _plant(secret: str) -> list[tuple[str, dict]]:
    """Records carrying ``secret`` under every deny key, nested, and in messages and stacks."""
    records = []
    for key in _key_variants():
        nested = {key: secret, "inner": {key: [secret, {key: secret}]}, "list": [{key: secret}]}
        records.append(("error", {"type": "X", "where": nested, "stack": [{key: secret}], "msg": "%s=%s" % (key, secret)}))
        records.append(("error", {"type": "X", "msg": '{"%s": "%s"}' % (key, secret)}))
        records.append(("error", {"type": "X", "msg": "%s: %s" % (key, secret)}))
        records.append(("error", {"type": "IllegalStateException",
                                  "msg": "failed with %s=%s" % (key, secret),
                                  "stack": ["java.lang.IllegalStateException: %s='%s'" % (key, secret),
                                            "\tat com.flightrisk.mission.X.y(X.kt:1)"]}))
    records.append(("error", {"type": "X", "msg": "Authorization: Bearer " + secret}))
    records.append(("error", {"type": "X", "msg": "Basic " + secret}))
    records.append(("error", {"type": "X", "msg": "https://user:%s@host/path" % secret}))
    records.append(("error", {"type": "X", "msg": "sentry_key=" + secret}))
    records.append(("error", {"type": "X", "msg": "WIFI:T:WPA;S:net;P:%s;;" % secret}))
    records.append(("error", {"type": "X", "msg": "mail %s@example.org" % secret}))
    return records


def _serialized(event: str, fields: dict) -> str:
    rec = {"v": 1, "ts": 0, "lvl": "e", "ev": event, "cid": None, "seq": 1, "sess": "0" * 16, "app": "t", "plat": "android", "f": fields}
    out, _ = scrub.scrub_record(rec, "full")
    return scrub.canonical_json(out)


@pytest.mark.parametrize("seed", [1, 2, 3])
def test_planted_secrets_never_leak(seed):
    rng = random.Random(seed)
    secret = "".join(rng.choice("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789") for _ in range(24))
    for event, fields in _plant(secret):
        text = _serialized(event, fields)
        assert secret not in text, (fields, text[:300])
        assert secret[:12] not in text


def _target_image_bytes() -> list[bytes]:
    """The E2E target fixture when it exists, and always a synthetic JPEG."""
    found = [p.read_bytes() for p in sorted((ROOT / "e2e" / "fixtures").glob("**/*")) if p.suffix.lower() in (".jpg", ".jpeg", ".png")]
    synthetic = b"\xff\xd8\xff\xe0\x00\x10JFIF\x00" + secrets.token_bytes(3000) + b"\xff\xd9"
    return found[:2] + [synthetic]


def _windows(text: str, n: int) -> set[str]:
    return {text[i : i + n] for i in range(0, max(0, len(text) - n + 1), max(1, n // 2))}


def test_image_bytes_never_leak():
    for raw in _target_image_bytes():
        b64 = base64.b64encode(raw).decode()
        url_b64 = base64.urlsafe_b64encode(raw).decode()
        for fields in [
            {"type": "X", "msg": b64},
            {"type": "X", "msg": "data:image/jpeg;base64," + b64},
            {"type": "X", "msg": "payload " + url_b64[600:2000]},
            {"type": "X", "msg": raw.hex()[:3000]},
            {"type": "X", "where": {"blob": b64[100:900]}},
            {"type": "X", "stack": [b64[:400], b64[400:800]]},
            {"type": "X", "msg": raw},
            {"type": "X", "stack": list(raw[:200])},
        ]:
            text = _serialized("error", fields)
            for w in _windows(b64, 16) | _windows(url_b64, 16) | _windows(raw.hex()[:3000], 16):
                assert w not in text


def test_embedding_never_leaks():
    rng = random.Random(7)
    emb = [rng.uniform(-1, 1) for _ in range(512)]
    as_text = [repr(v) for v in emb]
    packed = base64.b64encode(struct.pack("<512f", *emb)).decode()
    for fields in [
        {"type": "X", "stack": emb},
        {"type": "X", "msg": json.dumps(emb)},
        {"type": "X", "msg": "emb=" + ", ".join("%.6f" % v for v in emb)},
        {"type": "X", "msg": " ".join(as_text[:100])},
        {"type": "X", "msg": packed},
        {"type": "X", "where": {"vals": emb[:200]}},
    ]:
        text = _serialized("error", fields)
        for i in range(len(emb) - 1):
            assert "%s, %s" % (as_text[i], as_text[i + 1]) not in text
            assert "%.6f, %.6f" % (emb[i], emb[i + 1]) not in text
            assert "%s %s" % (as_text[i], as_text[i + 1]) not in text
        for w in _windows(packed, 16):
            assert w not in text


# ---------------------------------------------------------------------------------------------------------
# Region
# ---------------------------------------------------------------------------------------------------------


def test_region_country_sets():
    doc = _load("regions.json")["countries"]
    assert len(doc["eu"]) == 27
    assert {"IS", "LI", "NO"} <= set(doc["eea"])
    assert doc["uk"] == ["GB"]


def test_region_cases_follow_the_rule():
    """Re-derive every verdict from the classes, independently of the reference."""
    for case in _load("region_cases.json")["cases"]:
        classes = case["classes"]
        available = [c for c in classes.values() if c != "absent"]
        if "in" in available:
            want = "consent_required"
        elif len(available) >= 2 and set(available) == {"out"}:
            want = "default_on"
        else:
            want = "ask"
        assert case["verdict"] == want, case["name"]
        assert region.verdict(case["signals"]) == {"classes": classes, "verdict": case["verdict"]}


def test_every_listed_country_time_zone_is_in_the_table():
    """Cross-check with the system's zone.tab when the machine has one."""
    zone_tab = Path("/usr/share/zoneinfo/zone.tab")
    if not zone_tab.exists():
        pytest.skip("no zone.tab on this machine")
    seen = {}
    for line in zone_tab.read_text(encoding="utf-8").splitlines():
        if line.startswith("#") or not line.strip():
            continue
        cols = line.split("\t")
        seen[cols[2]] = cols[0]
    for tz, country in seen.items():
        if country in region.IN_COUNTRIES:
            assert region.TIME_ZONES.get(tz) == country, tz
        if tz in region.TIME_ZONES:
            assert region.TIME_ZONES[tz] == country, tz
    for tz, countries in region.MIXED_TIME_ZONES.items():
        if tz in seen:
            assert seen[tz] == countries[0], tz
            assert seen[tz] not in region.IN_COUNTRIES, tz


def test_every_listed_time_zone_id_exists():
    available = zoneinfo.available_timezones()
    if not available:
        pytest.skip("no tz database on this machine")
    for tz in list(region.TIME_ZONES) + list(region.MIXED_TIME_ZONES):
        assert tz in available, tz


# ---------------------------------------------------------------------------------------------------------
# Consent and levels
# ---------------------------------------------------------------------------------------------------------


def test_consent_cases_hold_and_are_privacy_safe():
    doc = _load("consent_cases.json")
    for case in doc["screen_cases"]:
        got = consent.screen(case["record"], case["verdict"], case["text"])
        assert got == case["expect"], case["name"]
        if case["record"] is None:
            assert got["sharing"] == "pending"
        if case["record"] is not None and case["record"]["choice"] == "off":
            assert got == {"show": "none", "sharing": "off"}
        if case["verdict"] in ("consent_required", "ask") and got["sharing"] == "on":
            assert case["record"]["source"] in ("prompt", "settings")
    for case in doc["action_cases"]:
        got = consent.apply(case["record"], case["action"], case["now"], case["text"])
        assert got == case["expect"], case["name"]
        if got["record"] is not None and got["record"]["choice"] == "off" and case["action"] != "delete_local_data":
            assert {"cancel_uploads", "purge_queue", "disable_sinks", "rotate_id"} <= set(got["effects"])


def test_level_cases_hold():
    for case in _load("level_cases.json")["detail_cases"]:
        got = consent.effective_detail(case["build"], case["chosen"], case["chosen_at"], case["now"])
        assert got == case["expect"]["detail"], case["name"]
