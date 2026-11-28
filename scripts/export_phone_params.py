#!/usr/bin/env python3
"""Export the phone's parameter rows from the registry into fixtures and generated constants.

The registry ``flightrisk/params/table.py`` (``TABLE``) is the single source of truth. This script writes
three files: ``tests/fixtures/mission_core/params.json``, the Kotlin constants ``PhoneParams.kt`` and the
Swift constants ``PhoneParams.swift``. ``--check`` regenerates all three in memory and fails on any byte
difference. A row id in ``PHONE_ROWS`` that is missing from the registry fails the export.

Edit classes: only ``ui`` rows are editable on a screen, ``read_only`` rows may be shown but not edited, and
``fact`` rows never appear in the UI (owner rule, ``table.py`` ``FACT_NOTE``).
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any, Optional

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from flightrisk.params import table as _table  # noqa: E402
from flightrisk.params.spec import ParamSpec  # noqa: E402

PROFILES = ("tello", "generic_multirotor")
#: The development profile whose registry defaults the phone-only Tello constants are checked against.
DEV_PROFILE = PROFILES[0]

PARAMS_JSON = ROOT / "tests/fixtures/mission_core/params.json"
KOTLIN_OUT = ROOT / "mobile/mission/src/main/kotlin/com/flightrisk/mission/params/PhoneParams.kt"
SWIFT_OUT = ROOT / "ios/FlightRiskGround/Sources/MissionCore/Params/PhoneParams.swift"

#: The registry rows the phone uses, in output order.
PHONE_ROWS: tuple[str, ...] = (
    "envelope.geofence_cm",
    "envelope.ceiling_cm",
    "envelope.ceiling_margin_cm",
    "envelope.alt_slot_cm",
    "envelope.max_altitude_cm",
    "envelope.max_geofence_cm",
    "envelope.fence_breach_margin_cm",
    "envelope.autopilot_fence_margin_cm",
    "plan.alt_slots_cm",
    "plan.strip_cm",
    "plan.area_cm",
    "plan.zone_gap_cm",
    "plan.placement_tolerance_cm",
    "plan.altitude_tolerance_cm",
    "plan.placement_offset_cm",
    "plan.takeoff_stagger_s",
    "plan.min_slot_separation_cm",
    "plan.dedup_radius_cm",
    "plan.lost_obstacle_s",
    "plan.camera_footprint_cm",
    "plan.field_fence_margin_cm",
    "battery.min_takeoff_pct",
    "battery.critical_pct",
    "battery.display_warn_pct",
    "battery.display_critical_pct",
    "battery.rth_min_pct",
    "battery.return_floor_pct",
    "battery.landing_reserve_pct",
    "link.loss_detect_s",
    "link.loss_wait_s",
    "link.loss_action",
    "link.require_failsafes",
    "link.drone_stale_s",
    "link.rtl_accept_s",
    "link.ground_loss_margin_s",
    "link.ground_loss_timeout_s",
    "gps.min_satellites",
    "home.accuracy_cm",
    "home.max_offset_cm",
    "move.speed_cm_s",
    "takeoff.reply_timeout_s",
    "takeoff.height_cm",
    "takeoff.descent_clearance_cm",
    "takeoff.late_s",
    "takeoff.settle_samples",
    "takeoff.settle_tolerance_cm",
    "takeoff.settle_timeout_s",
    "takeoff.refusal_retries",
    "takeoff.refusal_hold_s",
    "tello.ground_height_cm",
    "tello.ground_tof_cm",
    "tello.ground_readings",
    "tello.temp_warn_c",
    "tello.temp_refuse_c",
    "tello.refusals_per_flight",
    "regulatory.altitude_cap_cm",
    "regulatory.altitude_cap_on",
    "find.verification_window_s",
    "search.required_overlap_pct",
)

#: Phone-only constants with no registry row. ``registry`` names a registry row (profile ``tello``) whose value
#: the export cross-checks, where one exists. Every entry carries a source note or URL.
PHONE_ONLY: tuple[dict[str, Any], ...] = (
    {"id": "gcs.system_id", "value": 255, "unit": "id",
     "source": "MAVLink routing convention: a ground control station uses system id 255 (https://mavlink.io/en/guide/routing.html)."},
    {"id": "gcs.heartbeat_hz", "value": 1, "unit": "hz",
     "source": "MAVLink heartbeat protocol: every component sends a heartbeat at 1 Hz (https://mavlink.io/en/services/heartbeat.html)."},
    {"id": "tello.keepalive_s", "value": 10, "unit": "s", "registry": "tello_sdk.keepalive_interval_s",
     "source": "Registry row tello_sdk.keepalive_interval_s; below the Tello's own 15 s self-landing."},
    {"id": "tello.self_landing_s", "value": 15, "unit": "s",
     "source": "Tello SDK 2.0 user guide: the aircraft lands by itself after 15 s without a command (https://dl-cdn.ryzerobotics.com/downloads/Tello/Tello%20SDK%202.0%20User%20Guide.pdf)."},
    {"id": "tello.command_port", "value": 8889, "unit": "port", "registry": "tello_sdk.command_port",
     "source": "Registry row tello_sdk.command_port (Tello SDK command channel)."},
    {"id": "tello.state_port", "value": 8890, "unit": "port", "registry": "tello_sdk.state_port",
     "source": "Registry row tello_sdk.state_port (Tello SDK state stream)."},
    {"id": "tello.video_port", "value": 11111, "unit": "port", "registry": "tello_sdk.video_port",
     "source": "Registry row tello_sdk.video_port (Tello SDK video stream)."},
    {"id": "fleet.max_tello_drones", "value": 1, "unit": "count",
     "source": "Phone-only plan section 1.1: the phone flies one Tello at a time."},
    {"id": "fleet.max_mavlink_drones", "value": 4, "unit": "count",
     "source": "Phone-only plan section 1.1: the phone flies up to four MAVLink drones."},
)

_GENERATED = "Generated by scripts/export_phone_params.py from flightrisk/params/table.py. Generated, do not edit."


def _plain(value: Any) -> Any:
    """A JSON-safe copy of a registry value: tuples become lists, enums are not expected."""
    if isinstance(value, tuple):
        return [_plain(v) for v in value]
    return value


def _row(spec: ParamSpec) -> dict[str, Any]:
    return {
        "id": spec.id,
        "unit": spec.unit.value,
        "kind": spec.kind.value,
        "defaults": {p: _plain(spec.defaults.get(p)) for p in PROFILES},
        "bounds": {p: ([spec.bounds[p].lo, spec.bounds[p].hi] if spec.bounds.get(p) else None) for p in PROFILES},
        "safer": spec.safer.value,
        "confirm": spec.confirm.value,
        "edit": {p: spec.edit[p].value for p in PROFILES},
        "choices": list(spec.choices),
    }


def build_document() -> dict[str, Any]:
    by_id = {spec.id: spec for spec in _table.TABLE}
    missing = [rid for rid in PHONE_ROWS if rid not in by_id]
    if missing:
        raise SystemExit(f"registry rows missing: {', '.join(missing)}")
    if len(set(PHONE_ROWS)) != len(PHONE_ROWS):
        raise SystemExit("duplicate id in PHONE_ROWS")
    phone_only = []
    for item in PHONE_ONLY:
        reg = item.get("registry")
        if reg is not None:
            if reg not in by_id:
                raise SystemExit(f"registry row missing for phone-only constant {item['id']}: {reg}")
            if by_id[reg].defaults[DEV_PROFILE] != item["value"]:
                raise SystemExit(f"{item['id']} disagrees with registry row {reg}")
        if not item.get("source"):
            raise SystemExit(f"phone-only constant {item['id']} has no source")
        phone_only.append({k: item[k] for k in ("id", "value", "unit", "source")})
    return {
        "generated": _GENERATED,
        "profiles": list(PROFILES),
        "rows": [_row(by_id[rid]) for rid in PHONE_ROWS],
        "phone_only": phone_only,
    }


def render_json(doc: dict[str, Any]) -> str:
    return json.dumps(doc, indent=2, ensure_ascii=False) + "\n"


# ---------------------------------------------------------------- Kotlin

def _num(value: float | int) -> str:
    return repr(float(value))


def _kt_str(text: str) -> str:
    return json.dumps(text, ensure_ascii=False).replace("$", "\\$")


def _kt_value(value: Any) -> str:
    if value is None:
        return "ParamValue.Absent"
    if isinstance(value, bool):
        return f"ParamValue.Flag({'true' if value else 'false'})"
    if isinstance(value, (int, float)):
        return f"ParamValue.Num({_num(value)})"
    if isinstance(value, str):
        return f"ParamValue.Text({_kt_str(value)})"
    return "ParamValue.Nums(listOf(" + ", ".join(_num(v) for v in value) + "))"


def _kt_bound(bound: Optional[list]) -> str:
    return "null" if bound is None else f"ParamBound({_num(bound[0])}, {_num(bound[1])})"


def render_kotlin(doc: dict[str, Any]) -> str:
    out = [
        f"// {_GENERATED}",
        "package com.flightrisk.mission.params",
        "",
        "/** A registry value for one profile. */",
        "sealed interface ParamValue {",
        "    data class Num(val value: Double) : ParamValue",
        "    data class Flag(val value: Boolean) : ParamValue",
        "    data class Text(val value: String) : ParamValue",
        "    data class Nums(val values: List<Double>) : ParamValue",
        "    /** The row does not apply to this profile. */",
        "    data object Absent : ParamValue",
        "}",
        "",
        "data class ParamBound(val lo: Double, val hi: Double)",
        "",
        "/** One registry row as the phone uses it. Profiles are `tello` and `generic_multirotor`. */",
        "data class ParamRow(",
        "    val id: String,",
        "    val unit: String,",
        "    val kind: String,",
        "    val defaults: Map<String, ParamValue>,",
        "    val bounds: Map<String, ParamBound?>,",
        "    val safer: String,",
        "    val confirm: String,",
        "    val edit: Map<String, String>,",
        "    val choices: List<String>,",
        ")",
        "",
        "data class PhoneOnlyConstant(val id: String, val value: Double, val unit: String, val source: String)",
        "",
        "object PhoneParams {",
        '    const val PROFILE_TELLO = "tello"',
        '    const val PROFILE_GENERIC = "generic_multirotor"',
        "",
        "    val rows: List<ParamRow> = listOf(",
    ]
    for row in doc["rows"]:
        defaults = ", ".join(f"{_kt_str(p)} to {_kt_value(row['defaults'][p])}" for p in PROFILES)
        bounds = ", ".join(f"{_kt_str(p)} to {_kt_bound(row['bounds'][p])}" for p in PROFILES)
        edit = ", ".join(f"{_kt_str(p)} to {_kt_str(row['edit'][p])}" for p in PROFILES)
        choices = ", ".join(_kt_str(c) for c in row["choices"])
        out += [
            "        ParamRow(",
            f"            id = {_kt_str(row['id'])},",
            f"            unit = {_kt_str(row['unit'])},",
            f"            kind = {_kt_str(row['kind'])},",
            f"            defaults = mapOf({defaults}),",
            f"            bounds = mapOf({bounds}),",
            f"            safer = {_kt_str(row['safer'])},",
            f"            confirm = {_kt_str(row['confirm'])},",
            f"            edit = mapOf({edit}),",
            f"            choices = listOf({choices}),",
            "        ),",
        ]
    out += ["    )", "", "    val rowsById: Map<String, ParamRow> = rows.associateBy { it.id }", "",
            "    val phoneOnly: List<PhoneOnlyConstant> = listOf("]
    for item in doc["phone_only"]:
        out.append(f"        PhoneOnlyConstant({_kt_str(item['id'])}, {_num(item['value'])}, "
                   f"{_kt_str(item['unit'])}, {_kt_str(item['source'])}),")
    out += ["    )", ""]
    consts = {
        "GCS_SYSTEM_ID": ("gcs.system_id", "Int"),
        "GCS_HEARTBEAT_HZ": ("gcs.heartbeat_hz", "Int"),
        "TELLO_KEEPALIVE_S": ("tello.keepalive_s", "Int"),
        "TELLO_SELF_LANDING_S": ("tello.self_landing_s", "Int"),
        "TELLO_COMMAND_PORT": ("tello.command_port", "Int"),
        "TELLO_STATE_PORT": ("tello.state_port", "Int"),
        "TELLO_VIDEO_PORT": ("tello.video_port", "Int"),
        "MAX_TELLO_DRONES": ("fleet.max_tello_drones", "Int"),
        "MAX_MAVLINK_DRONES": ("fleet.max_mavlink_drones", "Int"),
    }
    by_id = {i["id"]: i for i in doc["phone_only"]}
    for name, (pid, _) in consts.items():
        out.append(f"    const val {name}: Int = {by_id[pid]['value']}")
    out += ["}", ""]
    return "\n".join(out)


# ---------------------------------------------------------------- Swift

def _sw_str(text: str) -> str:
    return json.dumps(text, ensure_ascii=False)


def _sw_value(value: Any) -> str:
    if value is None:
        return ".absent"
    if isinstance(value, bool):
        return f".flag({'true' if value else 'false'})"
    if isinstance(value, (int, float)):
        return f".num({_num(value)})"
    if isinstance(value, str):
        return f".text({_sw_str(value)})"
    return ".nums([" + ", ".join(_num(v) for v in value) + "])"


def _sw_bound(bound: Optional[list]) -> str:
    return "nil" if bound is None else f"ParamBound(lo: {_num(bound[0])}, hi: {_num(bound[1])})"


def render_swift(doc: dict[str, Any]) -> str:
    out = [
        f"// {_GENERATED}",
        "",
        "/// A registry value for one profile.",
        "public enum ParamValue: Equatable, Sendable {",
        "    case num(Double)",
        "    case flag(Bool)",
        "    case text(String)",
        "    case nums([Double])",
        "    /// The row does not apply to this profile.",
        "    case absent",
        "}",
        "",
        "public struct ParamBound: Equatable, Sendable {",
        "    public let lo: Double",
        "    public let hi: Double",
        "}",
        "",
        "/// One registry row as the phone uses it. Profiles are `tello` and `generic_multirotor`.",
        "public struct ParamRow: Equatable, Sendable {",
        "    public let id: String",
        "    public let unit: String",
        "    public let kind: String",
        "    public let defaults: [String: ParamValue]",
        "    public let bounds: [String: ParamBound?]",
        "    public let safer: String",
        "    public let confirm: String",
        "    public let edit: [String: String]",
        "    public let choices: [String]",
        "}",
        "",
        "public struct PhoneOnlyConstant: Equatable, Sendable {",
        "    public let id: String",
        "    public let value: Double",
        "    public let unit: String",
        "    public let source: String",
        "}",
        "",
        "public enum PhoneParams {",
        '    public static let profileTello = "tello"',
        '    public static let profileGeneric = "generic_multirotor"',
        "",
        "    public static let rows: [ParamRow] = [",
    ]
    for row in doc["rows"]:
        defaults = ", ".join(f"{_sw_str(p)}: {_sw_value(row['defaults'][p])}" for p in PROFILES)
        bounds = ", ".join(f"{_sw_str(p)}: {_sw_bound(row['bounds'][p])}" for p in PROFILES)
        edit = ", ".join(f"{_sw_str(p)}: {_sw_str(row['edit'][p])}" for p in PROFILES)
        choices = ", ".join(_sw_str(c) for c in row["choices"])
        out += [
            "        ParamRow(",
            f"            id: {_sw_str(row['id'])},",
            f"            unit: {_sw_str(row['unit'])},",
            f"            kind: {_sw_str(row['kind'])},",
            f"            defaults: [{defaults}],",
            f"            bounds: [{bounds}],",
            f"            safer: {_sw_str(row['safer'])},",
            f"            confirm: {_sw_str(row['confirm'])},",
            f"            edit: [{edit}],",
            f"            choices: [{choices}]",
            "        ),",
        ]
    out += ["    ]", "",
            "    public static let rowsById: [String: ParamRow] = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })",
            "", "    public static let phoneOnly: [PhoneOnlyConstant] = ["]
    for item in doc["phone_only"]:
        out.append(f"        PhoneOnlyConstant(id: {_sw_str(item['id'])}, value: {_num(item['value'])}, "
                   f"unit: {_sw_str(item['unit'])}, source: {_sw_str(item['source'])}),")
    out += ["    ]", ""]
    consts = {
        "gcsSystemId": "gcs.system_id",
        "gcsHeartbeatHz": "gcs.heartbeat_hz",
        "telloKeepaliveS": "tello.keepalive_s",
        "telloSelfLandingS": "tello.self_landing_s",
        "telloCommandPort": "tello.command_port",
        "telloStatePort": "tello.state_port",
        "telloVideoPort": "tello.video_port",
        "maxTelloDrones": "fleet.max_tello_drones",
        "maxMavlinkDrones": "fleet.max_mavlink_drones",
    }
    by_id = {i["id"]: i for i in doc["phone_only"]}
    for name, pid in consts.items():
        out.append(f"    public static let {name}: Int = {by_id[pid]['value']}")
    out += ["}", ""]
    return "\n".join(out)


def outputs() -> dict[Path, str]:
    doc = build_document()
    return {PARAMS_JSON: render_json(doc), KOTLIN_OUT: render_kotlin(doc), SWIFT_OUT: render_swift(doc)}


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail when a file differs from a fresh export")
    args = parser.parse_args(argv)
    files = outputs()
    if args.check:
        stale = [p for p, text in files.items() if not p.is_file() or p.read_bytes() != text.encode("utf-8")]
        for p in stale:
            print(f"stale: {p}", file=sys.stderr)
        return 1 if stale else 0
    for path, text in files.items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(text.encode("utf-8"))
        print(f"wrote {path.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
