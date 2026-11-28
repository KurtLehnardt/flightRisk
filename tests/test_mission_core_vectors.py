"""Generated plan, altitude and failsafe vectors of the phone mission core, and the generator driver.

The driver ``scripts/make_mission_core_vectors.py`` regenerates every vector file in memory. These tests check that
it discovers each generator, catches a stale or missing file, and that the committed vectors satisfy invariants
written here independently of the generators (spherical offsets, lane arithmetic, the published limits).
"""

from __future__ import annotations

import importlib.util
import json
import math
import shutil
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "tests" / "fixtures" / "mission_core"
DRIVER = ROOT / "scripts" / "make_mission_core_vectors.py"
GENERATED = ("mavlink_frames.json", "mavlink_transcripts.json", "rtp_vectors.json",
             "plan_vectors.json", "altitude_vectors.json", "failsafe_vectors.json")


def _driver():
    spec = importlib.util.spec_from_file_location("make_mission_core_vectors", DRIVER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _fixture(name: str) -> dict:
    return json.loads((FIXTURES / name).read_text(encoding="utf-8"))


@pytest.fixture(scope="module")
def driver():
    return _driver()


@pytest.fixture(scope="module")
def fresh(driver):
    return driver.build_all()


# --- driver --------------------------------------------------------------------------------------------------------

def test_driver_discovers_every_generator(fresh):
    assert set(GENERATED) <= set(fresh)


def test_committed_files_match_a_fresh_build(driver):
    assert driver.main(["--check"]) == 0


def test_driver_fails_on_a_stale_file(driver, tmp_path, monkeypatch):
    for name in GENERATED:
        shutil.copy(FIXTURES / name, tmp_path / name)
    monkeypatch.setattr(driver, "OUT_DIR", tmp_path)
    assert driver.main(["--check"]) == 0
    (tmp_path / "plan_vectors.json").write_text("{}\n", encoding="utf-8")
    assert driver.main(["--check"]) == 1


def test_driver_fails_on_a_missing_file(driver, tmp_path, monkeypatch):
    monkeypatch.setattr(driver, "OUT_DIR", tmp_path)
    assert driver.main(["--check"]) == 1


def test_driver_write_restores_the_files(driver, tmp_path, monkeypatch):
    monkeypatch.setattr(driver, "OUT_DIR", tmp_path)
    assert driver.main(["--write"]) == 0
    assert driver.main(["--check"]) == 0
    for name in GENERATED:
        assert (tmp_path / name).read_text(encoding="utf-8") == (FIXTURES / name).read_text(encoding="utf-8")


def test_driver_rejects_a_generator_without_the_interface(driver, tmp_path, monkeypatch):
    (tmp_path / "bad.py").write_text("X = 1\n", encoding="utf-8")
    monkeypatch.setattr(driver, "GENERATORS", tmp_path)
    with pytest.raises(SystemExit, match="OUTPUTS"):
        driver.build_all()


def test_driver_rejects_two_generators_for_one_file(driver, tmp_path, monkeypatch):
    body = "OUTPUTS = {'x.json': lambda: {}}\ndef render(o):\n    return '{}'\n"
    (tmp_path / "a.py").write_text(body, encoding="utf-8")
    (tmp_path / "b.py").write_text(body, encoding="utf-8")
    (tmp_path / "_skipped.py").write_text("raise RuntimeError('never loaded')\n", encoding="utf-8")
    monkeypatch.setattr(driver, "GENERATORS", tmp_path)
    with pytest.raises(SystemExit, match="both generate"):
        driver.build_all()


# --- plan vectors --------------------------------------------------------------------------------------------------

PLAN = _fixture("plan_vectors.json")
SCALE_CASES = PLAN["scale_cases"]
EARTH_R_M = 6_371_008.8  # flightrisk.drone.geo.EARTH_RADIUS_M, restated here.


def _planned(case):
    coordinator = case["expect"].get("coordinator", {})
    return "plan" in coordinator


def test_every_refusal_id_is_listed_and_used():
    listed = set(PLAN["refusal_ids"])
    used = set()
    for case in SCALE_CASES:
        expect = case["expect"]
        if "refusal" in expect:
            used.add(expect["refusal"]["id"])
        elif "refusal" in expect["coordinator"]:
            used.add(expect["coordinator"]["refusal"]["id"])
    for case in PLAN["frame_cases"]:
        if "refusal" in case["expect"]:
            used.add(case["expect"]["refusal"]["id"])
    assert used <= listed
    assert listed - used <= {"coordinator_area_too_narrow"}, "every other refusal id needs a case"


def test_case_ids_are_unique():
    ids = [c["id"] for c in SCALE_CASES] + [c["id"] for c in PLAN["frame_cases"]]
    assert len(ids) == len(set(ids))


def test_room_scale_is_the_fixed_room():
    for n in (1, 2, 3, 4):
        scale = next(c for c in SCALE_CASES if c["id"] == "room_%d" % n)["expect"]["scale"]
        assert scale["area_cm"] == [400, 400]
        assert scale["strip_cm"] == 75
        assert scale["alt_slots_cm"] == [100, 130]
        assert scale["geofence_cm"] == 500
        assert scale["zone_gap_cm"] == 100


def test_field_scales_obey_the_safety_rules():
    seen = 0
    for case in SCALE_CASES:
        expect = case["expect"]
        if "scale" not in expect or case["input"]["environment"] != "field":
            continue
        scale = expect["scale"]
        slots = sorted(scale["alt_slots_cm"])
        assert all(b - a >= 500 for a, b in zip(slots, slots[1:])), case["id"]
        assert len(scale["alt_slots_cm"]) == case["input"]["n_drones"]
        assert scale["geofence_cm"] <= 30000 or "geofence_m" in case["input"]
        assert 0 <= scale["coverage_fraction"] <= 1
        assert len(scale["takeoff_x_cm"]) == case["input"]["n_drones"]
        assert [s["alt_slot_m"] * 100 for s in expect["edge_settings"]] == scale["alt_slots_cm"]
        seen += 1
    assert seen >= 20


def test_planned_lanes_stay_inside_each_zone_and_fence():
    planned = 0
    for case in SCALE_CASES:
        if not _planned(case):
            continue
        scale = case["expect"]["scale"]
        plan = case["expect"]["coordinator"]["plan"]
        assert len(plan["zones"]) == case["input"]["n_drones"]
        assert [z["alt_cm"] for z in plan["zones"]] == scale["alt_slots_cm"] or case["input"]["environment"] == "room"
        for zone in plan["zones"]:
            x = y = 0
            reach = 0
            for lane in zone["lanes"]:
                step = {"forward": (0, 1), "back": (0, -1), "right": (1, 0), "left": (-1, 0)}[lane["direction"]]
                x += step[0] * lane["distance_cm"]
                y += step[1] * lane["distance_cm"]
                reach = max(reach, abs(x), abs(y))
                assert y >= 0 and x >= 0
            assert reach <= scale["geofence_cm"], case["id"]
            assert x <= zone["w_cm"] and y <= zone["h_cm"], case["id"]
        sent = case["expect"]["coordinator"]["assign_messages"]
        for zone in plan["zones"]:
            (message,) = sent[zone["drone_id"]]
            assert message["type"] == "assign_lanes" and message["lanes"] == zone["lanes"]
        planned += 1
    assert planned >= 25


def test_a_plan_the_coordinator_cannot_lay_out_is_recorded_not_dropped():
    odd = [c for c in SCALE_CASES if "scale" in c["expect"] and "refusal" in c["expect"]["coordinator"]]
    assert {c["expect"]["coordinator"]["refusal"]["id"] for c in odd} == {"coordinator_zone_gap_negative"}


def _offset_m(anchor, lat, lon):
    north = math.radians(lat - anchor["lat"]) * EARTH_R_M
    east = math.radians(lon - anchor["lon"]) * EARTH_R_M * math.cos(math.radians(anchor["lat"]))
    return north, east


def test_frame_conversion_matches_spherical_geometry():
    tol = PLAN["tolerances"]
    checked = 0
    for case in PLAN["frame_cases"]:
        if "refusal" in case["expect"] or "lat" not in case["expect"]:
            continue
        anchor = case["input"]["anchor"]
        heading = math.radians(anchor["heading_deg"] % 360.0)
        x, y = case["input"]["x_cm"] / 100.0, case["input"]["y_cm"] / 100.0
        want_north = y * math.cos(heading) - x * math.sin(heading)
        want_east = y * math.sin(heading) + x * math.cos(heading)
        north, east = _offset_m(anchor, case["expect"]["lat"], case["expect"]["lon"])
        assert north == pytest.approx(want_north, abs=1e-6), case["id"]
        assert east == pytest.approx(want_east, abs=1e-6), case["id"]
        assert case["expect"]["back_x_cm"] == pytest.approx(case["input"]["x_cm"], abs=tol["frame_cm"])
        assert case["expect"]["back_y_cm"] == pytest.approx(case["input"]["y_cm"], abs=tol["frame_cm"])
        checked += 1
    assert checked >= 80


def test_frame_conversion_agrees_with_the_existing_geometry_vectors():
    existing = json.loads((ROOT / "tests" / "fixtures" / "plan_geometry_vectors.json").read_text(encoding="utf-8"))
    from flightrisk.drone.geo import PlanAnchor, frame_to_latlon

    for row in existing["frame"]:
        lat, lon = frame_to_latlon(PlanAnchor(**row["anchor"]), row["x_cm"], row["y_cm"])
        assert lat == pytest.approx(row["lat"], abs=1e-9) and lon == pytest.approx(row["lon"], abs=1e-9)


def test_inverse_frame_cases_round_trip():
    tol = PLAN["tolerances"]
    inverse = [c for c in PLAN["frame_cases"] if c["id"].startswith("inverse_")]
    assert inverse
    from flightrisk.drone.geo import PlanAnchor, frame_to_latlon

    for case in inverse:
        anchor = PlanAnchor(**case["input"]["anchor"])
        lat, lon = frame_to_latlon(anchor, case["expect"]["x_cm"], case["expect"]["y_cm"])
        assert lat == pytest.approx(case["input"]["lat"], abs=tol["latlon_deg"])
        assert lon == pytest.approx(case["input"]["lon"], abs=tol["latlon_deg"])


# --- altitude vectors ----------------------------------------------------------------------------------------------

ALT = _fixture("altitude_vectors.json")


def test_altitude_limit_rules():
    for case in ALT["limit_cases"]:
        values, expect = case["input"]["values"], case["expect"]
        if "error" in expect:
            continue
        cap_on = values["regulatory.altitude_cap_on"]
        cap = values["regulatory.altitude_cap_cm"]
        known = values["envelope.max_altitude_cm"]
        if cap_on:
            want = cap if known is None else min(cap, known)
        else:
            assert known is not None, case["id"]
            want = known
        assert expect["limit_cm"] == int(want), case["id"]


def test_cap_cannot_go_off_without_a_known_airframe_maximum():
    case = next(c for c in ALT["limit_cases"] if c["id"] == "limit_cap_off_max_None")
    assert "error" in case["expect"]
    assert all("error" in c["expect"] for c in ALT["limit_cases"]
               if c["id"].startswith(("limit_missing", "limit_cap_on_not_bool", "limit_cap_cm_")))


def test_acknowledgement_accepts_only_the_exact_record():
    ok = {c["id"] for c in ALT["ack_cases"] if c["expect"]["problem"] is None}
    assert ok == {"ack_ok", "ack_ok_fraction", "ack_ok_plus_zero", "ack_ok_five_min_ahead", "ack_ok_almost_24h_old",
                  "ack_by_other_role"}
    for case in ALT["ack_cases"]:
        if case["expect"]["problem"] is not None:
            assert case["expect"]["problem"].strip()


# --- failsafe vectors ----------------------------------------------------------------------------------------------

FAILSAFE = _fixture("failsafe_vectors.json")["cases"]
PASSING = {"ap46_ok_edge", "ap46_ok_no_edge", "ap47_ok_edge", "ap47_ok_no_edge", "px4_ok_edge", "px4_ok_no_edge",
           "ap46_batt_low_mah_only", "ap47_batt_low_mah_only", "ap46_return_at_current_height",
           "ap47_return_at_current_height", "px4_dl_loss_land", "ap47_both_names_new_wins",
           "ap47_old_return_only_with_alt_frame", "ap47_old_return_without_alt_frame"}


def test_failsafe_passes_exactly_the_safe_vehicles():
    for case in FAILSAFE:
        assert (case["expect"]["problems"] == []) == (case["id"] in PASSING), case["id"]


def test_failsafe_covers_both_arducopter_names_and_px4():
    ids = {c["id"] for c in FAILSAFE}
    assert {"ap46_sysid_mismatch", "ap47_sysid_mismatch", "px4_sysid_mismatch", "ap47_alt_frame_sea_level",
            "autopilot_unknown"} <= ids
    for case in FAILSAFE:
        params = case["input"]["params"]
        if case["id"].startswith("ap46_"):
            assert not {"RTL_ALT_M", "MAV_SYSID", "FENCE_ALT_MAX_TP"} & set(params)
        if case["id"].startswith("ap47_") and "both_names" not in case["id"] and "old_return" not in case["id"]:
            assert not {"RTL_ALT", "SYSID_THISMAV"} & set(params)


def test_failsafe_fence_radius_arithmetic():
    ok = next(c for c in FAILSAFE if c["id"] == "ap47_ok_edge")["input"]
    assert ok["params"]["FENCE_RADIUS"] >= math.sqrt(2) * ok["geofence_cm"] / 100.0 + 5.0
    exact = next(c for c in FAILSAFE if c["id"] == "ap47_fence_radius_exact")
    assert exact["input"]["params"]["FENCE_RADIUS"] < math.sqrt(2) * 30 + 5.0
    assert exact["expect"]["problems"]
