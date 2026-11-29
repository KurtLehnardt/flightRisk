"""Hand-authored scrubber, location and record-cap inputs; expected outputs come from ``scrub.py``.

Every fake secret here is visibly fake (it contains TESTONLY or is a vendor's documented
example) and stays below the length that ``tests/test_no_committed_secrets.py`` treats as a real
credential, so the vectors never look like a leaked key.
"""

from __future__ import annotations

from . import scrub

LONG_B64 = "QUJD" * 60  # 240 base64 characters
EMBED_TEXT = ", ".join("%.4f" % ((i * 37 % 101) / 101 - 0.5) for i in range(40))
FILL = "lorem ipsum dolor sit amet " * 40  # words, so no base64 run forms
FAKE_JWT = "eyJhbGciOiJub25lIn0.eyJ0ZXN0IjoiVEVTVE9OTFkifQ.TESTONLYsignature"

# (name, input, strings that must not survive)
TEXT_INPUTS: list[tuple[str, str, list[str]]] = [
    ("plain text is kept", "takeoff refused: battery low", []),
    ("bearer header", "GET /x Authorization: Bearer TESTONLYbearer123", ["TESTONLYbearer123"]),
    ("bearer without header", "sent bearer TESTONLYbearer456 to edge", ["TESTONLYbearer456"]),
    ("basic credentials", "Basic dGVzdG9ubHk6VEVTVE9OTFk=", ["dGVzdG9ubHk6VEVTVE9OTFk="]),
    ("url user info", "rtsp://admin:TESTONLYpw@192.168.10.1/live", ["admin:TESTONLYpw"]),
    ("websocket url user info", "ws://user:TESTONLYpass@127.0.0.1:8765/ws", ["TESTONLYpass"]),
    ("sentry dsn", "dsn https://TESTONLYkey0123@o1.ingest.sentry.io/42", ["TESTONLYkey0123"]),
    ("sentry auth header", "X-Sentry-Auth: Sentry sentry_version=7, sentry_key=TESTONLYabc, sentry_client=x", ["TESTONLYabc"]),
    ("grafana token", "loki auth glc_TESTONLY0123456789", ["glc_TESTONLY0123456789"]),
    ("grafana service account token", "token glsa_TESTONLY_0123", ["glsa_TESTONLY_0123"]),
    ("anthropic key", "key sk-ant-TESTONLY01 used", ["sk-ant-TESTONLY01"]),
    ("openai style key", "sk-TESTONLYTESTONLY0123 failed", ["sk-TESTONLYTESTONLY0123"]),
    ("aws documented example key", "AKIAIOSFODNN7EXAMPLE in config", ["AKIAIOSFODNN7EXAMPLE"]),
    ("jwt", "session " + FAKE_JWT, [FAKE_JWT]),
    ("key value token", "edge_token=TESTONLYedge1 next=1", ["TESTONLYedge1"]),
    ("key value json password", '{"password": "TESTONLY hunter2", "n": 1}', ["TESTONLY hunter2"]),
    ("key value camel case api key", "apiKey: TESTONLYapikey", ["TESTONLYapikey"]),
    ("key value psk", "psk='TESTONLY wifi psk'", ["TESTONLY wifi psk"]),
    ("key value photo", "photo=TESTONLYphotoref", ["TESTONLYphotoref"]),
    ("key value after a redaction is not doubled", "token=glc_TESTONLY0123456789", ["glc_TESTONLY0123456789"]),
    ("wifi qr string", "scanned WIFI:T:WPA;S:Drone Net;P:TESTONLY pass;;", ["TESTONLY pass", "Drone Net"]),
    ("email", "contact test.only@example.org for help", ["test.only@example.org"]),
    ("data uri", "img data:image/jpeg;base64,/9j/4AAQSkZJRgABAQ end", ["4AAQSkZJRgABAQ"]),
    ("jpeg base64 head", "frame /9j/4AAQSkZJRgABAQAAAQABAAD tail", ["4AAQSkZJRgABAQAAAQABAAD"]),
    ("png base64 head", "thumb iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB", ["AAAANSUhEUgAAAAEAAAAB"]),
    ("long base64 run", "blob " + LONG_B64 + " end", [LONG_B64[:40]]),
    ("short base64 is kept", "id " + "QUJD" * 10, []),
    ("embedding as text", "emb [" + EMBED_TEXT + "]", [EMBED_TEXT.split(", ")[5] + ", " + EMBED_TEXT.split(", ")[6]]),
    ("32 numbers are kept", "v " + ", ".join(str(i) for i in range(32)), []),
    ("ordinary numbers are kept", "lat 47.123456 lon 8.5 alt 30", []),
    ("false positive words stay readable", "surface=grass input_tokens=5 token_count=3", []),
    ("several secrets in one line", "Bearer TESTONLYb1 and token=TESTONLYt2 and a@b.io", ["TESTONLYb1", "TESTONLYt2", "a@b.io"]),
    ("long text is capped after scrubbing", FILL[:480] + " token=TESTONLYlate " + FILL[:100], ["TESTONLYlate"]),
    ("secret across the cap point is still removed", FILL[:470] + " Bearer TESTONLYcrossingTheCap", ["TESTONLY"]),
    ("non ascii is counted in code points", "é" * 600, []),
]

KEY_INPUTS = [
    "token", "edge_token", "edgeToken", "EDGE_TOKEN", "apiKey", "api_key", "x-api-key", "APIKEY",
    "faceEmbedding", "embeddings", "reid", "reID", "re_id", "image", "images", "image2", "JPEGData",
    "jpg", "pngBytes", "bitmap", "thumbnailUrl", "snapshot", "crop_box", "photos", "targetPhoto",
    "vector", "secret", "clientSecret", "dsn", "password", "passwd", "pwd", "wifiPsk", "passphrase",
    "keystore", "keychainItem", "authorization", "auth", "Cookie", "set-cookie", "credentials",
    "privateKey", "accessKey", "sessionKey", "token_count", "input_tokens",
    "drone", "seq", "msg", "surface", "oauth", "boxes", "frameRate", "keyframe", "session", "key",
]

FIELD_INPUTS = [
    ("allowed fields pass", "drone.tx", "full", {"drone": "d1", "proto": "mavlink", "cmd": "COMMAND_LONG", "seq": 7}),
    ("unknown fields are dropped", "drone.tx", "full", {"drone": "d1", "payload": "AQID", "bytes_hex": "0a0b", "seq": 1}),
    ("unknown event drops every field", "no.such.event", "full", {"a": 1, "b": "x"}),
    ("error message and stack are scrubbed", "error", "full",
     {"type": "IOException", "msg": "POST https://u:TESTONLYp@h/x failed: token=TESTONLYz",
      "stack": ["com.flightrisk.mission.Up.send:42", "Authorization: Bearer TESTONLYstack"], "where": "uploader"}),
    ("deny key nested in a list of maps", "error", "full",
     {"type": "X", "stack": [{"frame": "AAAA", "line": 3}, {"apiKey": "TESTONLYk", "ok": True, "none": None}]}),
    ("deny keys keep booleans and nulls", "error", "full",
     {"type": "X", "msg": "m", "where": {"has_token": True, "token": None, "token_value": 5, "photo": ["a", "b"]}}),
    ("numeric array over 32 is redacted", "error", "full", {"type": "X", "stack": list(range(40))}),
    ("numeric array of 32 is kept", "error", "full", {"type": "X", "stack": list(range(32))}),
    ("long string list is cut", "preflight.result", "full", {"drone": "d1", "ok": False, "problems": ["p%d" % i for i in range(40)]}),
    ("deep nesting is cut", "error", "full", {"type": "X", "where": {"a": {"b": {"c": {"d": {"e": 1}}}}}}),
    ("binary bytes are redacted", "error", "full", {"type": "X", "msg": b"\xff\xd8\xff\xe0"}),
    ("map with too many keys is cut", "error", "full", {"type": "X", "where": {"k%02d" % i: i for i in range(40)}}),
    ("long key names are cut", "error", "full", {"type": "X", "where": {"k" * 80: 1}}),
    ("non finite numbers become null", "alert", "full", {"score": float("nan"), "lat": 47.0, "lon": 8.0}),
    ("location full keeps six decimals", "alert", "full", {"score": 0.91, "lat": 47.12345678, "lon": -122.98765432}),
    ("location coarse keeps two decimals", "alert", "coarse", {"score": 0.91, "lat": 47.12545678, "lon": -122.98765432}),
    ("location none removes coordinates", "alert", "none", {"score": 0.91, "lat": 47.12345678, "lon": -122.98765432}),
    ("location applies to every marked field", "mission.start", "coarse",
     {"drones": 2, "lanes": 6, "area_m2": 40000.5, "alt_m": 30, "home_lat": 51.501476, "home_lon": -0.140634}),
    ("location none on link lost", "link.lost", "none", {"drone": "d2", "proto": "mavlink", "silent_ms": 3000, "last_lat": 1.5, "last_lon": 2.5}),
    ("location that is not a number is removed", "failsafe", "full", {"kind": "link", "drone": "d1", "action": "rtl", "lat": "47.1", "lon": None}),
    ("location rounding ties go away from zero", "alert", "coarse", {"score": 1, "lat": 0.125, "lon": -0.375}),
    ("location near zero", "alert", "coarse", {"score": 1, "lat": 0.004, "lon": -0.004}),
    ("meta field is allowed", "alert", "full", {"score": 1, "_truncated": True}),
]

ENVELOPE = {"v": 1, "ts": 1_764_000_000_000, "lvl": "e", "cid": "00112233aabbccdd", "seq": 9,
            "sess": "a1b2c3d4e5f60718", "app": "1.4.0", "plat": "android"}

RECORD_INPUTS = [
    ("small record is unchanged", {**ENVELOPE, "ev": "refusal", "f": {"drone": "d1", "cmd": "takeoff", "reason": "battery"}}),
    ("largest fields are replaced first", {**ENVELOPE, "ev": "error",
        "f": {"type": "X", "msg": FILL[:490], "where": FILL[:300],
              "stack": ["com.flightrisk.A.b:%d %s" % (i, FILL[:150]) for i in range(30)]}}),
    ("ties go to the smaller key", {**ENVELOPE, "ev": "refusal",
        "f": {"cmd": [FILL[:400]] * 6, "reason": [FILL[:400]] * 6, "drone": "d"}}),
    ("bad event name becomes invalid", {**ENVELOPE, "ev": "Bad Name!", "f": {"x": 1}}),
]


def build_scrub_cases() -> dict:
    text_cases = [
        {"name": n, "input": s, "expect": scrub.scrub_text(s), "must_not_contain": bad}
        for n, s, bad in TEXT_INPUTS
    ]
    for c in text_cases:
        for bad in c["must_not_contain"]:
            assert bad not in c["expect"], (c["name"], bad)
    key_cases = [{"key": k, "tokens": scrub.key_tokens(k), "rule": scrub.deny_rule(k)} for k in KEY_INPUTS]
    field_cases = []
    for name, event, precision, fields in FIELD_INPUTS:
        out, dropped = scrub.scrub_fields(event, fields, precision)
        encoded = {k: ({"$bytes_hex": v.hex()} if isinstance(v, bytes) else ({"$number": "NaN"} if isinstance(v, float) and v != v else v))
                   for k, v in fields.items()}
        field_cases.append({"name": name, "event": event, "precision": precision, "fields": encoded,
                            "expect": {"fields": out, "dropped": dropped}})
    record_cases = []
    for name, rec in RECORD_INPUTS:
        out, dropped = scrub.scrub_record(rec, "full")
        record_cases.append({"name": name, "record": rec, "expect": {"record": out, "dropped": dropped,
                                                                     "bytes": scrub.record_bytes(out)}})
    return {
        "schema": "flightrisk-diag-scrub-cases/1",
        "doc": (
            "text_cases: layer 3 and the string cap on one string. key_cases: layer 2 key matching. "
            "field_cases: all layers and location precision on one event's fields; an input value "
            "{\"$bytes_hex\": h} stands for a byte array and {\"$number\": \"NaN\"} for NaN. record_cases: "
            "the whole record, including the record cap; bytes is the canonical size of the result."
        ),
        "text_cases": text_cases,
        "key_cases": key_cases,
        "field_cases": field_cases,
        "record_cases": record_cases,
    }


LOCATION_INPUTS = [
    47.12345678, -122.98765432, 0.0, 0.125, -0.375, 0.004, -0.004, 0.005, -0.005, 89.9999999, -180.0,
    1.0000005, 1.0000004999, 51.501476, 12.344999999999999, 1e-7,
]


def build_location_cases() -> dict:
    cases = []
    for v in LOCATION_INPUTS:
        cases.append({
            "value": v,
            "full": scrub.round_half_away(v, 6),
            "coarse": scrub.round_half_away(v, 2),
        })
    return {
        "schema": "flightrisk-diag-location-cases/1",
        "doc": (
            "Rounding is ties away from zero on the binary double: a = |x| * 10^d, r = floor(a), "
            "r += 1 when a - r >= 0.5, result = sign(x) * r / 10^d, and 0.0 (never -0.0) when r is 0. "
            "Compare as doubles. none removes the field."
        ),
        "cases": cases,
    }


OUTPUTS = {
    "deny_list.json": scrub.build_deny_list,
    "scrub_cases.json": build_scrub_cases,
    "location_cases.json": build_location_cases,
}
