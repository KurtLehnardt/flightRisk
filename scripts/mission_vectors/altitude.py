#!/usr/bin/env python3
"""Altitude limit and cap acknowledgement vectors (plan sections 2.4 and 2.8).

Writes ``tests/fixtures/mission_core/altitude_vectors.json`` from ``flightrisk/params/altitude.py``:
``altitude_limit_cm`` over resolved values, and ``acknowledgement_problem`` over acknowledgement records with a fixed
``now``. A refused ``altitude_limit_cm`` input has ``expect.error`` with the Python text. Absent rows are omitted
from ``values``; an unknown airframe maximum is JSON null. A problem text of ``null`` means the record is accepted.

Interface for ``scripts/make_mission_core_vectors.py``: ``OUTPUTS`` and ``render``. Run with ``--check`` or ``--write``.
"""

from __future__ import annotations

import argparse
import copy
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
OUT_DIR = ROOT / "tests" / "fixtures" / "mission_core"
GENERATOR = "scripts/mission_vectors/altitude.py"

from flightrisk.params.altitude import acknowledgement_problem, altitude_limit_cm  # noqa: E402

NOW = datetime(2026, 11, 4, 12, 0, 0, tzinfo=timezone.utc)
NOW_TEXT = "2026-11-04T12:00:00Z"


def _values(cap_on, cap_cm, max_cm, **extra) -> dict:
    values = {"regulatory.altitude_cap_on": cap_on, "regulatory.altitude_cap_cm": cap_cm,
              "envelope.max_altitude_cm": max_cm}
    values.update(extra)
    return {k: v for k, v in values.items() if v != "__absent__"}


def _limit_cases() -> list[dict]:
    cases = []
    for cap_on in (True, False):
        for max_cm in (None, 600, 1000, 12000, 15000):
            case_id = "limit_cap_%s_max_%s" % ("on" if cap_on else "off", max_cm)
            cases.append((case_id, _values(cap_on, 12000, max_cm)))
    cases.append(("limit_cap_on_lower_cap", _values(True, 5000, 8000)))
    cases.append(("limit_cap_on_cap_below_max", _values(True, 5000, 20000)))
    cases.append(("limit_missing_cap_on", _values("__absent__", 12000, 1000)))
    cases.append(("limit_missing_cap_cm", _values(True, "__absent__", 1000)))
    cases.append(("limit_missing_max", _values(True, 12000, "__absent__")))
    cases.append(("limit_cap_on_not_bool", _values(1, 12000, 1000)))
    cases.append(("limit_cap_cm_not_number", _values(True, "high", 1000)))
    cases.append(("limit_cap_cm_bool", _values(True, True, 1000)))
    cases.append(("limit_max_not_number", _values(True, 12000, "tall")))
    cases.append(("limit_max_float", _values(True, 12000, 999.9)))
    out = []
    for case_id, values in cases:
        entry = {"id": case_id, "input": {"values": values}}
        try:
            entry["expect"] = {"limit_cm": altitude_limit_cm(values)}
        except ValueError as exc:
            entry["expect"] = {"error": str(exc)}
        out.append(entry)
    return out


GOOD_ACK = {"value": False, "ack": {"id": "outside_faa_jurisdiction", "text_version": "v1",
                                    "at": "2026-11-04T11:55:00Z", "by": "phone"}}


def _ack_variant(**changes) -> dict:
    record = copy.deepcopy(GOOD_ACK)
    for key, value in changes.items():
        target = record["ack"] if key.startswith("ack_") else record
        name = key[4:] if key.startswith("ack_") else key
        if value == "__drop__":
            target.pop(name, None)
        else:
            target[name] = value
    return record


def _ack_cases() -> list[dict]:
    cases = [
        ("ack_ok", GOOD_ACK),
        ("ack_ok_fraction", _ack_variant(ack_at="2026-11-04T11:55:00.123456Z")),
        ("ack_ok_plus_zero", _ack_variant(ack_at="2026-11-04T11:55:00+00:00")),
        ("ack_ok_five_min_ahead", _ack_variant(ack_at="2026-11-04T12:05:00Z")),
        ("ack_ok_almost_24h_old", _ack_variant(ack_at="2026-11-03T12:00:01Z")),
        ("ack_future_over_5min", _ack_variant(ack_at="2026-11-04T12:05:01Z")),
        ("ack_older_than_24h", _ack_variant(ack_at="2026-11-03T11:59:59Z")),
        ("ack_at_local_offset", _ack_variant(ack_at="2026-11-04T11:55:00+02:00")),
        ("ack_at_no_zone", _ack_variant(ack_at="2026-11-04T11:55:00")),
        ("ack_at_space_separator", _ack_variant(ack_at="2026-11-04 11:55:00Z")),
        ("ack_at_date_only", _ack_variant(ack_at="2026-11-04")),
        ("ack_at_too_many_fraction_digits", _ack_variant(ack_at="2026-11-04T11:55:00.1234567Z")),
        ("ack_at_not_a_date", _ack_variant(ack_at="2026-13-45T11:55:00Z")),
        ("ack_at_number", _ack_variant(ack_at=1762257300)),
        ("ack_at_missing", _ack_variant(ack_at="__drop__")),
        ("ack_wrong_id", _ack_variant(ack_id="other")),
        ("ack_id_missing", _ack_variant(ack_id="__drop__")),
        ("ack_text_version_empty", _ack_variant(ack_text_version="")),
        ("ack_text_version_blank", _ack_variant(ack_text_version="  ")),
        ("ack_text_version_missing", _ack_variant(ack_text_version="__drop__")),
        ("ack_text_version_number", _ack_variant(ack_text_version=1)),
        ("ack_by_empty", _ack_variant(ack_by="")),
        ("ack_by_missing", _ack_variant(ack_by="__drop__")),
        ("ack_by_other_role", _ack_variant(ack_by="ground")),
        ("ack_extra_key", dict(copy.deepcopy(GOOD_ACK), extra=1)),
        ("ack_inner_extra_key", _ack_variant(ack_note="x")),
        ("ack_value_true", _ack_variant(value=True)),
        ("ack_value_missing", _ack_variant(value="__drop__")),
        ("ack_value_string", _ack_variant(value="false")),
        ("ack_object_missing", _ack_variant(ack="__drop__")),
        ("ack_object_not_mapping", _ack_variant(ack="yes")),
        ("ack_record_is_false", False),
        ("ack_record_is_null", None),
        ("ack_record_is_list", []),
    ]
    out = []
    for case_id, record in cases:
        out.append({"id": case_id, "input": {"record": record, "now": NOW_TEXT},
                    "expect": {"problem": acknowledgement_problem(record, NOW)}})
    return out


def build() -> dict:
    return {
        "_comment": "Generated by %s from flightrisk/params/altitude.py. Do not edit by hand." % GENERATOR,
        "now": NOW_TEXT,
        "limit_cases": _limit_cases(),
        "ack_cases": _ack_cases(),
    }


OUTPUTS = {"altitude_vectors.json": build}


def render(obj: dict) -> str:
    return json.dumps(obj, indent=1, ensure_ascii=True, allow_nan=False) + "\n"


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--write", action="store_true")
    args = parser.parse_args(argv)
    status = 0
    for name, build_fn in OUTPUTS.items():
        path = OUT_DIR / name
        text = render(build_fn())
        if args.write:
            path.write_text(text, encoding="utf-8")
            print("wrote %s" % path.relative_to(ROOT))
        elif not path.exists() or path.read_text(encoding="utf-8") != text:
            print("%s differs from a fresh build" % path.relative_to(ROOT), file=sys.stderr)
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main())
