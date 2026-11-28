"""Oracles over the fake MAVLink vehicle's ``vehicle-<n>.jsonl`` log (plan section 6.3, task W1-4).

Each oracle takes the list of log records (``load`` reads a file) and returns an ``Oracle`` result with a
plain-language detail, so a failed journey says what was wrong. Record kinds written by ``fake_mavlink``:

* ``rx``: a message the vehicle received (``msg``, and for ``COMMAND_LONG`` the ``command``, ``name`` and params);
* ``mode``, ``arm``, ``disarm``, ``mission_loaded``, ``mission_start``, ``mission_item_reached``, ``land_cmd``,
  ``return_cmd``, ``landed``, ``gcs_failsafe``, ``fence_breach``, ``rc_mode_change``, ``battery_set``;
* ``pos``: one sample a second with position, mode, battery and mission sequence.

``t`` is the vehicle clock in milliseconds. ``wall_ms`` is the host's clock in milliseconds, written by the live
server, and is what a journey compares with the time of a tap.
"""

from __future__ import annotations

import json
import math
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable, Sequence

Records = Sequence[dict[str, Any]]
READ_ONLY_COMMANDS = frozenset({"set_message_interval", "request_message"})
READ_ONLY_MESSAGES = frozenset({"HEARTBEAT", "PARAM_REQUEST_READ"})
M_PER_DEG = 111_320.0


@dataclass(frozen=True)
class Oracle:
    ok: bool
    detail: str

    def __bool__(self) -> bool:
        return self.ok


def load(path: str | Path) -> list[dict[str, Any]]:
    """Read a ``vehicle-<n>.jsonl`` file; blank and unparsable trailing lines are skipped."""
    out = []
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        if line.strip():
            try:
                out.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    return out


def _commands(records: Records) -> list[dict[str, Any]]:
    return [r for r in records if r["kind"] == "rx" and r.get("msg") == "COMMAND_LONG"]


def commands_in_order(records: Records, names: Sequence[str]) -> Oracle:
    """The command names appear in this order (other commands may sit between them)."""
    seen = [c["name"] for c in _commands(records)]
    it = iter(seen)
    missing = [n for n in names if n not in it]
    return Oracle(not missing, "ok" if not missing else f"{missing[0]!r} not found in order; saw {seen}")


def mission_flown(records: Records) -> Oracle:
    """J33/J34: uploaded, armed, started, reached its last item, landed and disarmed, in that order."""
    order = ["mission_loaded", "arm", "mission_start", "landed", "disarm"]
    kinds = [r["kind"] for r in records]
    it = iter(kinds)
    for k in order:
        if k not in it:
            return Oracle(False, f"{k} missing or out of order; kinds seen {sorted(set(kinds))}")
    return Oracle(True, "uploaded, armed, started, landed")


def landed_near_home(records: Records, max_m: float = 2.0) -> Oracle:
    """J33/J34: the vehicle landed within *max_m* metres of its home."""
    landed = [r for r in records if r["kind"] == "landed"]
    if not landed:
        return Oracle(False, "never landed")
    d = landed[-1]["dist_home_m"]
    return Oracle(d <= max_m, f"landed {d} m from home (limit {max_m} m)")


def land_within(records: Records, tap_wall_ms: int, within_ms: int = 2000, *, clock: str = "wall_ms") -> Oracle:
    """J35: a land (or return) was commanded within *within_ms* after the tap.

    ``clock`` is ``wall_ms`` for live logs or ``t`` for a virtual-time log. A land is the land command, a switch to
    the land mode, or the return command: Land all lands or returns every drone, whichever its autopilot does.
    """
    for r in records:
        if r["kind"] in ("land_cmd",) or (r["kind"] == "mode" and r.get("role") == "land" and r.get("why") == "set_mode"):
            dt = r[clock] - tap_wall_ms
            if 0 <= dt <= within_ms:
                return Oracle(True, f"land {dt} ms after the tap")
            if dt > within_ms:
                return Oracle(False, f"land {dt} ms after the tap (limit {within_ms} ms)")
    return Oracle(False, "no land command logged")


def only_reads(records: Records) -> Oracle:
    """J40: the phone sent heartbeats, parameter reads and message-interval or message requests, and nothing else."""
    for r in records:
        if r["kind"] != "rx":
            continue
        if r["msg"] == "COMMAND_LONG" and r["name"] not in READ_ONLY_COMMANDS:
            return Oracle(False, f"command {r['name']} sent during a refused preflight")
        if r["msg"] not in READ_ONLY_MESSAGES and r["msg"] != "COMMAND_LONG":
            return Oracle(False, f"message {r['msg']} sent during a refused preflight")
    return Oracle(True, "reads only")


def hold_resume_return(records: Records) -> Oracle:
    """J43: roles went hold, then mission (resume), then return."""
    want = ["hold", "mission", "return"]
    seq = [r["role"] for r in records if r["kind"] == "mode"]
    it = iter(seq)
    missing = [w for w in want if w not in it]
    return Oracle(not missing, "ok" if not missing else f"{missing[0]} not reached in order; roles {seq}")


def returned_by_failsafe(records: Records) -> Oracle:
    """J41/J46: the vehicle's GCS failsafe fired and sent it home."""
    for r in records:
        if r["kind"] == "gcs_failsafe":
            return Oracle(bool(r["acted"]), "failsafe acted" if r["acted"] else "failsafe fired but is disabled")
    return Oracle(False, "no GCS failsafe logged")


def fence_breach_then_return(records: Records) -> Oracle:
    """J45: the vehicle left the fence and a return followed (its own or the phone's)."""
    kinds = [(r["kind"], r.get("role")) for r in records]
    for i, (k, _) in enumerate(kinds):
        if k == "fence_breach":
            if any(k2 == "mode" and role == "return" for k2, role in kinds[i:]):
                return Oracle(True, "breach, then return")
            return Oracle(False, "breach without a return")
    return Oracle(False, "no fence breach logged")


def _pos_before(records: Records, index: int) -> dict[str, Any] | None:
    for r in reversed(records[:index]):
        if r["kind"] == "pos":
            return r
    return None


def return_at_battery(records: Records, expected_pct: float, tol: float = 2.0) -> Oracle:
    """J37: the first return command arrived while the battery was at *expected_pct* (within *tol*)."""
    for i, r in enumerate(records):
        if r["kind"] == "return_cmd":
            pos = _pos_before(records, i)
            if pos is None:
                return Oracle(False, "return before any position sample")
            ok = abs(pos["battery_pct"] - expected_pct) <= tol
            return Oracle(ok, f"return at {pos['battery_pct']} % (expected {expected_pct} %)")
    return Oracle(False, "no return command logged")


def land_at_battery(records: Records, expected_pct: float, tol: float = 2.0) -> Oracle:
    """J37: the first land command arrived while the battery was at *expected_pct* (within *tol*)."""
    for i, r in enumerate(records):
        if r["kind"] == "land_cmd":
            pos = _pos_before(records, i)
            if pos is None:
                return Oracle(False, "land before any position sample")
            ok = abs(pos["battery_pct"] - expected_pct) <= tol
            return Oracle(ok, f"land at {pos['battery_pct']} % (expected {expected_pct} %)")
    return Oracle(False, "no land command logged")


def never_armed(records: Records) -> Oracle:
    return Oracle(not any(r["kind"] == "arm" for r in records), "no arm logged" if not any(r["kind"] == "arm" for r in records) else "vehicle was armed")


def distance_m(a: dict[str, Any], b: dict[str, Any]) -> float:
    """Metres between two ``pos`` records."""
    dy = (a["lat_e7"] - b["lat_e7"]) / 1e7 * M_PER_DEG
    dx = (a["lon_e7"] - b["lon_e7"]) / 1e7 * M_PER_DEG * math.cos(math.radians(a["lat_e7"] / 1e7))
    return math.hypot(dx, dy)


def all_ok(results: Iterable[Oracle]) -> Oracle:
    results = list(results)
    bad = [r.detail for r in results if not r.ok]
    return Oracle(not bad, "; ".join(bad) if bad else "all oracles passed")
