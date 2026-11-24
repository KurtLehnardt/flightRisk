"""The autopilot margins are read from the parameter registry (A3.6 step S19).

Each margin of ``flightrisk/drone/autopilot.py`` must equal the generic multirotor default of its
registry row, converted from centimetres to metres, and a changed registry value must change the
derived margin, so the module derives its margins instead of keeping a copy that only happens to
match. The fence margin and its consumer live in ``flightrisk/drone/autopilot_fence.py`` and stay
importable from ``autopilot``. The changed values go into a patched copy of the table in a separate
interpreter; the real table is never edited.
"""

from __future__ import annotations

import json
import math
import subprocess
import sys
from pathlib import Path

import pytest

from flightrisk.drone import autopilot, autopilot_fence
from flightrisk.params import table as registry

ROOT = Path(__file__).resolve().parent.parent
GENERIC = registry.G

_BY_ID = {spec.id: spec for spec in registry.TABLE}

# (public constant, registry row, today's value in metres)
MARGINS = [
    ("FENCE_MARGIN_M", "envelope.autopilot_fence_margin_cm", 5.0),
    ("MAX_FENCE_ALT_M", "regulatory.altitude_cap_cm", 120.0),
    ("MIN_OA_MARGIN_M", "avoid.autopilot_min_margin_cm", 2.0),
    ("MIN_OA_LOOKAHEAD_M", "avoid.autopilot_min_lookahead_cm", 5.0),
]


def _same(actual, expected) -> bool:
    return actual == expected and type(actual) is type(expected)


@pytest.mark.parametrize("name, param_id, today", MARGINS)
def test_margin_equals_its_registry_value_in_metres(name, param_id, today):
    assert _same(getattr(autopilot, name), _BY_ID[param_id].defaults[GENERIC] / 100.0)
    assert _same(getattr(autopilot, name), today)


def test_fence_margin_is_the_fence_module_value_and_still_exported():
    assert autopilot.FENCE_MARGIN_M is autopilot_fence.FENCE_MARGIN_M
    assert "FENCE_MARGIN_M" in autopilot.__all__


def test_satellite_minimum_has_no_row_and_keeps_its_value():
    assert _same(autopilot.DEFAULT_MIN_SATELLITES, 8)


def test_unknown_row_is_refused():
    with pytest.raises(KeyError):
        autopilot._registry_default("no.such_row")
    with pytest.raises(KeyError):
        autopilot_fence._registry_row("no.such_row")


@pytest.mark.parametrize("geofence_cm", [0, 500, 1000, 2500.5])
def test_fence_needed_is_the_geofence_corner_plus_the_margin(geofence_cm):
    expected = math.sqrt(2) * geofence_cm / 100.0 + autopilot_fence.FENCE_MARGIN_M
    assert autopilot_fence.fence_needed_m(geofence_cm) == expected


def test_no_geofence_needs_no_fence():
    assert autopilot_fence.fence_needed_m(None) is None


def _hor_problems(hor_m: float) -> list[str]:
    params = {"GF_MAX_HOR_DIST": hor_m}
    problems = autopilot.failsafe_problems(autopilot.PX4, params.get, geofence_cm=1000, sysid=None)
    return [p for p in problems if p.startswith("GF_MAX_HOR_DIST")]


def test_failsafe_check_uses_the_fence_module_margin(monkeypatch):
    needed = autopilot_fence.fence_needed_m(1000)
    assert _hor_problems(needed - 0.1)
    assert not _hor_problems(needed)
    monkeypatch.setattr(autopilot_fence, "FENCE_MARGIN_M", autopilot_fence.FENCE_MARGIN_M + 10.0)
    assert _hor_problems(needed)


_PATCHED_IMPORT = """
import dataclasses, json, sys
from flightrisk.params import table as registry
changes = json.loads(sys.argv[1])
registry.TABLE = tuple(
    dataclasses.replace(spec, defaults={**spec.defaults, registry.G: changes[spec.id]})
    if spec.id in changes else spec
    for spec in registry.TABLE
)
from flightrisk.drone import autopilot
print(json.dumps({name: getattr(autopilot, name) for name in sys.argv[2:]}))
"""


def test_changed_registry_values_change_the_derived_margins():
    changes = {param_id: _BY_ID[param_id].defaults[GENERIC] + 100 for _, param_id, _ in MARGINS}
    names = [name for name, _, _ in MARGINS]
    out = subprocess.run(
        [sys.executable, "-c", _PATCHED_IMPORT, json.dumps(changes), *names],
        cwd=ROOT, capture_output=True, text=True, check=True, timeout=60,
    )
    derived = json.loads(out.stdout)
    for name, param_id, today in MARGINS:
        assert derived[name] == changes[param_id] / 100.0 == today + 1.0, name
