#!/usr/bin/env python3
"""Fake MAVLink vehicle for the phone-only mission E2E journeys (plan sections 2.6 and 6.3, task W1-4).

The vehicle is a kinematic ``pymavlink`` model of an ArduCopter (4.6.3 or 4.7.3) or a PX4 (1.17.0) multirotor. It
answers the way the transcripts in ``tests/fixtures/mission_core/mavlink_transcripts.json`` say a real autopilot
answers: heartbeat, message intervals, ``HOME_POSITION`` and ``AUTOPILOT_VERSION`` on request, parameter reads
(byte-wise integers on PX4, C casts on ArduPilot, ``PARAM_ERROR`` for unknown names on ArduCopter 4.7), the mission
protocol (``MISSION_REQUEST`` on ArduPilot, ``MISSION_REQUEST_INT`` on PX4, a home placeholder at sequence 0 on
ArduPilot), modes, arm, mission start, return, land, telemetry and ``MISSION_CURRENT``.

It also flies. After arm and mission start it climbs, follows the uploaded items at the speed of the last
``MAV_CMD_DO_CHANGE_SPEED``, drains the battery, returns by itself when the ground heartbeat stops (the GCS
failsafe), when it leaves the fence or when a pilot flips the mode switch (scripted faults), lands and disarms.

Layers:

* ``FakeVehicle`` is a pure state machine on a virtual clock in milliseconds. ``feed`` takes a message the phone
  sent, ``advance`` moves the clock, and both return the messages the vehicle emits. No sockets, no sleeping.
* ``VehicleServer`` wraps it in a UDP socket on the loopback guard's addresses, the real clock and a
  ``vehicle-<n>.jsonl`` log. ``RtpStreamer`` sends RTP/H.264 to port 5600 + n.
* ``--self-test`` runs a full mission in virtual time and a short live exchange over loopback.

Every address goes through ``guard``, which accepts only 127.0.0.1, ::1 and 10.0.2.2. Nothing here joins a
network or talks to a real drone.
"""

from __future__ import annotations

import argparse
import heapq
import itertools
import json
import math
import socket
import struct
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable

from pymavlink.dialects.v20 import common as mav

ROOT = Path(__file__).resolve().parents[2]
CLIP = ROOT / "e2e" / "fixtures" / "tello_testsrc2.h264"

ARDUPILOT = "ardupilot"
PX4 = "px4"
LOOPBACK = frozenset({"127.0.0.1", "::1", "10.0.2.2"})
GCS_SYSID = 255
GCS_COMPID = 190
VIDEO_BASE_PORT = 5600

# MAV_CMD numbers.
CMD_WAYPOINT, CMD_RTL_ITEM, CMD_LAND, CMD_TAKEOFF = 16, 20, 21, 22
CMD_SET_MODE, CMD_SPEED, CMD_START, CMD_ARM = 176, 178, 300, 400
CMD_REQUEST_MESSAGE, CMD_SET_INTERVAL = 512, 511
READ_COMMANDS = frozenset({CMD_SET_INTERVAL, CMD_REQUEST_MESSAGE})
COMMAND_NAMES = {
    CMD_RTL_ITEM: "return", CMD_LAND: "land", CMD_SET_MODE: "set_mode", CMD_START: "mission_start",
    CMD_ARM: "arm", CMD_SET_INTERVAL: "set_message_interval", CMD_REQUEST_MESSAGE: "request_message",
}

MAV_RESULT_DENIED, MAV_RESULT_UNSUPPORTED, MAV_RESULT_FAILED = 2, 3, 4

# (custom_mode, role) per autopilot, from the transcripts' "modes" table.
AP_MODES = {"other": 5, "hold": 4, "mission": 3, "return": 6, "land": 9}
PX4_MODES = {"other": 196608, "hold": 50593792, "mission": 67371008, "return": 84148224, "land": 100925440}
AP_ROLE_BY_MODE = {v: k for k, v in AP_MODES.items()}
PX4_ROLE_BY_MODE = {v: k for k, v in PX4_MODES.items()}
PX4_SUBMODE_ROLE = {3: "hold", 4: "mission", 5: "return", 6: "land"}

# Parameter tables: name -> (value, MAV_PARAM_TYPE). Failsafes are correct (``failsafe_problems`` passes).
_AP_COMMON: dict[str, tuple[float, int]] = {
    "FENCE_ENABLE": (1, 2), "FENCE_TYPE": (3, 2), "FENCE_ACTION": (1, 2), "FENCE_RADIUS": (300.0, 9),
    "FENCE_ALT_MAX": (100.0, 9), "BATT_FS_LOW_ACT": (2, 2), "BATT_FS_CRT_ACT": (1, 2),
    "BATT_LOW_VOLT": (10.5, 9), "BATT_LOW_MAH": (0, 6), "BATT_ARM_VOLT": (11.0, 9), "FS_THR_ENABLE": (1, 2),
    "FS_GCS_ENABLE": (1, 2), "FS_GCS_TIMEOUT": (5.0, 9),
}
AP_PARAMS = {
    "4.6": {**_AP_COMMON, "RTL_ALT": (1000.0, 9), "SYSID_THISMAV": (1, 2), "SYSID_MYGCS": (255, 4)},
    "4.7": {**_AP_COMMON, "FENCE_ALT_MAX_TP": (1, 2), "RTL_ALT_M": (10.0, 9), "MAV_SYSID": (1, 4),
            "MAV_GCS_SYSID": (255, 4)},
}
PX4_PARAMS: dict[str, tuple[float, int]] = {
    "GF_ACTION": (3, 6), "GF_MAX_HOR_DIST": (300.0, 9), "GF_MAX_VER_DIST": (100.0, 9), "COM_LOW_BAT_ACT": (3, 6),
    "NAV_RCL_ACT": (2, 6), "NAV_DLL_ACT": (2, 6), "COM_DL_LOSS_T": (10, 6), "RTL_RETURN_ALT": (10.0, 9),
    "MAV_SYS_ID": (1, 6),
}
VERSIONS = {
    "4.6.3": {"caps": 65007, "custom": "92b0cd78"},
    "4.7.3": {"caps": 65007, "custom": "d9c5097c"},
    "1.17.0": {"caps": 15935, "custom": ""},
}
HOME_ALT_MM = 1_600_000
M_PER_DEG = 111_320.0


def guard(host: str) -> str:
    """Return *host* when it is a loopback address, otherwise refuse (safety rule: never leave the machine)."""
    if host not in LOOPBACK:
        raise ValueError(f"address {host!r} refused: only 127.0.0.1, ::1 and 10.0.2.2 are allowed")
    return host


@dataclass
class Faults:
    """Scripted misbehaviour. Times are on the vehicle's clock in milliseconds."""

    param_overrides: dict[str, float] = field(default_factory=dict)  # deliberately wrong failsafes
    absent_params: frozenset[str] = frozenset()
    satellites: int = 14
    no_home: bool = False
    refuse_arm: bool = False
    refuse_start: bool = False
    refuse_mission: bool = False
    silent_commands: frozenset[int] = frozenset()  # never answered
    refused_commands: frozenset[int] = frozenset()  # answered with DENIED
    silent_from_ms: int | None = None  # the vehicle neither hears nor speaks from here ...
    silent_until_ms: int | None = None  # ... until here (None: forever)
    fence_breach_at_ms: int | None = None  # drifts 400 m east, then returns by itself
    rc_mode_change_at_ms: int | None = None  # a pilot flips the mode switch to a non-autonomous mode
    battery_steps: tuple[tuple[int, float], ...] = ()  # (t_ms, percent) jumps
    drain_pct_s: float = 0.02
    speed_factor: float = 1.0  # fly faster than real time in CI journeys

    @classmethod
    def from_dict(cls, d: dict[str, Any]) -> "Faults":
        d = dict(d)
        for key in ("absent_params", "silent_commands", "refused_commands"):
            if key in d:
                d[key] = frozenset(d[key])
        if "battery_steps" in d:
            d["battery_steps"] = tuple((int(t), float(p)) for t, p in d["battery_steps"])
        return cls(**d)


# Named presets for the journeys' fixture files.
PRESETS: dict[str, dict[str, Any]] = {
    "clean": {},
    "bad_failsafes": {"param_overrides": {"FS_GCS_ENABLE": 0, "NAV_DLL_ACT": 0}, "satellites": 5},
    "link_loss": {"silent_from_ms": 20_000},
    "fence_breach": {"fence_breach_at_ms": 15_000},
    "rc_mode_change": {"rc_mode_change_at_ms": 15_000},
    "battery_drain": {"battery_steps": [[10_000, 29.0], [20_000, 15.0]]},
}


class FakeVehicle:
    """One simulated autopilot on a virtual clock. See the module docstring."""

    TICK_MS = 100

    def __init__(self, flavour: str = ARDUPILOT, firmware: str | None = None, *, index: int = 0, sysid: int = 1,
                 home: tuple[float, float] = (40.6894, -111.7310), faults: Faults | None = None) -> None:
        if flavour not in (ARDUPILOT, PX4):
            raise ValueError(f"unknown flavour {flavour!r}")
        self.flavour = flavour
        self.firmware = firmware or ("1.17.0" if flavour == PX4 else "4.6.3")
        if self.firmware not in VERSIONS or (flavour == PX4) != (self.firmware == "1.17.0"):
            raise ValueError(f"firmware {self.firmware!r} does not match {flavour}")
        self.index, self.sysid = index, sysid
        self.faults = faults or Faults()
        self.enc = mav.MAVLink(None, sysid, 1)
        self.params = dict(PX4_PARAMS if flavour == PX4 else AP_PARAMS[self.firmware[:3]])
        for name, value in self.faults.param_overrides.items():
            self.params[name] = (value, self.params.get(name, (0, 9))[1])
        for name in self.faults.absent_params:
            self.params.pop(name, None)
        self.param_order = sorted(self.params)
        self.modes = PX4_MODES if flavour == PX4 else AP_MODES
        self.role_by_mode = PX4_ROLE_BY_MODE if flavour == PX4 else AP_ROLE_BY_MODE
        # Kinematics in metres east, north and up of home.
        self.home_lat, self.home_lon = home
        self.x = self.y = self.z = 0.0
        self.heading_deg = 0.0
        self.vx = self.vy = self.vz = 0.0
        self.speed = 3.0
        self.armed = False
        self.role = "other"
        self.battery = 100.0
        self.mission: list[dict[str, Any]] = []
        self.seq = 0
        self.upload: dict[str, Any] | None = None
        self.home_set = not self.faults.no_home
        self.intervals_us = {33: 1_000_000, 1: 1_000_000, 147: 1_000_000, 24: 1_000_000, 245: 1_000_000, 42: 1_000_000}
        self.next_due = {33: 1000, 1: 1000, 147: 1000, 24: 1000, 245: 1000, 42: 1000, 0: 1000}
        self.now = 0
        self._sim_t = 0
        self._outbox: list[tuple[int, int, Any]] = []
        self._counter = itertools.count()
        self._gcs_seen = False
        self._last_gcs_ms = 0
        self._failsafe_done = False
        self._fence_done = False
        self._rc_done = False
        self._battery_steps = sorted(self.faults.battery_steps)
        self._offset_x = 0.0
        self._drift_target: float | None = None
        self._last_pos_log = -1000
        self.events: list[dict[str, Any]] = []
        self.on_event: Callable[[dict[str, Any]], None] | None = None
        self._peer_sys = GCS_SYSID

    # ---------------------------------------------------------------- helpers
    def _log(self, kind: str, **data: Any) -> None:
        rec = {"t": self.now, "kind": kind, **data}
        self.events.append(rec)
        if self.on_event:
            self.on_event(rec)

    def _later(self, delay_ms: int, msg: Any) -> None:
        heapq.heappush(self._outbox, (self.now + delay_ms, next(self._counter), msg))

    def _silent(self, t: int | None = None) -> bool:
        t = self.now if t is None else t
        f = self.faults
        return f.silent_from_ms is not None and t >= f.silent_from_ms and (f.silent_until_ms is None or t < f.silent_until_ms)

    @property
    def lat_e7(self) -> int:
        return round((self.home_lat + self.y / M_PER_DEG) * 1e7)

    @property
    def lon_e7(self) -> int:
        return round((self.home_lon + self.x / (M_PER_DEG * math.cos(math.radians(self.home_lat)))) * 1e7)

    def _local(self, lat_e7: int, lon_e7: int) -> tuple[float, float]:
        y = (lat_e7 / 1e7 - self.home_lat) * M_PER_DEG
        x = (lon_e7 / 1e7 - self.home_lon) * M_PER_DEG * math.cos(math.radians(self.home_lat))
        return x, y

    def _ack(self, command: int, result: int, delay: int = 30, ts: int | None = None) -> None:
        if command in self.faults.silent_commands:
            return
        self._later(delay, self.enc.command_ack_encode(command, result, 0, 0, ts or self._peer_sys, GCS_COMPID))

    def _statustext(self, severity: int, text: str, delay: int = 0) -> None:
        self._later(delay, self.enc.statustext_encode(severity, text.encode()[:50]))

    def _heartbeat(self) -> Any:
        if self.flavour == PX4:
            base = 157 if self.armed else 81
        else:
            base = 217 if self.armed else 81
        status = 4 if self.armed else 3
        return self.enc.heartbeat_encode(
            mav.MAV_TYPE_QUADROTOR, mav.MAV_AUTOPILOT_PX4 if self.flavour == PX4 else mav.MAV_AUTOPILOT_ARDUPILOTMEGA,
            base, self.modes[self.role], status, 3)

    def _set_role(self, role: str, why: str) -> None:
        if role != self.role:
            self._log("mode", role=role, custom_mode=self.modes[role], why=why)
        self.role = role

    def param_value_msg(self, name: str) -> Any | None:
        entry = self.params.get(name)
        if entry is None:
            return None
        value, ptype = entry
        if self.flavour == PX4 and ptype in (1, 2, 3, 4, 5, 6):
            # PX4 packs integers into the float's bytes; ArduPilot casts them.
            wire = struct.unpack("<f", struct.pack("<i", int(value)))[0]
        else:
            wire = float(value)
        if self.flavour == PX4:
            index, count = 611, 1027  # the transcripts' fixed index; clients read by name
        else:
            index, count = 65535, 1250
        return self.enc.param_value_encode(name.encode(), wire, ptype, count, index)

    def param(self, name: str, default: float = 0.0) -> float:
        return float(self.params.get(name, (default, 9))[0])

    # ------------------------------------------------------------------ input
    def feed(self, msg: Any, now_ms: int, src: tuple[int, int] | None = None) -> list[Any]:
        """Handle one message from the phone at *now_ms*; returns the messages due by then."""
        out = self.advance(now_ms)
        if self._silent():
            return out
        src_sys = src[0] if src else (msg.get_srcSystem() or GCS_SYSID)
        name = msg.get_type()
        rec: dict[str, Any] = {"msg": name, "src": src_sys}
        if name == "COMMAND_LONG":
            rec.update(command=msg.command, name=COMMAND_NAMES.get(msg.command, str(msg.command)),
                       confirmation=msg.confirmation, p1=msg.param1, p2=msg.param2, p3=msg.param3)
        self._log("rx", **rec)
        if name == "HEARTBEAT":
            if src_sys == GCS_SYSID:
                self._gcs_seen, self._last_gcs_ms = True, self.now
        elif name == "COMMAND_LONG":
            if msg.target_system in (0, self.sysid):
                self._peer_sys = src_sys
                self._command(msg)
        elif name == "PARAM_REQUEST_READ":
            self._param_read(msg)
        elif name == "MISSION_COUNT":
            self._mission_count(msg)
        elif name == "MISSION_ITEM_INT":
            self._mission_item(msg)
        return out + self.advance(now_ms)

    def _command(self, m: Any) -> None:
        c = m.command
        if c in self.faults.refused_commands:
            self._ack(c, MAV_RESULT_DENIED)
        elif c == CMD_SET_INTERVAL:
            msgid = int(m.param1)
            if self.flavour == PX4 and msgid == 42:
                self._ack(c, MAV_RESULT_FAILED)  # PX4 publishes MISSION_CURRENT on change only
                return
            self.intervals_us[msgid] = int(m.param2)
            if m.param2 > 0:
                self.next_due[msgid] = self.now + max(100, int(m.param2) // 1000)
            self._ack(c, 0)
        elif c == CMD_REQUEST_MESSAGE:
            self._request_message(int(m.param1))
        elif c == CMD_SET_MODE:
            role = (PX4_SUBMODE_ROLE.get(int(m.param3)) if self.flavour == PX4 and int(m.param2) == 4
                    else self.role_by_mode.get(int(m.param2)) if self.flavour == ARDUPILOT else None)
            if role is None:
                self._ack(c, MAV_RESULT_DENIED)
            else:
                self._set_role(role, "set_mode")
                self._ack(c, 0, 40)
        elif c == CMD_ARM:
            self._arm(m)
        elif c == CMD_START:
            if not self.armed or not self.mission or self.faults.refuse_start:
                self._ack(c, MAV_RESULT_FAILED, 40)
            else:
                self.seq = 1 if self.flavour == ARDUPILOT else 0
                self._set_role("mission", "mission_start")
                self._log("mission_start", seq=self.seq)
                self._ack(c, 0, 40)
        elif c == CMD_RTL_ITEM:
            self._set_role("return", "command")
            self._log("return_cmd")
            self._ack(c, 0, 40)
        elif c == CMD_LAND:
            self._set_role("land", "command")
            self._log("land_cmd")
            self._ack(c, 0, 40)
        else:
            self._ack(c, MAV_RESULT_UNSUPPORTED)

    def _arm(self, m: Any) -> None:
        if m.param1 >= 0.5:
            if self.faults.refuse_arm:
                text = "PreArm: Need Position Estimate" if self.flavour == ARDUPILOT else "Preflight Fail: No global position"
                self._statustext(2, text, 250)
                self._ack(CMD_ARM, MAV_RESULT_FAILED if self.flavour == ARDUPILOT else MAV_RESULT_DENIED, 260)
                self._log("arm_refused")
                return
            self.armed = True
            self._log("arm")
            self._ack(CMD_ARM, 0, 260)
        else:
            if self.z > 0.3 and m.param2 != 21196:
                self._ack(CMD_ARM, MAV_RESULT_FAILED, 30)
                return
            self.armed = False
            self._log("disarm", forced=bool(self.z > 0.3))
            self._ack(CMD_ARM, 0, 30)

    def _request_message(self, msgid: int) -> None:
        if msgid == 242:
            if not self.home_set:
                if self.flavour == PX4:
                    self._ack(CMD_REQUEST_MESSAGE, MAV_RESULT_DENIED, 30)
                else:
                    self._ack(CMD_REQUEST_MESSAGE, 0, 30)  # accepted, never answered
                return
            home = self.enc.home_position_encode(round(self.home_lat * 1e7), round(self.home_lon * 1e7), HOME_ALT_MM,
                                                 0.0, 0.0, 0.0, [1.0, 0.0, 0.0, 0.0], 0.0, 0.0, 0.0)
            if self.flavour == PX4:
                self._later(30, home)
                self._ack(CMD_REQUEST_MESSAGE, 0, 31)
            else:
                self._ack(CMD_REQUEST_MESSAGE, 0, 30)
                self._later(60, home)
        elif msgid == 148:
            ver = VERSIONS[self.firmware]
            major, minor, patch = (int(p) for p in self.firmware.split("."))
            sw = (major << 24) | (minor << 16) | (patch << 8) | 255
            custom = [ord(ch) for ch in ver["custom"]][:8]
            custom += [0] * (8 - len(custom))
            msg = self.enc.autopilot_version_encode(ver["caps"], sw, sw if self.flavour == PX4 else 0, 0, 0, custom,
                                                    [0] * 8, [0] * 8, 0, 0, 0)
            if self.flavour == PX4:
                self._later(30, msg)
                self._ack(CMD_REQUEST_MESSAGE, 0, 31)
            else:
                self._ack(CMD_REQUEST_MESSAGE, 0, 30)
                self._later(60, msg)
        else:
            self._ack(CMD_REQUEST_MESSAGE, MAV_RESULT_UNSUPPORTED)

    def _param_read(self, m: Any) -> None:
        name = m.param_id if isinstance(m.param_id, str) else bytes(m.param_id).split(b"\0")[0].decode()
        reply = self.param_value_msg(name)
        if reply is not None:
            self._later(40, reply)
        elif self.flavour == ARDUPILOT and self.firmware.startswith("4.7"):
            self._later(40, self.enc.param_error_encode(self._peer_sys, GCS_COMPID, name.encode(), -1, 1))
        # ArduCopter 4.6 and PX4 stay silent for an unknown name.

    # --------------------------------------------------------------- missions
    def _mission_request(self, seq: int) -> Any:
        make = self.enc.mission_request_int_encode if self.flavour == PX4 else self.enc.mission_request_encode
        return make(self._peer_sys, GCS_COMPID, seq, 0)

    def _mission_count(self, m: Any) -> None:
        if self.faults.refuse_mission:
            self._later(30, self.enc.mission_ack_encode(self._peer_sys, GCS_COMPID, 4, 0))
            return
        self.upload = {"count": m.count, "items": []}
        self._log("mission_count", count=m.count)
        if m.count == 0:
            self.mission, self.upload = [], None
            self._later(30, self.enc.mission_ack_encode(self._peer_sys, GCS_COMPID, 0, 0))
        else:
            self._later(30, self._mission_request(0))

    def _mission_item(self, m: Any) -> None:
        up = self.upload
        if up is None:
            return
        have = len(up["items"])
        if m.seq == have:
            up["items"].append({"seq": m.seq, "command": m.command, "frame": m.frame, "x": m.x, "y": m.y, "z": m.z,
                                "p1": m.param1, "p2": m.param2})
            have += 1
        if have < up["count"]:
            self._later(30, self._mission_request(have))
        else:
            self.mission, self.upload = up["items"], None
            self._log("mission_loaded", count=len(self.mission))
            self._later(30, self.enc.mission_ack_encode(self._peer_sys, GCS_COMPID, 0, 0))

    # ------------------------------------------------------------------ clock
    def advance(self, now_ms: int) -> list[Any]:
        """Run the simulation and telemetry up to *now_ms*; returns the messages that fall due."""
        out: list[Any] = []
        while self._sim_t + self.TICK_MS <= now_ms:
            self._sim_t += self.TICK_MS
            self.now = self._sim_t
            self._tick()
            self._telemetry()
            out.extend(self._drain(self.now))
        self.now = max(self.now, now_ms)
        out.extend(self._drain(now_ms))
        return out

    def _drain(self, upto: int) -> list[Any]:
        out = []
        while self._outbox and self._outbox[0][0] <= upto:
            _, _, msg = heapq.heappop(self._outbox)
            if not self._silent():
                out.append(msg)
        return out

    def next_event_ms(self) -> int:
        return self._sim_t + self.TICK_MS

    # ---------------------------------------------------------------- physics
    def _tick(self) -> None:
        dt = self.TICK_MS / 1000.0
        f = self.faults
        # Scripted battery jumps and slow drain.
        while self._battery_steps and self.now >= self._battery_steps[0][0]:
            self.battery = self._battery_steps.pop(0)[1]
            self._log("battery_set", pct=self.battery)
        if self.armed:
            self.battery = max(0.0, self.battery - f.drain_pct_s * dt * f.speed_factor)
        # Faults.
        if self.armed and f.rc_mode_change_at_ms is not None and not self._rc_done and self.now >= f.rc_mode_change_at_ms:
            self._rc_done = True
            self._set_role("other", "rc_mode_change")
            self._log("rc_mode_change")
        if self.armed and f.fence_breach_at_ms is not None and not self._fence_done and self.now >= f.fence_breach_at_ms:
            self._fence_done = True
            self._offset_x = 400.0
            self._log("fence_breach", x=self.x + 400.0, y=self.y)
            self._statustext(2, "Fence breach")
            self._set_role("return", "fence")
        if self.armed and self._gcs_seen and not self._failsafe_done:
            self._gcs_failsafe()
        # Motion.
        speed = self.speed * f.speed_factor
        target: tuple[float, float, float] | None = None
        horizontal_speed = speed
        if self.armed and self.role == "mission" and self.seq < len(self.mission):
            target = self._mission_step()
        elif self.armed and self.role == "return":
            alt = max(self.z, 3.0)
            if math.hypot(self.x, self.y) > 1.0:
                target, horizontal_speed = (0.0, 0.0, alt), 5.0 * f.speed_factor
            else:
                target, horizontal_speed = (0.0, 0.0, 0.0), 5.0 * f.speed_factor
        elif self.armed and self.role == "land":
            target = (self.x, self.y, 0.0)
        self.vx = self.vy = self.vz = 0.0
        if target is not None:
            self._move(target, horizontal_speed, dt)
        if self.armed and self.z <= 0.05 and self.role in ("return", "land") and self._near_ground_done():
            self.z = 0.0
            self.armed = False
            self._log("landed", x=round(self.x, 2), y=round(self.y, 2), dist_home_m=round(math.hypot(self.x, self.y), 2))
            self._log("disarm", forced=False)
        if self.now - self._last_pos_log >= 1000:
            self._last_pos_log = self.now
            self._log("pos", lat_e7=self.lat_e7, lon_e7=self.lon_e7, alt_m=round(self.z, 2), mode=self.role,
                      armed=self.armed, battery_pct=round(self.battery, 1), seq=self.seq)

    def _silent_hearing(self) -> bool:
        limit = (self.param("FS_GCS_TIMEOUT", 5.0) if self.flavour == ARDUPILOT else self.param("COM_DL_LOSS_T", 10.0)) * 1000
        return self.now - self._last_gcs_ms < limit

    def _gcs_failsafe(self) -> None:
        if self._silent_hearing():
            return
        enabled = self.param("FS_GCS_ENABLE", 0) > 0 if self.flavour == ARDUPILOT else self.param("NAV_DLL_ACT", 0) in (2, 3)
        self._failsafe_done = True
        if not enabled:
            self._log("gcs_failsafe", acted=False)
            return
        self._log("gcs_failsafe", acted=True)
        self._statustext(2, "GCS Failsafe" if self.flavour == ARDUPILOT else "Connection to ground station lost")
        self._set_role("land" if self.flavour == PX4 and self.param("NAV_DLL_ACT") == 3 else "return", "gcs_failsafe")

    def _near_ground_done(self) -> bool:
        return self.role == "land" or math.hypot(self.x, self.y) <= 1.0

    def _mission_step(self) -> tuple[float, float, float] | None:
        item = self.mission[self.seq]
        cmd = item["command"]
        if cmd == CMD_SPEED:
            self.speed = max(0.5, float(item["p2"]))
            self.seq += 1
            return self._mission_step() if self.seq < len(self.mission) else None
        if cmd == CMD_RTL_ITEM:
            self._set_role("return", "mission_return_item")
            return None
        if cmd == CMD_TAKEOFF:
            tx, ty = self._local(int(item["x"]), int(item["y"])) if item["x"] else (self.x, self.y)
            return (tx, ty, float(item["z"]))
        if cmd == CMD_WAYPOINT and item["frame"] != 0:
            tx, ty = self._local(int(item["x"]), int(item["y"]))
            return (tx, ty, float(item["z"]))
        self.seq += 1
        return None

    def _move(self, target: tuple[float, float, float], hspeed: float, dt: float) -> None:
        tx, ty, tz = target
        dx, dy = tx - self.x, ty - self.y
        dist = math.hypot(dx, dy)
        step = hspeed * dt
        if dist > 0.05:
            self.heading_deg = (math.degrees(math.atan2(dx, dy)) + 360.0) % 360.0
        if dist <= step:
            self.x, self.y = tx, ty
        else:
            self.x += dx / dist * step
            self.y += dy / dist * step
            self.vx, self.vy = dy / dist * hspeed, dx / dist * hspeed  # north, east
        dz = tz - self.z
        vstep = (2.5 if dz > 0 else 1.5) * self.faults.speed_factor * dt
        if abs(dz) <= vstep:
            self.z = tz
        else:
            self.z += math.copysign(vstep, dz)
            self.vz = -math.copysign(vstep / dt, dz)
        arrived = math.hypot(tx - self.x, ty - self.y) < 1.0 and abs(tz - self.z) < 0.5
        if arrived and self.role == "mission" and self.seq < len(self.mission):
            self.seq += 1
            self._log("mission_item_reached", seq=self.seq - 1)
            if self.seq == len(self.mission):
                self.seq = len(self.mission) - 1

    # -------------------------------------------------------------- telemetry
    def _telemetry(self) -> None:
        t = self.now
        if t >= self.next_due[0]:
            self.next_due[0] += 1000
            self._later(0, self._heartbeat())
        in_air = self.z > 0.3
        for msgid, interval in list(self.intervals_us.items()):
            if interval <= 0 or t < self.next_due.get(msgid, 0):
                continue
            self.next_due[msgid] = t + max(100, interval // 1000)
            msg = self._telemetry_message(msgid, in_air)
            if msg is not None:
                self._later(0, msg)
        if self.mission and (t % 1000 == 0):
            state = 3 if self.role == "mission" and self.armed else 2
            self._later(0, self.enc.mission_current_encode(self.seq, len(self.mission), state, 0))

    def _telemetry_message(self, msgid: int, in_air: bool) -> Any | None:
        e = self.enc
        alt_mm = HOME_ALT_MM + round(self.z * 1000)
        if msgid == 33:
            return e.global_position_int_encode(self.now + 180_000, self.lat_e7, self.lon_e7, alt_mm, round(self.z * 1000),
                                                round(self.vx * 100), round(self.vy * 100), round(self.vz * 100),
                                                round(self.heading_deg * 100) % 36000)
        volts = round(12000 + self.battery * 48)
        if msgid == 1:
            return e.sys_status_encode(0, 0, 0, 0, volts, 1530 if self.armed else 80, round(self.battery), 0, 0, 0, 0, 0, 0)
        if msgid == 147:
            cell = volts // 4
            return e.battery_status_encode(0, 1, 1, 3150, [cell] * 4 + [65535] * 6, 1530 if self.armed else 80,
                                           round((100 - self.battery) * 20), -1, round(self.battery))
        if msgid == 24:
            return e.gps_raw_int_encode((self.now + 180_000) * 1000, 3 if self.faults.satellites >= 4 else 1, self.lat_e7,
                                        self.lon_e7, alt_mm, 121, 180, 65535, 65535, self.faults.satellites)
        if msgid == 245:
            landing = self.armed and self.role == "land" and in_air
            return e.extended_sys_state_encode(3, 4 if landing else (2 if in_air else 1))
        return None


# ------------------------------------------------------------------ network
class VehicleServer:
    """UDP front end for ``FakeVehicle`` on the real clock, with the ``vehicle-<n>.jsonl`` log."""

    def __init__(self, vehicle: FakeVehicle, bind: tuple[str, int] | None = ("127.0.0.1", 14550),
                 send_to: tuple[str, int] | None = None, log_path: Path | None = None) -> None:
        self.vehicle = vehicle
        self.sock = socket.socket(socket.AF_INET6 if bind and ":" in bind[0] else socket.AF_INET, socket.SOCK_DGRAM)
        if bind:
            self.sock.bind((guard(bind[0]), bind[1]))
        self.peer = (guard(send_to[0]), send_to[1]) if send_to else None
        self.sock.settimeout(0.02)
        self.port = self.sock.getsockname()[1]
        self._decoder = mav.MAVLink(None)
        self._decoder.robust_parsing = True
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self._t0 = time.monotonic()
        self._log_file = open(log_path, "a", encoding="utf-8") if log_path else None
        self._lock = threading.Lock()
        vehicle.on_event = self._record

    def _record(self, rec: dict[str, Any]) -> None:
        rec = {**rec, "wall_ms": int(time.time() * 1000), "drone": self.vehicle.index}
        if self._log_file:
            self._log_file.write(json.dumps(rec) + "\n")
            self._log_file.flush()

    def _now(self) -> int:
        return int((time.monotonic() - self._t0) * 1000)

    def _send(self, msgs: list[Any]) -> None:
        if not self.peer:
            return
        for m in msgs:
            m.pack(self.vehicle.enc)
            self.sock.sendto(m.get_msgbuf(), self.peer)

    def step(self) -> None:
        """One receive-or-timeout cycle; public so a test can drive the server without a thread."""
        try:
            data, addr = self.sock.recvfrom(2048)
        except socket.timeout:
            with self._lock:
                self._send(self.vehicle.advance(self._now()))
            return
        guard(addr[0])
        if self.peer is None or self.peer[0] == addr[0]:
            self.peer = addr  # answer whoever talks to us (host mode)
        with self._lock:
            out: list[Any] = []
            for msg in self._decoder.parse_buffer(data) or []:
                out += self.vehicle.feed(msg, self._now(), (msg.get_srcSystem(), msg.get_srcComponent()))
            self._send(out)

    def start(self) -> "VehicleServer":
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()
        return self

    def _run(self) -> None:
        while not self._stop.is_set():
            self.step()

    def stop(self) -> None:
        self._stop.set()
        if self._thread:
            self._thread.join(timeout=2)
        self.sock.close()
        if self._log_file:
            self._log_file.close()


# -------------------------------------------------------------------- video
def split_nals(data: bytes) -> list[bytes]:
    """Annex B stream to NAL units without start codes."""
    nals, starts = [], []
    i = 0
    while True:
        j = data.find(b"\x00\x00\x01", i)
        if j < 0:
            break
        starts.append(j + 3)
        i = j + 3
    for k, s in enumerate(starts):
        end = starts[k + 1] - 3 if k + 1 < len(starts) else len(data)
        nals.append(data[s:end].rstrip(b"\x00") if k + 1 < len(starts) else data[s:end])
    return [n for n in nals if n]


def synthetic_nals() -> list[list[bytes]]:
    """Access units of a tiny synthetic stream (SPS, PPS, IDR, then slices) for when no clip is committed."""
    def nal(header: int, size: int, seed: int) -> bytes:
        body, x = bytearray(), seed
        while len(body) < size - 1:
            x = (1664525 * x + 1013904223) & 0xFFFFFFFF
            body.append(((x >> 24) % 254) + 1)
        return bytes([header]) + bytes(body)
    gop = [[nal(0x67, 14, 1), nal(0x68, 5, 2), nal(0x65, 2600, 5)]]
    gop += [[nal(0x41, 600 + 40 * i, 10 + i)] for i in range(14)]
    return gop


def clip_access_units(path: Path = CLIP) -> list[list[bytes]]:
    if not path.exists():
        return synthetic_nals()
    units: list[list[bytes]] = []
    current: list[bytes] = []
    for n in split_nals(path.read_bytes()):
        current.append(n)
        if (n[0] & 0x1F) in (1, 5):
            units.append(current)
            current = []
    return units or synthetic_nals()


def rtp_packet(seq: int, ts: int, payload: bytes, marker: bool, ssrc: int = 0x1234ABCD) -> bytes:
    return bytes([0x80, (0x80 if marker else 0) | 96]) + (seq & 0xFFFF).to_bytes(2, "big") + (ts & 0xFFFFFFFF).to_bytes(4, "big") \
        + ssrc.to_bytes(4, "big") + payload


def packetize(access_unit: list[bytes], seq: int, ts: int, mtu: int = 1200) -> tuple[list[bytes], int]:
    """RFC 6184 single-NAL and FU-A packets for one access unit; returns the packets and the next sequence number."""
    payloads: list[bytes] = []
    for nal in access_unit:
        if len(nal) <= mtu:
            payloads.append(nal)
            continue
        indicator = (nal[0] & 0xE0) | 28
        body, chunk = nal[1:], mtu - 2
        parts = [body[i:i + chunk] for i in range(0, len(body), chunk)]
        for i, part in enumerate(parts):
            header = (0x80 if i == 0 else 0) | (0x40 if i == len(parts) - 1 else 0) | (nal[0] & 0x1F)
            payloads.append(bytes([indicator, header]) + part)
    packets = []
    for i, payload in enumerate(payloads):
        packets.append(rtp_packet(seq, ts, payload, i == len(payloads) - 1))
        seq = (seq + 1) & 0xFFFF
    return packets, seq


class RtpStreamer:
    """Loops the committed clip as RTP/H.264 at 30 frames per second to one loopback address."""

    def __init__(self, host: str, port: int, units: list[list[bytes]] | None = None, fps: int = 30) -> None:
        self.target = (guard(host), port)
        self.units = units or clip_access_units()
        self.fps = fps
        self.sock = socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET, socket.SOCK_DGRAM)
        self.sent = 0
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None

    def start(self) -> "RtpStreamer":
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()
        return self

    def _run(self) -> None:
        seq, ts, i = 0, 0, 0
        next_t = time.monotonic()
        while not self._stop.is_set():
            packets, seq = packetize(self.units[i % len(self.units)], seq, ts)
            for p in packets:
                self.sock.sendto(p, self.target)
                self.sent += 1
            ts += 90000 // self.fps
            i += 1
            next_t += 1.0 / self.fps
            self._stop.wait(max(0.0, next_t - time.monotonic()))

    def stop(self) -> None:
        self._stop.set()
        if self._thread:
            self._thread.join(timeout=2)
        self.sock.close()


# ---------------------------------------------------------------- self-test
def _gcs() -> Any:
    return mav.MAVLink(None, GCS_SYSID, GCS_COMPID)


def fly_to_end(vehicle: FakeVehicle, *, limit_ms: int = 600_000, heartbeat_until_ms: int | None = None) -> int:
    """Advance a vehicle until it disarms, sending a GCS heartbeat each second (until *heartbeat_until_ms*)."""
    gcs = _gcs()
    t = vehicle.now
    while vehicle.armed and t < limit_ms:
        t += 1000
        if heartbeat_until_ms is None or t <= heartbeat_until_ms:
            hb = gcs.heartbeat_encode(6, 8, 0, 0, 4, 3)
            hb.pack(gcs)
            vehicle.feed(hb, t)
        else:
            vehicle.advance(t)
    return t


def run_mission(vehicle: FakeVehicle, *, home: tuple[int, int] | None = None) -> None:
    """Connect-less phone script: upload a four-item mission, hold, arm, start."""
    gcs = _gcs()
    lat, lon = round(vehicle.home_lat * 1e7), round(vehicle.home_lon * 1e7)

    def send(msg: Any, t: int) -> list[Any]:
        msg.pack(gcs)
        return vehicle.feed(msg, t)

    items = [(CMD_TAKEOFF, 3, lat, lon, 10.0, 0, 0), (CMD_SPEED, 2, 0, 0, 0.0, 1.0, 3.0),
             (CMD_WAYPOINT, 3, lat + 450, lon, 10.0, 0, 0), (CMD_WAYPOINT, 3, lat + 450, lon + 400, 10.0, 0, 0),
             (CMD_RTL_ITEM, 2, 0, 0, 0.0, 0, 0)]
    if vehicle.flavour == ARDUPILOT:
        items.insert(0, (CMD_WAYPOINT, 0, lat, lon, 0.0, 0, 0))
    send(gcs.heartbeat_encode(6, 8, 0, 0, 4, 3), 500)
    t = 1000
    send(gcs.mission_count_encode(vehicle.sysid, 1, len(items), 0), t)
    for seq, (cmd, frame, x, y, z, p1, p2) in enumerate(items):
        t += 100
        send(gcs.mission_item_int_encode(vehicle.sysid, 1, seq, frame, cmd, 0, 1, p1, p2, 0, 0, x, y, z, 0), t)
    t += 100
    vehicle.advance(t)
    hold = (1, 4, 0) if vehicle.flavour == ARDUPILOT else (1, 4, 3)
    send(gcs.command_long_encode(vehicle.sysid, 1, CMD_SET_MODE, 0, *hold, 0, 0, 0, 0), t + 100)
    send(gcs.command_long_encode(vehicle.sysid, 1, CMD_ARM, 0, 1, 0, 0, 0, 0, 0, 0), t + 200)
    send(gcs.command_long_encode(vehicle.sysid, 1, CMD_START, 0, 0, 0, 0, 0, 0, 0, 0), t + 600)


def self_test() -> int:
    failures: list[str] = []

    def check(ok: bool, what: str) -> None:
        print(("ok   " if ok else "FAIL ") + what)
        if not ok:
            failures.append(what)

    for flavour, fw in ((ARDUPILOT, "4.6.3"), (ARDUPILOT, "4.7.3"), (PX4, "1.17.0")):
        v = FakeVehicle(flavour, fw, faults=Faults(speed_factor=4.0))
        run_mission(v)
        end = fly_to_end(v)
        landed = [e for e in v.events if e["kind"] == "landed"]
        check(not v.armed and len(landed) == 1 and landed[0]["dist_home_m"] <= 2.0, f"{flavour} {fw}: full mission lands within 2 m of home ({end} ms)")

    v = FakeVehicle(ARDUPILOT, "4.6.3", faults=Faults(speed_factor=4.0))
    run_mission(v)
    fly_to_end(v, heartbeat_until_ms=0)
    check(any(e["kind"] == "gcs_failsafe" and e["acted"] for e in v.events) and any(e["kind"] == "landed" for e in v.events),
          "heartbeat loss returns by GCS failsafe and lands")

    # Live exchange over loopback: heartbeat in, heartbeat out.
    server = VehicleServer(FakeVehicle(PX4, "1.17.0"), ("127.0.0.1", 0)).start()
    client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    client.settimeout(3)
    gcs = _gcs()
    hb = gcs.heartbeat_encode(6, 8, 0, 0, 4, 3)
    hb.pack(gcs)
    client.sendto(hb.get_msgbuf(), ("127.0.0.1", server.port))
    parser = mav.MAVLink(None)
    got = False
    try:
        for _ in range(60):
            for m in parser.parse_buffer(client.recv(2048)) or []:
                got = got or m.get_type() == "HEARTBEAT"
            if got:
                break
    except socket.timeout:
        pass
    server.stop()
    client.close()
    check(got, "UDP loopback delivers a vehicle HEARTBEAT")
    try:
        guard("192.168.10.1")
        check(False, "loopback guard refuses a Wi-Fi address")
    except ValueError:
        check(True, "loopback guard refuses a Wi-Fi address")
    return 1 if failures else 0


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--self-test", action="store_true")
    p.add_argument("--flavour", choices=[ARDUPILOT, PX4], default=ARDUPILOT)
    p.add_argument("--firmware")
    p.add_argument("--index", type=int, default=0, help="drone index n: video on 5600 + n, log vehicle-<n>.jsonl")
    p.add_argument("--sysid", type=int, default=1)
    p.add_argument("--bind", default="127.0.0.1:14550", help="host:port to listen on (host mode)")
    p.add_argument("--send-to", help="host:port to send to first (listen mode)")
    p.add_argument("--home", default="40.6894,-111.7310")
    p.add_argument("--faults", default="clean", help="preset name or a JSON object")
    p.add_argument("--rtp-host", help="loopback address for RTP video; omit for none")
    p.add_argument("--log-dir", default="e2e-out")
    args = p.parse_args(argv)
    if args.self_test:
        return self_test()
    spec = PRESETS.get(args.faults) or json.loads(args.faults)
    lat, lon = (float(s) for s in args.home.split(","))
    vehicle = FakeVehicle(args.flavour, args.firmware, index=args.index, sysid=args.sysid, home=(lat, lon),
                          faults=Faults.from_dict(spec))
    host, port = args.bind.rsplit(":", 1)
    send_to = None
    if args.send_to:
        h, pt = args.send_to.rsplit(":", 1)
        send_to = (h, int(pt))
    Path(args.log_dir).mkdir(parents=True, exist_ok=True)
    server = VehicleServer(vehicle, (host, int(port)), send_to, Path(args.log_dir) / f"vehicle-{args.index}.jsonl")
    video = RtpStreamer(args.rtp_host, VIDEO_BASE_PORT + args.index).start() if args.rtp_host else None
    print(f"fake {args.flavour} {vehicle.firmware} #{args.index} on {host}:{server.port}", flush=True)
    server.start()
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        pass
    finally:
        server.stop()
        if video:
            video.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
