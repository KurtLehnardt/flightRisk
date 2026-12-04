#!/usr/bin/env python3
"""Lane planner and plan-frame vectors for the phone mission core (plan sections 2.3 and 2.8).

Writes ``tests/fixtures/mission_core/plan_vectors.json`` from the Python reference: ``scale_for`` (room and field),
a real ``FleetCoordinator.plan()`` run over dummy links with the resulting scale, ``FleetScale.edge_settings``,
and the plan-frame conversions ``frame_to_latlon`` and ``latlon_to_frame``.

Every case is ``{"id", "input", "expect"}``. A refused input has ``expect.refusal`` with a stable ``id`` (derived from
the Python ``ValueError`` text by ``REFUSAL_IDS``) and the Python ``message``; the phone words refusals itself, so
only the id and the numbers in the message are contractual. Floats are rounded to 12 significant digits (cm fields to 6 decimals, which also removes the sign of zero) so the file is
byte-identical across platforms; the Kotlin and Swift ports compare with the tolerance named in ``tolerances``.

Interface for ``scripts/make_mission_core_vectors.py``: ``OUTPUTS`` and ``render``. Run with ``--check`` or ``--write``.
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
OUT_DIR = ROOT / "tests" / "fixtures" / "mission_core"
GENERATOR = "scripts/mission_vectors/plan.py"

from flightrisk.drone.coordinator import FleetCoordinator  # noqa: E402
from flightrisk.drone.fleet_scale import scale_for  # noqa: E402
from flightrisk.drone.geo import PlanAnchor, frame_to_latlon, latlon_to_frame  # noqa: E402

#: Stable refusal ids, matched against the Python message in order. The first match wins.
REFUSAL_IDS = (
    ("environment_unknown", r"^environment must be one of"),
    ("drones_not_positive", r"^n_drones must be a positive integer"),
    ("room_takes_no_options", r"^the room scale is fixed"),
    ("camera_values_missing", r"^a camera given as values needs"),
    ("camera_hfov_invalid", r"^hfov_deg must be"),
    ("camera_pixels_invalid", r"^(width_px|height_px) must be"),
    ("area_side_too_large", r"^area sides must be at most"),
    ("area_not_positive", r"^area (width|depth) must be a positive"),
    ("overlap_out_of_range", r"^overlap must be in"),
    ("zone_gap_invalid", r"^zone_gap_m must be 0 or more"),
    ("slots_missing", r"^alt_slots_m must name at least one slot"),
    ("slots_fewer_than_drones", r"drones need \d+ altitude slots"),
    ("slot_not_positive", r"^altitude slot must be a positive"),
    ("slot_out_of_range", r"^altitude slot .* is outside"),
    ("slots_too_close", r"^altitude slots must be at least"),
    ("lane_spacing_too_small", r"^lane spacing .* is below"),
    ("area_too_narrow", r"^area width .* is too narrow"),
    ("geofence_not_positive", r"^geofence must be a positive"),
    ("geofence_smaller_than_lanes", r"^geofence .* is smaller than a drone's lanes"),
    ("geofence_above_limit", r"^geofence .* is above the"),
)

#: Refusals of the coordinator itself, for a scale it cannot lay out.
COORDINATOR_REFUSAL_IDS = (
    ("coordinator_zone_gap_negative", r"^zone_gap_cm must not be negative"),
    ("coordinator_area_too_narrow", r"^area width .* is too narrow"),
)

TOLERANCES = {"cm": 1e-6, "latlon_deg": 1e-9, "frame_cm": 1e-4}


def _refusal(message: str) -> dict:
    for rid, pattern in REFUSAL_IDS + COORDINATOR_REFUSAL_IDS:
        if re.search(pattern, message):
            return {"id": rid, "message": message}
    raise AssertionError("no refusal id for %r; add one to REFUSAL_IDS" % message)


class _Link:
    """A dummy edge link that records what the coordinator sends."""

    def __init__(self) -> None:
        self.on_message = None
        self.sent: list[dict] = []

    def send(self, msg: dict) -> None:
        self.sent.append(json.loads(json.dumps(msg)))


def _plan_with_coordinator(scale, n: int) -> dict:
    links = {"d%d" % (i + 1): _Link() for i in range(n)}
    try:
        coordinator = FleetCoordinator(
            links, min_battery=30.0, clock=lambda: 0.0, retask_wait_s=0.0, **scale.coordinator_kwargs()
        )
        plan = coordinator.plan()
    except ValueError as exc:
        return {"refusal": _refusal(str(exc))}
    return {
        "plan": json.loads(json.dumps(plan.to_dict())),
        "assign_messages": {drone: link.sent for drone, link in links.items()},
    }


def _scale_case(case_id: str, environment: str, n: int, camera: dict | None = None, **options) -> dict:
    """One ``scale_for`` input and, when it is accepted, the coordinator's plan on that scale."""
    given = dict(camera or {})
    args = dict(options)
    if "area_m" in args:
        args["area_m"] = tuple(args["area_m"])
    entry_input: dict = {"environment": environment, "n_drones": n}
    entry_input.update(options)
    if camera is not None:
        entry_input["camera"] = camera
    try:
        scale = scale_for(environment, n, **given, **args)
    except ValueError as exc:
        return {"id": case_id, "input": entry_input, "expect": {"refusal": _refusal(str(exc))}}
    expect = {"scale": json.loads(json.dumps(dataclasses.asdict(scale))), "edge_settings": scale.edge_settings(n)}
    expect.update({"coordinator": _plan_with_coordinator(scale, n)})
    return {"id": case_id, "input": entry_input, "expect": expect}


def _scale_cases() -> list[dict]:
    cases = []
    for n in (1, 2, 3, 4):
        cases.append(_scale_case("room_%d" % n, "room", n))
    cases.append(_scale_case("room_camera_ignored", "room", 2, camera={"hfov_deg": 90.0, "width_px": 1920, "height_px": 1080}))
    slots = {1: [10.0], 2: [10.0, 15.0], 3: [10.0, 15.0, 20.0], 4: [10.0, 15.0, 20.0, 25.0]}
    for n in (1, 2, 3, 4):
        cases.append(_scale_case("field_%d_default_area" % n, "field", n, alt_slots_m=slots[n]))
    cases.append(_scale_case("field_default_slots_2", "field", 2))
    for n, area in ((1, (30.0, 40.0)), (2, (80.0, 50.0)), (3, (120.0, 90.0)), (4, (200.0, 100.0)), (2, (500.0, 500.0)),
                    (1, (5.0, 100.0)), (3, (45.5, 33.3))):
        cases.append(_scale_case("field_%d_area_%gx%g" % (n, area[0], area[1]), "field", n, area_m=list(area),
                                 alt_slots_m=slots[n]))
    cameras = {
        "pi3": {"hfov_deg": 66.0, "width_px": 4608, "height_px": 2592},
        "wide90": {"hfov_deg": 90.0, "width_px": 1920, "height_px": 1080},
        "narrow40": {"hfov_deg": 40.0, "width_px": 3840, "height_px": 2160},
        "ultrawide120": {"hfov_deg": 120.0, "width_px": 1280, "height_px": 720},
    }
    for name, cam in cameras.items():
        cases.append(_scale_case("field_2_camera_%s" % name, "field", 2, camera=cam, area_m=[100.0, 60.0],
                                 alt_slots_m=slots[2]))
    for overlap in (0.0, 0.1, 0.3, 0.5, 0.8):
        cases.append(_scale_case("field_2_overlap_%g" % overlap, "field", 2, overlap=overlap, area_m=[90.0, 70.0],
                                 alt_slots_m=slots[2]))
    cases.append(_scale_case("field_3_zone_gap", "field", 3, zone_gap_m=4.0, area_m=[100.0, 60.0], alt_slots_m=slots[3]))
    cases.append(_scale_case("field_2_geofence_given", "field", 2, geofence_m=120.0, area_m=[60.0, 60.0],
                             alt_slots_m=slots[2]))
    cases.append(_scale_case("field_1_one_centre_lane", "field", 1, area_m=[8.0, 40.0], alt_slots_m=slots[1]))
    cases.append(_scale_case("field_2_high_slots", "field", 2, alt_slots_m=[40.0, 45.0], area_m=[80.0, 80.0]))
    cases.append(_scale_case("field_2_slots_unordered", "field", 2, alt_slots_m=[20.0, 10.0], area_m=[80.0, 80.0]))
    # Refusals of scale_for and field_scale, one per refusal id.
    cam = cameras["pi3"]
    refused = [
        ("refuse_environment", ("indoor", 1), {}),
        ("refuse_drones_zero", ("field", 0), {}),
        ("refuse_room_options", ("room", 1), {"area_m": [50.0, 50.0]}),
        ("refuse_camera_partial", ("field", 1), {"camera": {"hfov_deg": 66.0}}),
        ("refuse_camera_hfov", ("field", 1), {"camera": {"hfov_deg": 180.0, "width_px": 100, "height_px": 100}}),
        ("refuse_camera_pixels", ("field", 1), {"camera": {"hfov_deg": 66.0, "width_px": 0, "height_px": 100}}),
        ("refuse_area_too_large", ("field", 1), {"area_m": [501.0, 10.0], "alt_slots_m": [10.0]}),
        ("refuse_area_not_positive", ("field", 1), {"area_m": [0.0, 10.0], "alt_slots_m": [10.0]}),
        ("refuse_overlap", ("field", 1), {"overlap": 1.0, "alt_slots_m": [10.0]}),
        ("refuse_zone_gap", ("field", 1), {"zone_gap_m": -1.0, "alt_slots_m": [10.0]}),
        ("refuse_slots_empty", ("field", 1), {"alt_slots_m": []}),
        ("refuse_slots_fewer", ("field", 3), {"alt_slots_m": [10.0, 15.0]}),
        ("refuse_slot_not_positive", ("field", 1), {"alt_slots_m": [0.0]}),
        ("refuse_slot_out_of_range", ("field", 1), {"alt_slots_m": [200.0]}),
        ("refuse_slots_close", ("field", 2), {"alt_slots_m": [10.0, 12.0]}),
        ("refuse_lane_spacing", ("field", 1), {"camera": {"hfov_deg": 5.0, "width_px": 4608, "height_px": 2592},
                                               "alt_slots_m": [10.0]}),
        ("refuse_area_narrow", ("field", 4), {"area_m": [0.5, 50.0], "alt_slots_m": slots[4]}),
        ("refuse_geofence_not_positive", ("field", 1), {"geofence_m": 0.0, "alt_slots_m": [10.0]}),
        ("refuse_geofence_small", ("field", 1), {"geofence_m": 5.0, "area_m": [60.0, 60.0], "alt_slots_m": [10.0]}),
        ("field_1_geofence_400", ("field", 1), {"geofence_m": 400.0, "area_m": [60.0, 60.0], "alt_slots_m": [10.0]}),
    ]
    for case_id, (environment, n), options in refused:
        cases.append(_scale_case(case_id, environment, n, **options))
    del cam
    return cases


def _frame_cases() -> list[dict]:
    anchors = [
        (40.6894, -111.731, 0.0), (40.6894, -111.731, 90.0), (40.6894, -111.731, 45.0), (40.6894, -111.731, 200.5),
        (-33.8688, 151.2093, 270.0), (0.0, 0.0, 0.0), (64.1466, -21.9426, 359.0), (-45.0, 170.0, 725.0),
        (84.9, 10.0, 30.0), (51.5, -179.9, 123.0),
    ]
    points = [(0, 0), (100, 0), (0, 100), (-250, 400), (1234.5, -987.6), (5000, 5000), (-20000, 15000), (0.5, 0.25)]
    cases = []
    for a, (lat, lon, heading) in enumerate(anchors):
        anchor = PlanAnchor(lat, lon, heading)
        for p, (x, y) in enumerate(points):
            la, lo = frame_to_latlon(anchor, x, y)
            bx, by = latlon_to_frame(anchor, la, lo)
            cases.append({
                "id": "frame_a%d_p%d" % (a, p),
                "input": {"anchor": anchor.to_dict(), "x_cm": x, "y_cm": y},
                "expect": {"lat": la, "lon": lo, "back_x_cm": bx, "back_y_cm": by},
            })
    for a, (lat, lon, heading) in enumerate(anchors[:4]):
        anchor = PlanAnchor(lat, lon, heading)
        for p, (dn, de) in enumerate(((0.0, 0.0), (0.0001, 0.0), (0.0, 0.0001), (-0.0005, 0.0003))):
            x, y = latlon_to_frame(anchor, lat + dn, lon + de)
            cases.append({
                "id": "inverse_a%d_p%d" % (a, p),
                "input": {"anchor": anchor.to_dict(), "lat": lat + dn, "lon": lon + de},
                "expect": {"x_cm": x, "y_cm": y},
            })
    for case_id, anchor in (("anchor_lat_high", {"lat": 90.0, "lon": 0.0}), ("anchor_lat_low", {"lat": -86.0, "lon": 0.0}),
                            ("anchor_lon_high", {"lat": 0.0, "lon": 181.0}),
                            ("anchor_heading_nan", {"lat": 0.0, "lon": 0.0, "heading_deg": float("nan")})):
        try:
            PlanAnchor(**anchor)
        except ValueError as exc:
            shown = {k: (None if v != v else v) for k, v in anchor.items()}
            cases.append({"id": "refuse_" + case_id, "input": {"anchor": shown, "x_cm": 0, "y_cm": 0},
                          "expect": {"refusal": {"id": "anchor_invalid", "message": str(exc)}}})
    return cases


def build() -> dict:
    return {
        "_comment": "Generated by %s from the Python reference (fleet_scale, FleetCoordinator.plan, geo). "
                    "Do not edit by hand." % GENERATOR,
        "tolerances": TOLERANCES,
        "refusal_ids": [rid for rid, _ in REFUSAL_IDS + COORDINATOR_REFUSAL_IDS] + ["anchor_invalid"],
        "scale_cases": _scale_cases(),
        "frame_cases": _frame_cases(),
    }


OUTPUTS = {"plan_vectors.json": build}


def _stable(value, key=""):
    """Round every float so the file is byte-identical across platforms.

    The last one or two bits of a float produced by trigonometric or power functions differ between libm builds
    (macOS, glibc, the Windows runtime), so the shortest round-trip form is not byte-identical across platforms.
    Latitudes and longitudes keep 12 decimal places (about 1e-7 m), which matters because the geometry test checks
    them to 1e-6 m; every other float keeps 12 significant digits. Both are far finer than ``TOLERANCES``.
    """
    if isinstance(value, float):
        if value != value or value in (float("inf"), float("-inf")):
            return value
        if key in ("lat", "lon"):
            return round(value, 12) + 0.0
        if key.endswith("_cm"):
            # Round-trip residuals (back_x_cm, or a coordinate that is exactly zero) are cancellation noise of 1e-15 to
            # 1e-8 that differs by platform in every digit, and the sign of a zero differs too. Fix them to 1e-6 cm.
            return round(value, 6) + 0.0
        return float("%.12g" % value) + 0.0
    if isinstance(value, dict):
        return {k: _stable(v, k) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_stable(v, key) for v in value]
    return value


def render(obj: dict) -> str:
    return json.dumps(_stable(obj), indent=1, ensure_ascii=True, allow_nan=False) + "\n"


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
