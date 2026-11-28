"""Spec-by-example cases of the phone mission core (task W1-3).

The hand-authored files in ``tests/fixtures/mission_core/`` are the only specification of the phone-only
mission rules (``docs/design/phone-mission/spec.md``): ``rules.json``, ``mission_scenarios.json``,
``gcs_failsafe_cases.json``, ``tello_scenarios.json`` and ``log_vectors.json``. Kotlin (``mobile/mission``)
and Swift (``ios/FlightRiskGround``) run the same cases.

These tests check three things:

* the schema of every file;
* rule coverage: every case cites at least one rule of ``rules.json``, and every rule has at least two cases;
* consistency: a small Python reference of the reducer, the preflight checks, the Tello guards and the log
  writer, written from the spec, replays every case and must produce the expected output. A case that the
  reference cannot reproduce is a contradiction in the spec, so it fails here before either app sees it.

The reference is test code, never shipped. When it and a case disagree, the spec decides which one is wrong.
"""

from __future__ import annotations

import copy
import json
import re
from dataclasses import dataclass, field
from itertools import pairwise
from pathlib import Path
from typing import Any

import pytest

ROOT = Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "tests" / "fixtures" / "mission_core"
SPEC = ROOT / "docs" / "design" / "phone-mission" / "spec.md"


def _fixture(name: str) -> dict:
    return json.loads((FIXTURES / name).read_text(encoding="utf-8"))


RULES = _fixture("rules.json")
SCENARIOS = _fixture("mission_scenarios.json")
GCS = _fixture("gcs_failsafe_cases.json")
TELLO = _fixture("tello_scenarios.json")
LOGS = _fixture("log_vectors.json")

RULE_IDS = [rule["id"] for rule in RULES["rules"]]

# ---------------------------------------------------------------------------------------------------------------------
# Reference reducer (spec.md section 4)
# ---------------------------------------------------------------------------------------------------------------------

MISSION_STATES = ("IDLE", "PLANNED", "CHECKING", "READY", "FLYING", "RETURNING", "DONE", "LANDING_ALL")
DRONE_STATES = (
    "LINKED", "CHECK_FAILED", "READY", "TAKING_OFF", "CLIMBING", "LANE", "HOLDING", "RETURNING", "LANDING",
    "LANDED", "LOST", "EXTERNAL",
)
#: On the ground before this mission's takeoff.
GROUND = frozenset({"LINKED", "READY", "CHECK_FAILED"})
#: Flying under the phone's mission control: return decisions apply here.
CONTROLLED = frozenset({"TAKING_OFF", "CLIMBING", "LANE", "HOLDING"})
#: Under mission control and known to be in the air: the stale-battery rule applies here (R5).
AIRBORNE_CONTROLLED = frozenset({"CLIMBING", "LANE", "HOLDING"})
#: Land decisions apply here.
LAND_RULES = CONTROLLED | {"RETURNING"}
#: An autopilot mode change the phone did not command is judged here (R8).
MODE_JUDGED = LAND_RULES | {"LANDING"}
#: A drone in one of these states that reports on-ground and disarmed has landed.
TOUCHDOWN = frozenset({"CLIMBING", "LANE", "HOLDING", "RETURNING", "LANDING", "EXTERNAL"})
#: In the air, or possibly in the air.
IN_FLIGHT = TOUCHDOWN | {"TAKING_OFF"}

EVENT_TYPES = (
    "LinkUp", "LinkDown", "Plan", "Check", "PreflightResult", "Fly", "EndAll", "LandAll", "LandOne", "Resume",
    "MatchAlert", "NotThem", "Found", "Telemetry", "CommandResult", "Tick", "AppStop",
)
COMMAND_NAMES = (
    "RunPreflight", "Upload", "Lanes", "Takeoff", "StartLanes", "Hold", "Resume", "ReturnHome", "Land", "Log",
)
RESULT_COMMANDS = ("upload", "lanes", "takeoff", "start_lanes", "hold", "resume", "return_home", "land")
OUTCOMES = ("ok", "refused", "timeout")
SNAPSHOT_KEYS = (
    "airborne", "armed", "x_cm", "y_cm", "alt_cm", "battery_pct", "battery_at_ms", "mode", "commanded",
    "mission_item", "lat_e7", "lon_e7",
)
PLAN_KEYS = ("mission", "takeoff_stagger_ms", "cap_ack", "drones")
PLAN_DRONE_KEYS = (
    "id", "kind", "slot_cm", "ceiling_cm", "home_x_cm", "home_y_cm", "geofence_cm", "fence_margin_cm", "floor_pct",
    "critical_pct", "battery_stale_ms", "lane_items", "rtl_item",
)
STEP_KEYS = frozenset({"t", "event", "commands", "logs", "mission", "drones", "land_all_enabled", "cap_ack"})
RETURN_CAUSES = ("battery", "battery_stale", "fence", "lanes_done", "end", "found")
LAND_CAUSES = (
    "land_all", "operator", "critical", "altitude", "fence", "link", "takeoff_failed", "lanes_failed",
    "return_failed", "app_stop",
)
TELLO_LAND_REPEAT_MS = 1000


@dataclass
class Drone:
    id: str
    kind: str
    link: bool = True
    control: bool = True
    state: str = "LINKED"
    arg: Any = None
    prior: tuple | None = None
    snap: dict = field(default_factory=lambda: {key: None for key in SNAPSHOT_KEYS})
    plan: dict | None = None
    uploaded: bool = False
    takeoff_sent: bool = False
    awaiting: bool = False
    resume_to: tuple | None = None
    resume_pending: bool = False
    last_land_ms: int | None = None

    def label(self) -> str:
        return self.state if self.arg is None else f"{self.state}({self.arg})"


class RefMission:
    """The reducer of spec.md section 4: ``step(event, now_ms)`` returns the commands, in order."""

    def __init__(self) -> None:
        self.state = "IDLE"
        self.plan: dict | None = None
        self.drones: dict[str, Drone] = {}
        self.mark = False
        self.cap_ack = False
        self.last_takeoff_ms: int | None = None
        self.out: list[dict] = []
        self.now = 0

    # -- helpers ------------------------------------------------------------------------------------------------------

    def _cmd(self, name: str, drone: str | None = None, **fields: Any) -> None:
        command: dict[str, Any] = {"cmd": name}
        if drone is not None:
            command["id"] = drone
        command.update(fields)
        self.out.append(command)

    def _log(self, kind: str, drone: str | None, data: dict) -> None:
        self.out.append({"cmd": "Log", "kind": kind, "drone": drone, "data": data})

    def _plan_drones(self) -> list[Drone]:
        if self.plan is None:
            return []
        return [self.drones[d["id"]] for d in self.plan["drones"]]

    def _in_plan(self, drone: Drone) -> bool:
        return drone.plan is not None

    def _set(self, drone: Drone, state: str, arg: Any = None) -> None:
        drone.state, drone.arg = state, arg

    def _land(self, drone: Drone, cause: str) -> None:
        """A land decision: Land now, and LANDING (or LANDING as the state a lost drone comes back to)."""
        self._cmd("Land", drone.id, cause=cause)
        drone.last_land_ms = self.now
        drone.resume_to = None
        if drone.state == "LOST":
            drone.prior = ("LANDING", cause)
        else:
            self._set(drone, "LANDING", cause)
        self._log("land", drone.id, {"cause": cause})

    def _return(self, drone: Drone, cause: str) -> None:
        self._cmd("ReturnHome", drone.id, cause=cause)
        drone.resume_to = None
        self._set(drone, "RETURNING", cause)
        self._log("return", drone.id, {"cause": cause})

    def _lane_state(self, drone: Drone, item: int) -> tuple | None:
        plan = drone.plan
        if plan["rtl_item"] is not None and item >= plan["rtl_item"]:
            return ("RETURNING", "lanes_done")
        lane = None
        for index, start in enumerate(plan["lane_items"]):
            if item >= start:
                lane = index
        return ("CLIMBING", None) if lane is None else ("LANE", lane)

    def _fence_breach(self, drone: Drone) -> bool:
        snap, plan = drone.snap, drone.plan
        if snap["x_cm"] is None or snap["y_cm"] is None:
            return False
        reach = plan["geofence_cm"] + plan["fence_margin_cm"]
        return abs(snap["x_cm"] - plan["home_x_cm"]) > reach or abs(snap["y_cm"] - plan["home_y_cm"]) > reach

    def _battery_stale(self, drone: Drone) -> bool:
        limit = drone.plan["battery_stale_ms"]
        if limit is None:
            return False
        at = drone.snap["battery_at_ms"]
        return at is None or self.now - at >= limit

    # -- step ---------------------------------------------------------------------------------------------------------

    def step(self, event: dict, now: int) -> list[dict]:
        self.out = []
        self.now = now
        getattr(self, "_on_" + event["type"])(event)
        self._post()
        out = self.out
        if self.mark:
            out = [c for c in out if c["cmd"] in ("Land", "Log")]
        return out

    def _post(self) -> None:
        plan_drones = self._plan_drones()
        if self.state == "READY" and any(d.state != "READY" for d in plan_drones):
            self.state = "PLANNED"
        if self.state == "FLYING":
            head = next((d for d in plan_drones if d.state == "READY" and not d.takeoff_sent), None)
            stagger = self.plan["takeoff_stagger_ms"]
            if head is not None and head.uploaded and (
                self.last_takeoff_ms is None or self.now - self.last_takeoff_ms >= stagger
            ):
                head.takeoff_sent = True
                self.last_takeoff_ms = self.now
                self._cmd("Takeoff", head.id, slot_cm=head.plan["slot_cm"])
                self._set(head, "TAKING_OFF")
                self._log("takeoff", head.id, {"slot_cm": head.plan["slot_cm"]})
        if (
            self.plan is not None
            and self.state in ("FLYING", "RETURNING", "LANDING_ALL")
            and all(d.state == "LANDED" for d in plan_drones)
        ):
            self.state = "DONE"
            self.cap_ack = False
            self._log("done", None, {"landed": len(plan_drones)})

    # -- links --------------------------------------------------------------------------------------------------------

    def _on_LinkUp(self, ev: dict) -> None:
        drone = self.drones.get(ev["id"])
        if drone is None:
            self.drones[ev["id"]] = Drone(ev["id"], ev["kind"])
            self._log("link", ev["id"], {"up": True})
            return
        if drone.link:
            return
        drone.link = True
        self._log("link", drone.id, {"up": True})
        if drone.state != "LOST":
            return
        state, arg = drone.prior
        drone.prior = None
        if state in GROUND:
            self._set(drone, "LINKED")
        elif state == "LANDING":
            self._set(drone, "LANDING", arg)
            self._cmd("Land", drone.id, cause=arg)
            drone.last_land_ms = self.now
        elif state == "RETURNING" and arg != "lanes_done":
            self._set(drone, "RETURNING", arg)
            self._cmd("ReturnHome", drone.id, cause=arg)
        else:
            self._set(drone, state, arg)

    def _on_LinkDown(self, ev: dict) -> None:
        drone = self.drones.get(ev["id"])
        if drone is None or not drone.link:
            return
        drone.link = False
        self._log("link", drone.id, {"up": False})
        if drone.state in ("LANDED", "LOST"):
            return
        if drone.state in GROUND:
            if self.state in ("FLYING", "RETURNING") and self._in_plan(drone):
                self._set(drone, "LANDED")
            else:
                drone.prior = (drone.state, drone.arg)
                self._set(drone, "LOST")
            drone.awaiting = False
            return
        if drone.kind == "tello":
            cause = drone.arg if drone.state == "LANDING" else "link"
            self._set(drone, "LOST")
            self._land(drone, cause)
        else:
            drone.prior = (drone.state, drone.arg)
            self._set(drone, "LOST")

    # -- plan, check, fly ---------------------------------------------------------------------------------------------

    def _busy(self) -> bool:
        for drone in self.drones.values():
            if drone.state in IN_FLIGHT:
                return True
            if drone.state == "LOST" and drone.prior[0] in IN_FLIGHT:
                return True
        return False

    def _on_Plan(self, ev: dict) -> None:
        plan = ev["input"]
        if self.state in ("FLYING", "RETURNING") or self._busy():
            return
        for spec in plan["drones"]:
            drone = self.drones.get(spec["id"])
            if drone is None or drone.kind != spec["kind"]:
                return
        self.plan = plan
        self.state = "PLANNED"
        self.mark = False
        self.cap_ack = bool(plan["cap_ack"])
        self.last_takeoff_ms = None
        for drone in self.drones.values():
            drone.plan = None
            drone.uploaded = drone.takeoff_sent = drone.awaiting = drone.resume_pending = False
            drone.resume_to = None
            if drone.state == "LOST":
                drone.prior = ("LINKED", None)
            else:
                self._set(drone, "LINKED")
        for spec in plan["drones"]:
            self.drones[spec["id"]].plan = spec
        self._log("plan", None, {"drones": len(plan["drones"]), "cap_ack": self.cap_ack})

    def _finish_check(self) -> None:
        plan_drones = self._plan_drones()
        if any(d.awaiting for d in plan_drones):
            return
        self.state = "READY" if all(d.state == "READY" for d in plan_drones) else "PLANNED"

    def _on_Check(self, ev: dict) -> None:
        if self.state not in ("PLANNED", "CHECKING", "READY"):
            return
        self.state = "CHECKING"
        for drone in self._plan_drones():
            drone.awaiting = drone.link and drone.state in GROUND
            if drone.awaiting:
                self._set(drone, "LINKED")
                self._cmd("RunPreflight", drone.id)
        self._finish_check()

    def _on_PreflightResult(self, ev: dict) -> None:
        drone = self.drones.get(ev["id"])
        if self.state != "CHECKING" or drone is None or not drone.awaiting:
            return
        drone.awaiting = False
        problems = list(ev["problems"])
        self._set(drone, "CHECK_FAILED" if problems else "READY")
        self._log("preflight", drone.id, {"ok": not problems, "problems": problems})
        self._finish_check()

    def _on_Fly(self, ev: dict) -> None:
        if self.state != "READY" or not ev["target_set"]:
            return
        self.state = "FLYING"
        for drone in self._plan_drones():
            self._cmd("Upload" if drone.kind == "mavlink" else "Lanes", drone.id)

    # -- operator ------------------------------------------------------------------------------------------------------

    def _end_all(self, cause: str) -> None:
        self.state = "RETURNING"
        for drone in self.drones.values():
            if not self._in_plan(drone):
                continue
            if drone.state in CONTROLLED:
                self._return(drone, cause)
            elif drone.state == "READY" and not drone.takeoff_sent:
                self._set(drone, "LANDED")
            elif drone.state == "LOST" and drone.prior[0] in CONTROLLED:
                drone.prior = ("RETURNING", cause)
                drone.resume_to = None

    def _on_EndAll(self, ev: dict) -> None:
        if self.state == "FLYING":
            self._end_all("end")

    def _on_Found(self, ev: dict) -> None:
        if self.state != "FLYING":
            return
        self._log("found", ev["id"], {"lat_e7": ev.get("lat_e7"), "lon_e7": ev.get("lon_e7")})
        self._end_all("found")

    def _on_LandAll(self, ev: dict) -> None:
        self.mark = True
        self.state = "LANDING_ALL"
        targets = [drone for drone in self.drones.values() if drone.control]
        self._log("land_all", None, {"drones": len(targets)})
        for drone in targets:
            self._land(drone, "land_all")

    def _on_LandOne(self, ev: dict) -> None:
        drone = self.drones.get(ev["id"])
        if drone is not None and drone.control:
            self._land(drone, "operator")

    def _on_AppStop(self, ev: dict) -> None:
        for drone in self.drones.values():
            if drone.kind != "tello":
                continue
            flying = drone.state in IN_FLIGHT or (drone.state == "LOST" and drone.prior[0] in IN_FLIGHT)
            if flying:
                self._land(drone, "app_stop")

    # -- search -------------------------------------------------------------------------------------------------------

    def _on_MatchAlert(self, ev: dict) -> None:
        drone = self.drones.get(ev["id"])
        if self.state != "FLYING" or drone is None or not self._in_plan(drone):
            return
        alert = {"score_pm": ev["score_pm"], "lat_e7": ev.get("lat_e7"), "lon_e7": ev.get("lon_e7")}
        self._log("alert", drone.id, alert)
        if drone.state in ("CLIMBING", "LANE"):
            drone.resume_to = (drone.state, drone.arg)
            drone.resume_pending = False
            self._set(drone, "HOLDING", "alert")
            self._cmd("Hold", drone.id)
            self._log("hold", drone.id, {"cause": "alert"})

    def _resume(self, ev: dict) -> None:
        drone = self.drones.get(ev["id"])
        if drone is None or drone.state != "HOLDING" or self.state != "FLYING":
            return
        state, arg = drone.resume_to
        drone.resume_to = None
        drone.resume_pending = True
        self._set(drone, state, arg)
        self._cmd("Resume", drone.id)
        self._log("resume", drone.id, {})

    def _on_NotThem(self, ev: dict) -> None:
        self._resume(ev)

    def _on_Resume(self, ev: dict) -> None:
        self._resume(ev)

    # -- results -----------------------------------------------------------------------------------------------------

    def _on_CommandResult(self, ev: dict) -> None:
        drone = self.drones.get(ev["id"])
        if drone is None:
            return
        cmd, ok = ev["cmd"], ev["outcome"] == "ok"
        if cmd in ("upload", "lanes"):
            if self.state == "FLYING" and drone.state == "READY" and self._in_plan(drone) and not drone.takeoff_sent:
                if ok:
                    drone.uploaded = True
                else:
                    self._set(drone, "LANDED")
        elif cmd == "takeoff":
            if drone.state != "TAKING_OFF":
                return
            if not ok:
                self._land(drone, "takeoff_failed")
            elif drone.kind == "mavlink":
                self._set(drone, "CLIMBING")
            else:
                self._set(drone, "LANE", 0)
                self._cmd("StartLanes", drone.id)
                self._log("lane", drone.id, {"lane": 0})
        elif cmd == "start_lanes":
            if drone.kind != "tello" or drone.state not in ("LANE", "HOLDING"):
                return
            if ok:
                self._return(drone, "lanes_done")
            else:
                self._land(drone, "lanes_failed")
        elif cmd == "hold":
            if drone.state == "HOLDING" and not ok:
                state, arg = drone.resume_to
                drone.resume_to = None
                self._set(drone, state, arg)
        elif cmd == "resume":
            if drone.resume_pending and drone.state in ("CLIMBING", "LANE"):
                drone.resume_pending = False
                if not ok:
                    drone.resume_to = (drone.state, drone.arg)
                    self._set(drone, "HOLDING", "alert")
        elif cmd == "return_home":
            if drone.state == "RETURNING" and not ok:
                self._land(drone, "return_failed")

    # -- telemetry ---------------------------------------------------------------------------------------------------

    def _on_Telemetry(self, ev: dict) -> None:
        drone = self.drones.get(ev["id"])
        if drone is None:
            return
        drone.snap.update(ev["snapshot"])
        snap, state = drone.snap, drone.state
        if state == "LOST":
            return
        if state in TOUCHDOWN and snap["airborne"] is False and snap["armed"] is False:
            drone.resume_to = None
            self._set(drone, "LANDED")
            self._log("land", drone.id, {"landed": True})
            return
        if state in MODE_JUDGED and snap["commanded"] is False:
            drone.resume_to = None
            self._set(drone, "EXTERNAL")
            self._log("external", drone.id, {"mode": snap["mode"]})
            return
        if drone.plan is None:
            return
        if state in LAND_RULES:
            plan = drone.plan
            if snap["battery_pct"] is not None and snap["battery_pct"] <= plan["critical_pct"]:
                self._log("battery", drone.id, {"pct": snap["battery_pct"]})
                self._land(drone, "critical")
                return
            if snap["alt_cm"] is not None and snap["alt_cm"] > plan["ceiling_cm"]:
                self._land(drone, "altitude")
                return
            if drone.kind == "tello" and self._fence_breach(drone):
                self._log("fence", drone.id, {"x_cm": snap["x_cm"], "y_cm": snap["y_cm"]})
                self._land(drone, "fence")
                return
        if state in CONTROLLED and self._return_rules(drone):
            return
        if state in ("CLIMBING", "LANE") and snap["mission_item"] is not None:
            new_state, arg = self._lane_state(drone, snap["mission_item"])
            if (new_state, arg) == (state, drone.arg):
                return
            if new_state == "RETURNING":
                self._set(drone, "RETURNING", "lanes_done")
                self._log("return", drone.id, {"cause": "lanes_done"})
            elif new_state == "LANE":
                self._set(drone, "LANE", arg)
                self._log("lane", drone.id, {"lane": arg})

    def _return_rules(self, drone: Drone) -> bool:
        snap, plan = drone.snap, drone.plan
        if snap["battery_pct"] is not None and snap["battery_pct"] <= plan["floor_pct"]:
            self._log("battery", drone.id, {"pct": snap["battery_pct"]})
            self._return(drone, "battery")
            return True
        if drone.state in AIRBORNE_CONTROLLED and self._battery_stale(drone):
            self._log("battery", drone.id, {"pct": None})
            self._return(drone, "battery_stale")
            return True
        if drone.kind == "mavlink" and self._fence_breach(drone):
            self._log("fence", drone.id, {"x_cm": snap["x_cm"], "y_cm": snap["y_cm"]})
            self._return(drone, "fence")
            return True
        return False

    def _on_Tick(self, ev: dict) -> None:
        for drone in self.drones.values():
            if drone.kind == "tello" and drone.state == "LOST" and drone.prior[0] == "LANDING":
                if drone.last_land_ms is None or self.now - drone.last_land_ms >= TELLO_LAND_REPEAT_MS:
                    self._cmd("Land", drone.id, cause=drone.prior[1])
                    drone.last_land_ms = self.now
            elif (
                drone.state in AIRBORNE_CONTROLLED and drone.link and drone.plan is not None
                and self._battery_stale(drone)
            ):
                self._log("battery", drone.id, {"pct": None})
                self._return(drone, "battery_stale")

    # -- queries ------------------------------------------------------------------------------------------------------

    def land_all_enabled(self) -> bool:
        return any(d.control for d in self.drones.values())


# ---------------------------------------------------------------------------------------------------------------------
# Scenario replay
# ---------------------------------------------------------------------------------------------------------------------


def _resolve_event(event: dict) -> dict:
    if event["type"] == "Plan" and "plan" in event:
        return {"type": "Plan", "input": SCENARIOS["plans"][event["plan"]]}
    return event


def _prelude_steps(name: str | None) -> list[dict]:
    if name is None:
        return []
    prelude = SCENARIOS["preludes"][name]
    return _prelude_steps(prelude.get("extends")) + prelude["steps"]


def _all_steps(case: dict) -> list[dict]:
    return _prelude_steps(case.get("prelude")) + case["steps"]


def _check_step(mission: RefMission, step: dict, where: str) -> None:
    out = mission.step(_resolve_event(step["event"]), step["t"])
    commands = [c for c in out if c["cmd"] != "Log"]
    logs = [{k: v for k, v in c.items() if k != "cmd"} for c in out if c["cmd"] == "Log"]
    assert commands == step.get("commands", []), f"{where}: commands"
    if "logs" in step:
        assert logs == step["logs"], f"{where}: logs"
    if "mission" in step:
        assert mission.state == step["mission"], f"{where}: mission state"
    for drone_id, label in step.get("drones", {}).items():
        assert mission.drones[drone_id].label() == label, f"{where}: drone {drone_id}"
    if "land_all_enabled" in step:
        assert mission.land_all_enabled() == step["land_all_enabled"], f"{where}: land_all_enabled"
    if "cap_ack" in step:
        assert mission.cap_ack == step["cap_ack"], f"{where}: cap_ack"


# ---------------------------------------------------------------------------------------------------------------------
# Reference preflight checks (spec.md section 6)
# ---------------------------------------------------------------------------------------------------------------------

AP_GCS_RETURN_ACTIONS = frozenset({1, 3, 6})
AP_FS_OPTIONS_CONTINUE_AUTO_BIT = 1 << 1
PX4_DLL_RETURN = 2
PX4_DLL_EXCEPT_FORBIDDEN = (1 << 0) | (1 << 1)
GCS_SYSID = 255


def _whole(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and float(value).is_integer()


def ref_gcs_problems(autopilot: str, params: dict) -> list[dict]:
    def read(name: str) -> float | None:
        value = params.get(name)
        return None if value is None else value

    problems: list[dict] = []

    def unreadable(name: str) -> None:
        problems.append({"code": "unreadable", "param": name, "value": None})

    if autopilot == "ardupilot":
        enable = read("FS_GCS_ENABLE")
        if enable is None:
            unreadable("FS_GCS_ENABLE")
        elif not _whole(enable) or int(enable) not in AP_GCS_RETURN_ACTIONS:
            problems.append({"code": "gcs_action_not_return", "param": "FS_GCS_ENABLE", "value": enable})
        timeout = read("FS_GCS_TIMEOUT")
        if timeout is None:
            unreadable("FS_GCS_TIMEOUT")
        elif timeout <= 0:
            problems.append({"code": "gcs_timeout_unset", "param": "FS_GCS_TIMEOUT", "value": timeout})
        options = read("FS_OPTIONS")
        if options is None:
            unreadable("FS_OPTIONS")
        elif not _whole(options) or int(options) & AP_FS_OPTIONS_CONTINUE_AUTO_BIT:
            problems.append({"code": "gcs_continues_mission", "param": "FS_OPTIONS", "value": options})
        old, new = read("SYSID_MYGCS"), read("MAV_GCS_SYSID")
        if old is not None:
            if old != GCS_SYSID:
                problems.append({"code": "gcs_sysid_mismatch", "param": "SYSID_MYGCS", "value": old})
        elif new is not None:
            high = read("MAV_GCS_SYSID_HI")
            accepted = new == GCS_SYSID or (high is not None and high >= new and new <= GCS_SYSID <= high)
            if not accepted:
                problems.append({"code": "gcs_sysid_mismatch", "param": "MAV_GCS_SYSID", "value": new})
        else:
            unreadable("SYSID_MYGCS / MAV_GCS_SYSID")
    elif autopilot == "px4":
        action = read("NAV_DLL_ACT")
        if action is None:
            unreadable("NAV_DLL_ACT")
        elif action != PX4_DLL_RETURN:
            problems.append({"code": "gcs_action_not_return", "param": "NAV_DLL_ACT", "value": action})
        timeout = read("COM_DL_LOSS_T")
        if timeout is None:
            unreadable("COM_DL_LOSS_T")
        elif timeout <= 0:
            problems.append({"code": "gcs_timeout_unset", "param": "COM_DL_LOSS_T", "value": timeout})
        exceptions = read("COM_DLL_EXCEPT")
        if exceptions is None:
            unreadable("COM_DLL_EXCEPT")
        elif not _whole(exceptions) or int(exceptions) & PX4_DLL_EXCEPT_FORBIDDEN:
            problems.append({"code": "gcs_continues_mission", "param": "COM_DLL_EXCEPT", "value": exceptions})
    else:
        problems.append({"code": "autopilot_unknown", "param": None, "value": None})
    return problems


def ref_floor_change(case: dict) -> dict:
    current, requested = case["current_pct"], case["requested_pct"]
    lowest = max(case["registry_lo_pct"], case["critical_pct"] + 1)
    if requested > case["registry_hi_pct"]:
        return {"result": "refused", "min_pct": lowest, "max_pct": case["registry_hi_pct"]}
    if requested >= current:
        return {"result": "ok", "min_pct": lowest, "max_pct": case["registry_hi_pct"]}
    if requested < lowest:
        return {"result": "refused", "min_pct": lowest, "max_pct": case["registry_hi_pct"]}
    result = "ok" if case["confirmed"] else "needs_confirmation"
    return {"result": result, "min_pct": lowest, "max_pct": case["registry_hi_pct"]}


def ref_takeoff_battery(case: dict) -> list[str]:
    battery = case["battery_pct"]
    if battery is None:
        return ["battery_unknown"]
    problems = []
    if battery < case["min_takeoff_pct"]:
        problems.append("battery_below_takeoff")
    if battery <= case["floor_pct"]:
        problems.append("battery_not_above_floor")
    return problems


# ---------------------------------------------------------------------------------------------------------------------
# Reference Tello guards (spec.md section 5.2)
# ---------------------------------------------------------------------------------------------------------------------

TRANSIENT_REFUSALS = ("error no valid imu", "error not joystick")


def _transient(reply: str) -> bool:
    text = " ".join(reply.split()).lower()
    return any(text.startswith(prefix) for prefix in TRANSIENT_REFUSALS)


def ref_takeoff_reply(case: dict) -> dict:
    reply = case["reply"]
    if reply is None:
        return {"action": "land", "reason": "takeoff_timeout"}
    if " ".join(reply.split()).lower() != "ok":
        return {"action": "land", "reason": "takeoff_refused"}
    if case["reply_after_ms"] > case["late_ms"]:
        return {"action": "land", "reason": "takeoff_late"}
    return {"action": "settle"}


def _tof_usable(tof: int | None, out_of_range: int) -> bool:
    return tof is not None and 0 < tof < out_of_range


def ref_settle(case: dict) -> dict:
    p = case["params"]
    since, now = case["since_ms"], case["now_ms"]
    readings = [r for r in case["packets"] if r["at_ms"] > since and r["at_ms"] <= now and r.get("h") is not None]
    verdict = _settle_window(readings, now, p)
    if "settled" in verdict:
        return {"result": "settled", "h": verdict["settled"][0], "tof": verdict["settled"][1]}
    if now - since >= p["timeout_ms"]:
        return {"result": "land", "reason": "unsettled"}
    return {"result": "wait", "reason": verdict["reject"]}


def _settle_window(readings: list[dict], now: int, p: dict) -> dict:
    n = p["samples"]
    if len(readings) < n:
        return {"reject": "too_few"}
    window = readings[-n:]
    if now - window[-1]["at_ms"] > p["fresh_ms"]:
        return {"reject": "stale"}
    gaps = [b["at_ms"] - a["at_ms"] for a, b in pairwise(window)]
    if any(g > p["fresh_ms"] for g in gaps):
        return {"reject": "gap"}
    if any(g < p["burst_gap_ms"] for g in gaps):
        return {"reject": "burst"}
    if window[-1]["at_ms"] - window[0]["at_ms"] < (n - 1) * p["min_gap_ms"]:
        return {"reject": "span"}
    for r in window:
        lifted = r["h"] > p["ground_height_cm"] and not (
            r.get("tof") is not None and r["tof"] > 0 and r["tof"] <= p["ground_tof_cm"]
        )
        if not lifted:
            return {"reject": "not_lifted"}
    heights = [r["h"] for r in window]
    if max(heights) - min(heights) > p["tolerance_cm"]:
        return {"reject": "h_drift"}
    tofs = [r.get("tof") for r in window]
    if all(_tof_usable(t, p["tof_out_of_range_cm"]) for t in tofs):
        if max(tofs) - min(tofs) > p["tolerance_cm"]:
            return {"reject": "tof_drift"}
        return {"settled": (window[-1]["h"], min(tofs))}
    return {"settled": (window[-1]["h"], None)}


def ref_slot_move(case: dict) -> dict:
    h, tof, slot = case["h"], case["tof"], case["slot_cm"]
    delta = slot - h
    if abs(delta) < case["min_move_cm"]:
        return {"action": "none"}
    distance = min(abs(delta), case["max_move_cm"])
    if delta > 0:
        if h + distance > case["ceiling_cm"]:
            return {"action": "land", "reason": "ceiling"}
        return {"action": "move", "move": ["up", distance]}
    if tof is None or distance > tof - case["clearance_cm"]:
        return {"action": "land", "reason": "descent_clearance"}
    return {"action": "move", "move": ["down", distance]}


def ref_refusal(case: dict) -> dict:
    reply, step = case["reply"], case["step"]
    count = case["flight_refusals_before"] + 1
    if not _transient(reply):
        return {"action": "land", "reason": "refused", "flight_refusals": case["flight_refusals_before"]}
    if step != "slot":
        return {"action": "land", "reason": "not_retried", "flight_refusals": count}
    if case["retries_done"] >= case["refusal_retries"]:
        return {"action": "land", "reason": "retries_used", "flight_refusals": count}
    if count > case["refusals_per_flight"]:
        return {"action": "land", "reason": "flight_cap", "flight_refusals": count}
    return {"action": "retry", "hold_ms": case["refusal_hold_ms"], "flight_refusals": count}


def _axis(component: int, positive: str, negative: str, lo: int, hi: int) -> list[list]:
    distance = abs(component)
    if distance == 0:
        return []
    direction, opposite = (positive, negative) if component > 0 else (negative, positive)
    if distance < lo:
        return [[direction, distance + lo], [opposite, lo]]
    count = max(1, -(-distance // hi))
    base, extra = divmod(distance, count)
    return [[direction, base + (1 if i < extra else 0)] for i in range(count)]


def ref_return_moves(case: dict) -> list[list]:
    dx = case["home_x_cm"] - case["x_cm"]
    dy = case["home_y_cm"] - case["y_cm"]
    lo, hi = case["min_move_cm"], case["max_move_cm"]
    return _axis(dx, "right", "left", lo, hi) + _axis(dy, "forward", "back", lo, hi) + [["land"]]


def ref_keepalive(case: dict) -> dict:
    if case["busy"]:
        return {"send": None}
    if case["now_ms"] - case["last_sent_ms"] >= case["interval_ms"]:
        return {"send": "rc 0 0 0 0"}
    return {"send": None}


def ref_land(case: dict) -> dict:
    sends = 0
    for reply in case["replies"]:
        sends += 1
        if reply is not None and " ".join(reply.split()).lower() == "ok":
            return {"sends": sends, "outcome": "ok"}
        if sends == case["attempts"]:
            break
    return {"sends": sends, "outcome": "timeout" if case["replies"][sends - 1] is None else "refused"}


TELLO_REFERENCE = {
    "takeoff_reply": ref_takeoff_reply,
    "settle": ref_settle,
    "slot_move": ref_slot_move,
    "refusal": ref_refusal,
    "return_moves": ref_return_moves,
    "keepalive": ref_keepalive,
    "land": ref_land,
}


# ---------------------------------------------------------------------------------------------------------------------
# Reference log writer (spec.md section 7)
# ---------------------------------------------------------------------------------------------------------------------


def _json_string(text: str) -> str:
    parts = ['"']
    for ch in text:
        code = ord(ch)
        if ch == '"':
            parts.append('\\"')
        elif ch == "\\":
            parts.append("\\\\")
        elif ch == "\n":
            parts.append("\\n")
        elif ch == "\r":
            parts.append("\\r")
        elif ch == "\t":
            parts.append("\\t")
        elif code < 0x20:
            parts.append(f"\\u{code:04x}")
        else:
            parts.append(ch)
    parts.append('"')
    return "".join(parts)


def _json_value(value: Any) -> str:
    if value is None:
        return "null"
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, str):
        return _json_string(value)
    if isinstance(value, list):
        return "[" + ",".join(_json_value(v) for v in value) + "]"
    raise TypeError(value)


def _value_allowed(value: Any, kind: str, max_len: int) -> Any:
    """The value as written, or a marker that the field is dropped."""
    if kind == "int":
        return value if isinstance(value, int) and not isinstance(value, bool) else _DROP
    if kind == "int?":
        return value if value is None or (isinstance(value, int) and not isinstance(value, bool)) else _DROP
    if kind == "bool":
        return value if isinstance(value, bool) else _DROP
    if kind in ("str", "str?"):
        if value is None and kind == "str?":
            return None
        return value[:max_len] if isinstance(value, str) else _DROP
    if kind == "str[]":
        if isinstance(value, list) and all(isinstance(v, str) for v in value):
            return [v[:max_len] for v in value[: LOGS["limits"]["max_list"]]]
        return _DROP
    if kind == "scalar":
        if isinstance(value, str):
            return value[:max_len]
        if value is None or isinstance(value, (bool, int)):
            return value
        return _DROP
    raise AssertionError(kind)


_DROP = object()


class RefLogWriter:
    def __init__(self, mission: str) -> None:
        self.mission = mission
        self.seq = 0

    def append(self, t: int, kind: str, drone: str | None, data: dict) -> str | None:
        allowed = LOGS["kinds"].get(kind)
        if allowed is None:
            return None
        max_len = LOGS["limits"]["max_string"]
        kept = {}
        for key in sorted(data):
            if key not in allowed:
                continue
            value = _value_allowed(data[key], allowed[key], max_len)
            if value is not _DROP:
                kept[key] = value
        body = ",".join(f"{_json_string(k)}:{_json_value(v)}" for k, v in kept.items())
        drone_text = "null" if drone is None else _json_string(drone[:max_len])
        line = (
            f'{{"v":1,"t":{t},"mission":{_json_string(self.mission)},"seq":{self.seq},'
            f'"kind":{_json_string(kind)},"drone":{drone_text},"data":{{{body}}}}}\n'
        )
        self.seq += 1
        return line


def ref_retention(case: dict) -> list[str]:
    files = sorted(case["files"], key=lambda f: (f["first_t"], f["name"]))
    excess = len(files) - case["keep"]
    return sorted(f["name"] for f in files[: max(0, excess)])


# ---------------------------------------------------------------------------------------------------------------------
# Tests: schema
# ---------------------------------------------------------------------------------------------------------------------


def _cases_by_file() -> dict[str, list[dict]]:
    return {
        "mission_scenarios.json": SCENARIOS["cases"],
        "gcs_failsafe_cases.json": GCS["gcs"] + GCS["floor"] + GCS["takeoff_battery"],
        "tello_scenarios.json": TELLO["cases"],
        "log_vectors.json": LOGS["lines"] + LOGS["retention"],
    }


ALL_CASES = [(name, case) for name, cases in _cases_by_file().items() for case in cases]


def test_spec_document_exists_and_names_every_rule() -> None:
    text = SPEC.read_text(encoding="utf-8")
    for rule_id in RULE_IDS:
        assert f"`{rule_id}`" in text, f"spec.md does not name rule {rule_id}"


def test_rules_schema() -> None:
    assert RULES["v"] == 1
    assert len(RULE_IDS) == len(set(RULE_IDS)), "duplicate rule ids"
    for rule in RULES["rules"]:
        assert set(rule) == {"id", "title", "plan", "text"}, rule["id"]
        assert re.fullmatch(r"(R\d{1,2}|[A-Z]+-[A-Z]+)", rule["id"]), rule["id"]
        for key in ("title", "plan", "text"):
            assert isinstance(rule[key], str) and rule[key].strip(), (rule["id"], key)


def test_every_case_has_an_id_a_title_and_cites_known_rules() -> None:
    seen: set[str] = set()
    for name, case in ALL_CASES:
        assert isinstance(case.get("id"), str) and case["id"], name
        assert case["id"] not in seen, f"duplicate case id {case['id']}"
        seen.add(case["id"])
        assert isinstance(case.get("title"), str) and case["title"].strip(), case["id"]
        assert isinstance(case.get("rules"), list) and case["rules"], f"{case['id']} cites no rule"
        for rule_id in case["rules"]:
            assert rule_id in RULE_IDS, f"{case['id']} cites unknown rule {rule_id}"


def test_every_rule_has_at_least_two_cases() -> None:
    counts = {rule_id: 0 for rule_id in RULE_IDS}
    for _, case in ALL_CASES:
        for rule_id in set(case["rules"]):
            counts[rule_id] += 1
    thin = {rule_id: n for rule_id, n in counts.items() if n < 2}
    assert not thin, f"rules with fewer than two cases: {thin}"


def _check_event_schema(event: dict, where: str) -> None:
    kind = event.get("type")
    assert kind in EVENT_TYPES, f"{where}: unknown event {kind}"
    required = {
        "LinkUp": {"id", "kind"}, "LinkDown": {"id"}, "Check": set(), "PreflightResult": {"id", "problems"},
        "Fly": {"target_set"}, "EndAll": set(), "LandAll": set(), "LandOne": {"id"}, "Resume": {"id"},
        "MatchAlert": {"id", "score_pm", "lat_e7", "lon_e7"}, "NotThem": {"id"}, "Found": {"id", "lat_e7", "lon_e7"},
        "Telemetry": {"id", "snapshot"}, "CommandResult": {"id", "cmd", "outcome"}, "Tick": set(), "AppStop": set(),
    }
    if kind == "Plan":
        assert set(event) in ({"type", "plan"}, {"type", "input"}), where
        plan = SCENARIOS["plans"][event["plan"]] if "plan" in event else event["input"]
        assert set(plan) == set(PLAN_KEYS), where
        for drone in plan["drones"]:
            assert set(drone) == set(PLAN_DRONE_KEYS), (where, drone.get("id"))
            assert drone["kind"] in ("tello", "mavlink"), where
            assert drone["lane_items"] == sorted(drone["lane_items"]), where
        return
    assert set(event) == required[kind] | {"type"}, f"{where}: fields of {kind}"
    if kind == "LinkUp":
        assert event["kind"] in ("tello", "mavlink"), where
    if kind == "Telemetry":
        assert set(event["snapshot"]) <= set(SNAPSHOT_KEYS), f"{where}: snapshot keys"
    if kind == "CommandResult":
        assert event["cmd"] in RESULT_COMMANDS and event["outcome"] in OUTCOMES, where


def _check_command_schema(command: dict, where: str) -> None:
    name = command.get("cmd")
    assert name in COMMAND_NAMES and name != "Log", f"{where}: command {name}"
    fields = {
        "Takeoff": {"cmd", "id", "slot_cm"}, "ReturnHome": {"cmd", "id", "cause"}, "Land": {"cmd", "id", "cause"},
    }.get(name, {"cmd", "id"})
    assert set(command) == fields, f"{where}: fields of {name}"
    if name == "ReturnHome":
        assert command["cause"] in RETURN_CAUSES, where
    if name == "Land":
        assert command["cause"] in LAND_CAUSES, where


def test_mission_scenarios_schema() -> None:
    assert SCENARIOS["v"] == 1
    for name, prelude in SCENARIOS["preludes"].items():
        assert set(prelude) <= {"extends", "steps"}, name
        assert prelude.get("extends") is None or prelude["extends"] in SCENARIOS["preludes"], name
    for case in SCENARIOS["cases"]:
        assert set(case) <= {"id", "title", "rules", "prelude", "steps", "note"}, case["id"]
        assert case.get("prelude") is None or case["prelude"] in SCENARIOS["preludes"], case["id"]
        assert case["steps"], case["id"]
        last = -1
        for index, step in enumerate(_all_steps(case)):
            where = f"{case['id']} step {index}"
            assert set(step) <= STEP_KEYS, where
            assert isinstance(step["t"], int) and step["t"] >= last, f"{where}: time goes back"
            last = step["t"]
            _check_event_schema(step["event"], where)
            for command in step.get("commands", []):
                _check_command_schema(command, where)
            if "mission" in step:
                assert step["mission"] in MISSION_STATES, where
            for label in step.get("drones", {}).values():
                assert re.fullmatch(r"[A-Z_]+(\([a-z_0-9]+\))?", label), where
                assert label.split("(")[0] in DRONE_STATES, where
            for log in step.get("logs", []):
                assert set(log) == {"kind", "drone", "data"} and log["kind"] in LOGS["kinds"], where


def test_gcs_failsafe_cases_schema() -> None:
    assert GCS["v"] == 1
    for case in GCS["gcs"]:
        assert set(case) <= {"id", "title", "rules", "autopilot", "params", "problems", "note"}, case["id"]
        for problem in case["problems"]:
            assert set(problem) == {"code", "param", "value"}, case["id"]
    for case in GCS["floor"]:
        assert set(case) >= {"current_pct", "requested_pct", "registry_lo_pct", "registry_hi_pct", "critical_pct",
                             "confirmed", "expect"}, case["id"]
    for case in GCS["takeoff_battery"]:
        assert set(case) >= {"battery_pct", "floor_pct", "min_takeoff_pct", "problems"}, case["id"]


def test_tello_scenarios_schema() -> None:
    assert TELLO["v"] == 1
    for case in TELLO["cases"]:
        assert case["guard"] in TELLO_REFERENCE, case["id"]
        assert set(case) == {"id", "title", "rules", "guard", "input", "expect"} | ({"note"} & set(case)), case["id"]


def test_log_vectors_schema() -> None:
    assert LOGS["v"] == 1
    assert set(LOGS["kinds"]) == {
        "plan", "preflight", "nondefault", "cap_ack", "floor_change", "takeoff", "lane", "hold", "resume", "alert",
        "found", "return", "land", "land_all", "link", "external", "battery", "fence", "done",
    }
    for kind, fields in LOGS["kinds"].items():
        for key, value_kind in fields.items():
            assert value_kind in ("int", "int?", "bool", "str", "str?", "str[]", "scalar"), (kind, key)
    for case in LOGS["lines"]:
        assert set(case) <= {"id", "title", "rules", "mission", "entries", "lines", "note"}, case["id"]
        assert len(case["entries"]) == len(case["lines"]), case["id"]


# ---------------------------------------------------------------------------------------------------------------------
# Tests: consistency with the reference
# ---------------------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("case", SCENARIOS["cases"], ids=lambda c: c["id"])
def test_mission_scenario_replays_on_the_reference_reducer(case: dict) -> None:
    mission = RefMission()
    for index, step in enumerate(_all_steps(case)):
        _check_step(mission, copy.deepcopy(step), f"{case['id']} step {index} (t={step['t']})")


@pytest.mark.parametrize("case", GCS["gcs"], ids=lambda c: c["id"])
def test_gcs_case_matches_the_reference(case: dict) -> None:
    assert ref_gcs_problems(case["autopilot"], case["params"]) == case["problems"]


@pytest.mark.parametrize("case", GCS["floor"], ids=lambda c: c["id"])
def test_floor_case_matches_the_reference(case: dict) -> None:
    assert ref_floor_change(case) == case["expect"]


@pytest.mark.parametrize("case", GCS["takeoff_battery"], ids=lambda c: c["id"])
def test_takeoff_battery_case_matches_the_reference(case: dict) -> None:
    assert ref_takeoff_battery(case) == case["problems"]


@pytest.mark.parametrize("case", TELLO["cases"], ids=lambda c: c["id"])
def test_tello_case_matches_the_reference(case: dict) -> None:
    assert TELLO_REFERENCE[case["guard"]](case["input"]) == case["expect"]


@pytest.mark.parametrize("case", LOGS["lines"], ids=lambda c: c["id"])
def test_log_lines_match_the_reference_writer(case: dict) -> None:
    writer = RefLogWriter(case["mission"])
    for entry, expected in zip(case["entries"], case["lines"]):
        line = writer.append(entry["t"], entry["kind"], entry["drone"], entry["data"])
        assert line == expected, f"{case['id']}: {entry}"
        if line is not None:
            json.loads(line)


@pytest.mark.parametrize("case", LOGS["retention"], ids=lambda c: c["id"])
def test_log_retention_matches_the_reference(case: dict) -> None:
    assert ref_retention(case) == case["delete"]


def test_reference_reducer_never_commands_without_a_trigger() -> None:
    """Spec 4.6: telemetry, ticks and alerts alone never command a drone that is on the ground before Fly."""
    plan = SCENARIOS["plans"]["mav2"]
    mission = RefMission()
    for drone in plan["drones"]:
        mission.step({"type": "LinkUp", "id": drone["id"], "kind": drone["kind"]}, 0)
    mission.step({"type": "Plan", "input": plan}, 0)
    noisy = {"battery_pct": 1, "battery_at_ms": 0, "alt_cm": 99999, "x_cm": 99999, "y_cm": -99999,
             "commanded": False, "airborne": True, "armed": True, "mission_item": 3}
    for t, drone in enumerate(plan["drones"], start=1):
        for event in (
            {"type": "Telemetry", "id": drone["id"], "snapshot": noisy},
            {"type": "Tick"},
            {"type": "MatchAlert", "id": drone["id"], "score_pm": 990, "lat_e7": 1, "lon_e7": 2},
            {"type": "NotThem", "id": drone["id"]},
            {"type": "Found", "id": drone["id"], "lat_e7": 1, "lon_e7": 2},
            {"type": "EndAll"},
            {"type": "Fly", "target_set": True},
        ):
            out = mission.step(event, t * 10_000)
            assert [c for c in out if c["cmd"] != "Log"] == [], event
