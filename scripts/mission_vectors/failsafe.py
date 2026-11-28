#!/usr/bin/env python3
"""Autopilot failsafe check vectors (plan sections 2.4 and 2.8).

Writes ``tests/fixtures/mission_core/failsafe_vectors.json`` from ``failsafe_problems`` in
``flightrisk/drone/autopilot.py``. Each case gives the autopilot, the parameters the vehicle answers (a parameter that
is not listed is unreadable) and the edge's geofence, ceiling, slot and system id, and the exact list of problem
texts Python returns (an empty list means the vehicle passes). Base vehicles cover ArduCopter 4.6 names
(``RTL_ALT``, ``SYSID_THISMAV``), ArduCopter 4.7 names (``RTL_ALT_M``, ``MAV_SYSID``, ``FENCE_ALT_MAX_TP``) and PX4.
The GCS failsafe check of plan section 2.4 is new on the phone and has hand-authored vectors elsewhere.

Interface for ``scripts/make_mission_core_vectors.py``: ``OUTPUTS`` and ``render``. Run with ``--check`` or ``--write``.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
OUT_DIR = ROOT / "tests" / "fixtures" / "mission_core"
GENERATOR = "scripts/mission_vectors/failsafe.py"

from flightrisk.drone.autopilot import failsafe_problems  # noqa: E402

_AP_COMMON = {
    "FENCE_ENABLE": 1, "FENCE_TYPE": 3, "FENCE_ACTION": 1, "FENCE_RADIUS": 60, "FENCE_ALT_MAX": 50,
    "BATT_FS_LOW_ACT": 2, "BATT_FS_CRT_ACT": 1, "BATT_LOW_VOLT": 10.5, "BATT_LOW_MAH": 0, "BATT_ARM_VOLT": 10.8,
    "FS_THR_ENABLE": 1,
}
BASES = {
    "ap46": ("ardupilot", dict(_AP_COMMON, RTL_ALT=1000, SYSID_THISMAV=1)),
    "ap47": ("ardupilot", dict(_AP_COMMON, RTL_ALT_M=10, MAV_SYSID=1, FENCE_ALT_MAX_TP=1)),
    "px4": ("px4", {
        "GF_ACTION": 3, "GF_MAX_HOR_DIST": 60, "GF_MAX_VER_DIST": 50, "COM_LOW_BAT_ACT": 3, "NAV_RCL_ACT": 2,
        "NAV_DLL_ACT": 2, "RTL_RETURN_ALT": 10, "MAV_SYS_ID": 1,
    }),
}
EDGE = {"geofence_cm": 3000, "ceiling_cm": 3000, "slot_cm": 1500, "sysid": 1}
NO_EDGE = {"geofence_cm": None, "ceiling_cm": None, "slot_cm": None, "sysid": None}

#: Mutations applied to a base: name -> (applies to, changes). A value of None removes the parameter.
MUTATIONS = {
    "ardupilot": {
        "fence_disabled": {"FENCE_ENABLE": 0},
        "fence_enable_missing": {"FENCE_ENABLE": None},
        "fence_type_no_circle": {"FENCE_TYPE": 1},
        "fence_type_no_alt": {"FENCE_TYPE": 2},
        "fence_type_missing": {"FENCE_TYPE": None},
        "fence_action_report_only": {"FENCE_ACTION": 0},
        "fence_action_missing": {"FENCE_ACTION": None},
        "fence_radius_small": {"FENCE_RADIUS": 40},
        "fence_radius_exact": {"FENCE_RADIUS": 47},
        "fence_radius_missing": {"FENCE_RADIUS": None},
        "fence_alt_over_120": {"FENCE_ALT_MAX": 150},
        "fence_alt_below_ceiling": {"FENCE_ALT_MAX": 30},
        "fence_alt_missing": {"FENCE_ALT_MAX": None},
        "batt_low_none": {"BATT_FS_LOW_ACT": 0},
        "batt_crit_terminate": {"BATT_FS_CRT_ACT": 5},
        "batt_thresholds_zero": {"BATT_LOW_VOLT": 0, "BATT_LOW_MAH": 0},
        "batt_low_mah_only": {"BATT_LOW_VOLT": None, "BATT_LOW_MAH": 800},
        "batt_arm_volt_zero": {"BATT_ARM_VOLT": 0},
        "batt_arm_volt_missing": {"BATT_ARM_VOLT": None},
        "rc_loss_disabled": {"FS_THR_ENABLE": 0},
        "rc_loss_continue": {"FS_THR_ENABLE": 2},
        "return_above_slot": {"RTL_ALT": 2000, "RTL_ALT_M": 20},
        "return_at_current_height": {"RTL_ALT": 0, "RTL_ALT_M": 0},
        "return_missing": {"RTL_ALT": None, "RTL_ALT_M": None},
        "sysid_mismatch": {"SYSID_THISMAV": 7, "MAV_SYSID": 7},
        "sysid_missing": {"SYSID_THISMAV": None, "MAV_SYSID": None},
        "alt_frame_sea_level": {"FENCE_ALT_MAX_TP": 0},
        "alt_frame_missing": {"FENCE_ALT_MAX_TP": None},
        "non_integer_action": {"FENCE_ACTION": 1.5},
    },
    "px4": {
        "gf_action_warning": {"GF_ACTION": 1},
        "gf_action_missing": {"GF_ACTION": None},
        "gf_hor_zero": {"GF_MAX_HOR_DIST": 0},
        "gf_hor_small": {"GF_MAX_HOR_DIST": 40},
        "gf_ver_over_120": {"GF_MAX_VER_DIST": 130},
        "gf_ver_below_ceiling": {"GF_MAX_VER_DIST": 30},
        "gf_ver_missing": {"GF_MAX_VER_DIST": None},
        "low_bat_warning": {"COM_LOW_BAT_ACT": 0},
        "rc_loss_hold": {"NAV_RCL_ACT": 1},
        "rc_loss_terminate": {"NAV_RCL_ACT": 5},
        "dl_loss_hold": {"NAV_DLL_ACT": 1},
        "dl_loss_land": {"NAV_DLL_ACT": 3},
        "dl_loss_disarm": {"NAV_DLL_ACT": 6},
        "return_above_slot": {"RTL_RETURN_ALT": 20},
        "return_missing": {"RTL_RETURN_ALT": None},
        "sysid_mismatch": {"MAV_SYS_ID": 7},
        "sysid_missing": {"MAV_SYS_ID": None},
    },
}


def _case(case_id: str, autopilot, params: dict, edge: dict) -> dict:
    values = dict(params)
    problems = failsafe_problems(autopilot, lambda name: values.get(name), **edge)
    return {"id": case_id, "input": {"autopilot": autopilot, "params": params, **edge}, "expect": {"problems": problems}}


def _cases() -> list[dict]:
    cases = []
    for name, (autopilot, params) in BASES.items():
        cases.append(_case("%s_ok_edge" % name, autopilot, params, EDGE))
        cases.append(_case("%s_ok_no_edge" % name, autopilot, params, NO_EDGE))
        cases.append(_case("%s_nothing_readable" % name, autopilot, {}, EDGE))
        cases.append(_case("%s_edge_sysid_other" % name, autopilot, params, dict(EDGE, sysid=2)))
        cases.append(_case("%s_slot_lower" % name, autopilot, params, dict(EDGE, slot_cm=500)))
        cases.append(_case("%s_geofence_large" % name, autopilot, params, dict(EDGE, geofence_cm=6000)))
        for label, changes in MUTATIONS[autopilot].items():
            if name == "ap46" and ("RTL_ALT_M" in changes and "RTL_ALT" not in changes
                                    or "FENCE_ALT_MAX_TP" in changes or "MAV_SYSID" in changes and "SYSID_THISMAV" not in changes):
                continue
            if name == "ap47" and ("RTL_ALT" in changes and "RTL_ALT_M" not in changes):
                continue
            mutated = dict(params)
            for key, value in changes.items():
                if name == "ap46" and key in ("RTL_ALT_M", "MAV_SYSID", "FENCE_ALT_MAX_TP"):
                    continue
                if name == "ap47" and key in ("RTL_ALT", "SYSID_THISMAV"):
                    continue
                if value is None:
                    mutated.pop(key, None)
                else:
                    mutated[key] = value
            cases.append(_case("%s_%s" % (name, label), autopilot, mutated, EDGE))
    # Rename handling: the new name is read first; the old name is the fallback.
    ap47 = BASES["ap47"][1]
    cases.append(_case("ap47_both_names_new_wins", "ardupilot", dict(ap47, RTL_ALT=5000, SYSID_THISMAV=9), EDGE))
    cases.append(_case("ap47_old_return_only_with_alt_frame", "ardupilot",
                       {k: v for k, v in dict(ap47, RTL_ALT=1000).items() if k != "RTL_ALT_M"}, EDGE))
    cases.append(_case("ap47_old_return_without_alt_frame", "ardupilot",
                       {k: v for k, v in dict(ap47, RTL_ALT=1000).items() if k not in ("RTL_ALT_M", "FENCE_ALT_MAX_TP")},
                       EDGE))
    cases.append(_case("autopilot_unknown", "betaflight", {}, EDGE))
    cases.append(_case("autopilot_none", None, {}, EDGE))
    return cases


def build() -> dict:
    return {
        "_comment": "Generated by %s from failsafe_problems in flightrisk/drone/autopilot.py. "
                    "Do not edit by hand." % GENERATOR,
        "cases": _cases(),
    }


OUTPUTS = {"failsafe_vectors.json": build}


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
