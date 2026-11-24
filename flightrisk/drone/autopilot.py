"""Autopilot link: what the fleet edge needs from an open-source flight controller.

An open-source autopilot (PX4 or ArduPilot on a Pixhawk-class board) flies
itself: it holds position, follows position targets, lands, returns to
launch and runs its own failsafes. The edge on the companion computer only
tells it where to go. This module defines that boundary without naming any
SDK:

* ``AutopilotState``: one consistent, timestamped view of what the autopilot
  reports (link freshness, armed and in-air state, flight mode, GPS and home
  position, battery).
* ``AutopilotLink``: the blocking commands the edge sends (connect, arm,
  take off, go to a position, land, return to launch) and the parameter
  reads its preflight needs. ``flightrisk.drone.mavsdk_link`` implements it
  over MAVSDK; tests implement it over a simulated MAVSDK.
* ``preflight_problems``: the checks the edge makes before it lets the
  drone take off. They fail closed: anything that cannot be read is a
  problem.
* ``failsafe_problems``: the autopilot-side failsafes and geofence that must
  be configured, read from parameters, per autopilot.
* ``avoidance_problems``: whether the autopilot avoids obstacles on its own
  while it flies the edge's lanes (ArduCopter path planning; never PX4).

Flight modes use MAVSDK's ``FlightMode`` names (``HOLD``, ``LAND``,
``RETURN_TO_LAUNCH``, ``OFFBOARD`` and so on). MAVSDK reports ArduCopter's
GUIDED mode as ``OFFBOARD`` and LOITER as ``HOLD``.

Nothing here has been verified on real autopilot hardware; see
``docs/open-drone-support.md`` for what was verified and how.
"""
from __future__ import annotations

import math
from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from typing import Any, Protocol, runtime_checkable

from flightrisk.drone.autopilot_fence import FENCE_MARGIN_M
from flightrisk.drone.autopilot_fence import fence_needed_m as _fence_needed_m
from flightrisk.params import table as _registry

__all__ = [
    "ARDUPILOT",
    "AUTOPILOTS",
    "AVOIDANCE_PARAMS",
    "DEFAULT_SYSID",
    "FAILSAFE_PARAMS",
    "FAILSAFE_RULES",
    "FENCE_MARGIN_M",
    "PX4",
    "AutopilotLink",
    "AutopilotState",
    "autonomous_modes",
    "avoidance_problems",
    "failsafe_problems",
    "preflight_problems",
    "rtl_altitude_cm",
]


def _registry_default(param_id: str) -> Any:
    """The generic multirotor default of the registry row ``param_id``, looked up in the table at call time."""
    for spec in _registry.TABLE:
        if spec.id == param_id:
            return spec.defaults[_registry.G]
    raise KeyError(f"no registry row {param_id!r}")


ARDUPILOT = "ardupilot"
PX4 = "px4"
AUTOPILOTS = (ARDUPILOT, PX4)

#: 3D GPS fix (MAVLink GPS_FIX_TYPE_3D_FIX) or better.
GPS_FIX_3D = 3
DEFAULT_MIN_SATELLITES = 8


@dataclass(frozen=True)
class AutopilotState:
    """What the autopilot reported, as last seen. ``None`` means not reported (yet).

    ``telemetry_age_s`` is the age of the newest message of any kind;
    ``connected`` is false when the link was never made or was closed.
    Altitudes: ``abs_alt_m`` is above mean sea level, ``rel_alt_m`` above the
    home position.
    """

    connected: bool = False
    telemetry_age_s: float | None = None
    autopilot: str | None = None
    armed: bool | None = None
    in_air: bool | None = None
    landed_state: str | None = None
    flight_mode: str | None = None
    lat_deg: float | None = None
    lon_deg: float | None = None
    abs_alt_m: float | None = None
    rel_alt_m: float | None = None
    heading_deg: float | None = None
    battery_pct: float | None = None
    gps_fix_type: int | None = None
    satellites: int | None = None
    global_position_ok: bool | None = None
    home_position_ok: bool | None = None
    armable: bool | None = None
    home_lat_deg: float | None = None
    home_lon_deg: float | None = None
    home_abs_alt_m: float | None = None
    #: Age in seconds of each telemetry stream's last message (``position``,
    #: ``gps``, ``health``, ``battery``, ``in_air``, ``flight_mode``, ...).
    #: A stream that stopped keeps its last values; its age says so.
    stream_age_s: Mapping[str, float] = field(default_factory=dict)

    def stream_fresh(self, stream: str, stale_after_s: float) -> bool:
        """True when *stream* delivered a message within *stale_after_s* (and the link is fresh)."""
        age = self.stream_age_s.get(stream)
        return self.fresh(stale_after_s) and age is not None and age < stale_after_s

    def fresh(self, stale_after_s: float) -> bool:
        """True when connected and the newest message is younger than *stale_after_s*."""
        return (
            self.connected
            and self.telemetry_age_s is not None
            and self.telemetry_age_s < stale_after_s
        )

    @property
    def has_position(self) -> bool:
        return all(_finite(v) for v in (self.lat_deg, self.lon_deg, self.abs_alt_m, self.rel_alt_m))

    @property
    def has_home(self) -> bool:
        return all(_finite(v) for v in (self.home_lat_deg, self.home_lon_deg, self.home_abs_alt_m))


@runtime_checkable
class AutopilotLink(Protocol):
    """Blocking commands to one autopilot. Every command raises on failure or timeout.

    Implementations are thread-safe: the edge sends a land from one thread
    while another waits for a position target to be reached.

    Optional, not part of the protocol check: ``yaw_to(yaw_deg: float) ->
    None`` turns the vehicle in place to the compass heading *yaw_deg*
    (``MAV_CMD_CONDITION_YAW``, absolute, holding position) and returns once
    the autopilot accepted it. ArduCopter ignores the yaw of a reposition, so
    ``MavlinkFleetDrone`` needs it to turn an ArduCopter to face each move
    for stepped obstacle sensing. No link implements it yet, and it has not
    been verified on an autopilot.
    """

    address: str

    def connect(self) -> None: ...
    def disconnect(self) -> None: ...
    def state(self) -> AutopilotState: ...
    def arm(self) -> None: ...
    def takeoff(self, altitude_m: float) -> None: ...
    def goto(self, lat_deg: float, lon_deg: float, abs_alt_m: float, yaw_deg: float) -> None: ...
    def land(self) -> None: ...
    def return_to_launch(self) -> None: ...
    def set_speed(self, speed_mps: float) -> None: ...
    def get_param(self, name: str) -> float | None: ...


def _finite(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


# ---------------------------------------------------------------------------
# Flight modes
# ---------------------------------------------------------------------------

#: Modes the edge itself puts each autopilot in. Any other mode while the
#: drone flies means someone else has control: an RC pilot flipped the mode
#: switch, or a ground control station changed it. ArduCopter's GUIDED shows
#: as OFFBOARD in MAVSDK; its LOITER shows as HOLD and is a pilot mode, so
#: HOLD is not in the ArduPilot set. PX4 enters HOLD after a takeoff and
#: while it repositions, so it is in the PX4 set.
_AUTONOMOUS_MODES = {
    ARDUPILOT: frozenset({"OFFBOARD", "TAKEOFF", "LAND", "RETURN_TO_LAUNCH"}),
    PX4: frozenset({"TAKEOFF", "HOLD", "LAND", "RETURN_TO_LAUNCH", "OFFBOARD"}),
}


def autonomous_modes(autopilot: str | None) -> frozenset[str]:
    """The flight modes the edge uses on *autopilot* (empty for an unknown autopilot)."""
    return _AUTONOMOUS_MODES.get(autopilot or "", frozenset())


# ---------------------------------------------------------------------------
# Failsafe parameters
# ---------------------------------------------------------------------------
#
# Parameter meanings are taken from the parameter references:
#   ArduCopter: https://ardupilot.org/copter/docs/parameters.html
#     (FENCE_ENABLE, FENCE_TYPE, FENCE_ACTION, FENCE_RADIUS, FENCE_ALT_MAX,
#     FENCE_ALT_MAX_TP, BATT_FS_LOW_ACT, BATT_FS_CRT_ACT, BATT_LOW_VOLT, BATT_LOW_MAH,
#     BATT_ARM_VOLT, FS_THR_ENABLE, RTL_ALT_M / RTL_ALT, MAV_SYSID / SYSID_THISMAV)
#   PX4: https://docs.px4.io/main/en/advanced_config/parameter_reference.html
#     (GF_ACTION, GF_MAX_HOR_DIST, GF_MAX_VER_DIST, COM_LOW_BAT_ACT,
#     NAV_RCL_ACT, NAV_DLL_ACT, RTL_RETURN_ALT, MAV_SYS_ID)
# Only values that make the aircraft land or return are accepted: "report
# only" or "warning" does nothing, "hold" hovers until something else acts,
# and "terminate" or "disarm" stops the motors in the air.

#: ArduCopter FENCE_TYPE bits: 1 max altitude, 2 circle, 4 polygon, 8 min altitude.
_AP_FENCE_ALT_MAX_BIT = 1
_AP_FENCE_CIRCLE_BIT = 2
#: ArduCopter 4.7 FENCE_ALT_MAX_TP, the frame of FENCE_ALT_MAX: 0 above sea level, 1 above home (the
#: default), 2 above the EKF origin, 3 above terrain. The check reads FENCE_ALT_MAX as metres above home,
#: so only 1 is accepted. Copter 4.6 has no such parameter and its FENCE_ALT_MAX is always above home.
#: Source, ArduPilot tag Copter-4.7.3: libraries/AC_Fence/AC_Fence.cpp lines 168-173
#: (https://raw.githubusercontent.com/ArduPilot/ardupilot/Copter-4.7.3/libraries/AC_Fence/AC_Fence.cpp).
_AP_FENCE_ALT_FRAME_ABOVE_HOME = 1
#: ArduCopter FENCE_ACTION: 0 report only (refused); 1 RTL or land; 2 always
#: land; 3 SmartRTL or RTL or land; 4 brake or land; 5 SmartRTL or land.
_AP_FENCE_ACTIONS = frozenset({1, 2, 3, 4, 5})
#: ArduCopter BATT_FS_LOW_ACT / BATT_FS_CRT_ACT: 0 none and 5 terminate are
#: refused; 1 land, 2 RTL, 3 SmartRTL or RTL, 4 SmartRTL or land,
#: 6 DO_LAND_START or RTL, 7 brake or land.
_AP_BATT_ACTIONS = frozenset({1, 2, 3, 4, 6, 7})
#: ArduCopter FS_THR_ENABLE (RC loss): 0 disabled and 2 (continue a mission)
#: are refused; 1 RTL, 3 land, 4 SmartRTL or RTL, 5 SmartRTL or land,
#: 6 DO_LAND_START or RTL, 7 brake or land.
_AP_RC_LOSS_ACTIONS = frozenset({1, 3, 4, 5, 6, 7})
#: PX4 GF_ACTION: 0 none, 1 warning and 4 terminate are refused; 2 hold,
#: 3 return, 5 land.
_PX4_FENCE_ACTIONS = frozenset({2, 3, 5})
#: PX4 COM_LOW_BAT_ACT: 0 warning only is refused; 2 land, 3 return at
#: critical then land at emergency.
_PX4_BATT_ACTIONS = frozenset({2, 3})
#: PX4 NAV_RCL_ACT / NAV_DLL_ACT: 0 disabled, 1 hold (hovers), 5 terminate,
#: 6 disarm are refused; 2 return, 3 land.
_PX4_LOSS_ACTIONS = frozenset({2, 3})

# FENCE_MARGIN_M, the margin by which the autopilot's own horizontal fence must
# contain the edge's square geofence, lives in flightrisk.drone.autopilot_fence
# and is imported above.
#: Regulatory ceiling (AGL) no altitude fence may exceed, in metres: the
#: registry's regulatory altitude cap, converted from centimetres.
MAX_FENCE_ALT_M = _registry_default("regulatory.altitude_cap_cm") / 100.0
#: The system id every factory autopilot uses.
DEFAULT_SYSID = 1

#: ArduCopter parameters renamed in a firmware release, as (new name, new factor, old name, old factor).
#: Each factor converts that parameter's unit to the unit the checks use (centimetres for altitudes).
#: The new name is read first and the old name only when the new one cannot be read, so firmware from
#: before and after the rename both pass; when neither can be read the value is unreadable and the
#: check fails closed. A later rename is one more line here.
#: Sources, ArduPilot tag Copter-4.7.3:
#:   RTL_ALT (cm) became RTL_ALT_M (m): ArduCopter/mode_rtl.cpp lines 8-15 and 65
#:   (https://raw.githubusercontent.com/ArduPilot/ardupilot/Copter-4.7.3/ArduCopter/mode_rtl.cpp).
#:   SYSID_THISMAV became MAV_SYSID: ArduCopter/Parameters.cpp line 40 and
#:   libraries/GCS_MAVLink/GCS.cpp line 43.
_AP_RENAMED: tuple[tuple[str, float, str, float], ...] = (
    ("RTL_ALT_M", 100.0, "RTL_ALT", 1.0),
    ("MAV_SYSID", 1.0, "SYSID_THISMAV", 1.0),
)


def _ap_names(old: str) -> tuple[tuple[str, float], ...]:
    """The (name, factor) pairs to read for the ArduCopter 4.6 parameter *old*: its new name first, then *old*."""
    for new_name, new_factor, old_name, old_factor in _AP_RENAMED:
        if old_name == old:
            return ((new_name, new_factor), (old_name, old_factor))
    return ((old, 1.0),)


#: Where each autopilot keeps its return altitude, as (name, factor to centimetres) pairs in read order.
_RETURN_ALTITUDE_PARAMS: dict[str, tuple[tuple[str, float], ...]] = {
    ARDUPILOT: _ap_names("RTL_ALT"),
    PX4: (("RTL_RETURN_ALT", 100.0),),
}
#: Where each autopilot keeps its MAVLink system id, as (name, factor) pairs in read order.
_SYSTEM_ID_PARAMS: dict[str, tuple[tuple[str, float], ...]] = {
    ARDUPILOT: _ap_names("SYSID_THISMAV"),
    PX4: (("MAV_SYS_ID", 1.0),),
}


def _read_first(read: Callable[[str], float | None], names: tuple[tuple[str, float], ...]) -> tuple[float | None, str]:
    """The first readable value among *names*, times its factor, and the name it was read from.

    Returns (None, "NEW / OLD") when none can be read, so a message names every name tried.
    """
    for name, factor in names:
        value = read(name)
        if _finite(value):
            return float(value) * factor, name
    return None, " / ".join(name for name, _ in names)


#: Every parameter the checks read, per autopilot (read once, then cached).
FAILSAFE_PARAMS: dict[str, tuple[str, ...]] = {
    ARDUPILOT: (
        "FENCE_ENABLE", "FENCE_TYPE", "FENCE_ACTION", "FENCE_RADIUS", "FENCE_ALT_MAX", "FENCE_ALT_MAX_TP",
        "BATT_FS_LOW_ACT", "BATT_FS_CRT_ACT", "BATT_LOW_VOLT", "BATT_LOW_MAH", "BATT_ARM_VOLT", "FS_THR_ENABLE",
        *(name for new_name, _, old_name, _ in _AP_RENAMED for name in (new_name, old_name)),
    ),
    PX4: (
        "GF_ACTION", "GF_MAX_HOR_DIST", "GF_MAX_VER_DIST", "COM_LOW_BAT_ACT", "NAV_RCL_ACT", "NAV_DLL_ACT",
        "RTL_RETURN_ALT", "MAV_SYS_ID",
    ),
}

#: Kept for callers that list the rules; the checks themselves are in ``failsafe_problems``.
FAILSAFE_RULES = FAILSAFE_PARAMS


def _int_in(value: float | None, allowed: frozenset[int]) -> bool:
    return value is not None and float(value).is_integer() and int(value) in allowed


def failsafe_problems(
    autopilot: str | None,
    read: Callable[[str], float | None],
    *,
    geofence_cm: float | None = None,
    ceiling_cm: float | None = None,
    slot_cm: float | None = None,
    sysid: int | None = DEFAULT_SYSID,
) -> list[str]:
    """Required autopilot settings that are missing or unsafe, as operator-facing text. Fails closed.

    *read* returns a parameter's value, or None when it does not exist or
    cannot be read; an unreadable parameter is a problem. With the edge's
    *geofence_cm*, *ceiling_cm* and *slot_cm* the autopilot's fence must
    contain the edge's geofence, its altitude fence must be above the
    ceiling (and at most 120 m), and its return altitude must be at or below
    the slot, whatever the edge's own failsafe action: the autopilot's own
    RC-loss and battery failsafes return by themselves. With *sysid* the
    autopilot's system id must match.
    """
    if autopilot not in AUTOPILOTS:
        return [f"autopilot type unknown ({autopilot!r}); cannot check its failsafes"]
    problems: list[str] = []

    def value(name: str) -> float | None:
        v = read(name)
        return float(v) if _finite(v) else None

    def need(name: str, allowed: frozenset[int], what: str) -> None:
        v = value(name)
        if v is None:
            problems.append(f"cannot read {name}; need {what}")
        elif not _int_in(v, allowed):
            problems.append(f"{name}={v:g}; need one of {sorted(allowed)} ({what})")

    fence_needed_m = _fence_needed_m(geofence_cm)
    ceiling_m = None if ceiling_cm is None else ceiling_cm / 100.0

    if autopilot == ARDUPILOT:
        enable = value("FENCE_ENABLE")
        if enable != 1:
            problems.append(f"FENCE_ENABLE={'unreadable' if enable is None else f'{enable:g}'}; need 1 (autopilot fence on)")
        ftype = value("FENCE_TYPE")
        if ftype is None or not float(ftype).is_integer():
            problems.append("cannot read FENCE_TYPE; need the circle (2) and max-altitude (1) fences")
        else:
            bits = int(ftype)
            if not bits & _AP_FENCE_CIRCLE_BIT:
                problems.append(f"FENCE_TYPE={bits}; need the circle fence (bit 2) so its radius can be checked")
            if not bits & _AP_FENCE_ALT_MAX_BIT:
                problems.append(f"FENCE_TYPE={bits}; need the max-altitude fence (bit 1)")
        need("FENCE_ACTION", _AP_FENCE_ACTIONS, "a fence breach must land or return")
        radius = value("FENCE_RADIUS")
        if radius is None:
            problems.append("cannot read FENCE_RADIUS")
        elif fence_needed_m is not None and radius < fence_needed_m:
            problems.append(f"FENCE_RADIUS={radius:g} m is inside the edge geofence; need at least {fence_needed_m:.0f} m")
        alt_max = value("FENCE_ALT_MAX")
        if alt_max is None:
            problems.append("cannot read FENCE_ALT_MAX")
        elif alt_max > MAX_FENCE_ALT_M or (ceiling_m is not None and alt_max <= ceiling_m):
            low = "" if ceiling_m is None else f"above the {ceiling_m:g} m ceiling and "
            problems.append(f"FENCE_ALT_MAX={alt_max:g} m; need {low}at most {MAX_FENCE_ALT_M:g} m")
        # Copter 4.7 can make FENCE_ALT_MAX relative to sea level, the EKF origin or terrain. A missing
        # FENCE_ALT_MAX_TP is accepted only when the vehicle answers to the 4.6 return-altitude name and not
        # to the 4.7 one, so a 4.7 vehicle whose FENCE_ALT_MAX_TP cannot be read is refused.
        alt_frame = read("FENCE_ALT_MAX_TP")
        absent_on_46 = alt_frame is None and value("RTL_ALT_M") is None and value("RTL_ALT") is not None
        if not absent_on_46 and (not _finite(alt_frame) or float(alt_frame) != _AP_FENCE_ALT_FRAME_ABOVE_HOME):
            shown = "unreadable" if not _finite(alt_frame) else f"{float(alt_frame):g}"
            problems.append(
                f"FENCE_ALT_MAX_TP={shown}; FENCE_ALT_MAX_TP must be 1 (altitude above home), "
                "because FENCE_ALT_MAX is checked as metres above home"
            )
        need("BATT_FS_LOW_ACT", _AP_BATT_ACTIONS, "low battery must land or return; 5 terminates")
        need("BATT_FS_CRT_ACT", _AP_BATT_ACTIONS, "critical battery must land or return; 5 terminates")
        thresholds = [v for v in (value("BATT_LOW_VOLT"), value("BATT_LOW_MAH")) if v is not None]
        if not any(v > 0 for v in thresholds):
            problems.append("need BATT_LOW_VOLT or BATT_LOW_MAH above 0 (low-battery threshold)")
        arm_volt = value("BATT_ARM_VOLT")
        if arm_volt is None or arm_volt <= 0:
            # ArduPilot's remaining percentage counts mAh since boot, so a
            # half-empty pack reads 100%: arming must check the voltage.
            problems.append("need BATT_ARM_VOLT above 0 (a partly used pack reads 100% after boot)")
        need("FS_THR_ENABLE", _AP_RC_LOSS_ACTIONS, "RC loss must land or return")
    else:
        need("GF_ACTION", _PX4_FENCE_ACTIONS, "a fence breach must hold, return or land")
        hor = value("GF_MAX_HOR_DIST")
        if hor is None or hor <= 0:
            problems.append("need GF_MAX_HOR_DIST above 0 (horizontal autopilot fence)")
        elif fence_needed_m is not None and hor < fence_needed_m:
            problems.append(f"GF_MAX_HOR_DIST={hor:g} m is inside the edge geofence; need at least {fence_needed_m:.0f} m")
        ver = value("GF_MAX_VER_DIST")
        if ver is None or ver <= 0 or ver > MAX_FENCE_ALT_M or (ceiling_m is not None and ver <= ceiling_m):
            low = "" if ceiling_m is None else f"above the {ceiling_m:g} m ceiling and "
            shown = "unreadable" if ver is None else f"{ver:g} m"
            problems.append(f"GF_MAX_VER_DIST={shown}; need {low}at most {MAX_FENCE_ALT_M:g} m")
        need("COM_LOW_BAT_ACT", _PX4_BATT_ACTIONS, "low battery must land or return")
        need("NAV_RCL_ACT", _PX4_LOSS_ACTIONS, "RC loss must return or land; 1 hovers, 5 and 6 stop the motors")
        need("NAV_DLL_ACT", _PX4_LOSS_ACTIONS, "data-link loss must return or land; 1 hovers, 5 and 6 stop the motors")

    rtl_cm, rtl_name = _read_first(value, _RETURN_ALTITUDE_PARAMS[autopilot])
    if rtl_cm is None:
        problems.append(f"cannot read {rtl_name} (return altitude)")
    elif slot_cm is not None and rtl_cm > slot_cm + 1e-6:
        problems.append(
            f"{rtl_name} return altitude {rtl_cm / 100:g} m is above this drone's slot {slot_cm / 100:g} m; "
            "the autopilot's own RC-loss or battery return would climb through other slots (set it at or below "
            "the slot; 0 returns at the current height)"
        )
    if sysid is not None:
        found, sysid_name = _read_first(value, _SYSTEM_ID_PARAMS[autopilot])
        if found is None:
            problems.append(f"cannot read {sysid_name} (system id)")
        elif int(found) != int(sysid):
            problems.append(f"autopilot system id is {found:g}, expected {sysid} (--mavlink-sysid)")
    return problems


# ---------------------------------------------------------------------------
# Onboard obstacle avoidance
# ---------------------------------------------------------------------------
#
# What the autopilot does by itself while the edge flies reposition targets
# (design: .claude/build/obstacle/design.md section 5):
#   ArduCopter path planning, BendyRuler (OA_TYPE 1) or Dijkstra (2), or both
#     (3), applies in GUIDED, AUTO and RTL, with OA_MARGIN_MAX as the keep-out
#     distance and OA_BR_LOOKAHEAD as the probe distance, fed by a proximity
#     source (PRX1_TYPE, or MAVLink DISTANCE_SENSOR / OBSTACLE_DISTANCE_3D):
#     https://ardupilot.org/copter/docs/common-oa-bendyruler.html
#     Simple avoidance (AVOID_ENABLE) works only in AltHold and Loiter, so it
#     does not protect the edge's lanes and is not checked:
#     https://ardupilot.org/copter/docs/common-simple-object-avoidance.html
#   PX4 collision prevention (CP_DIST and friends) runs in Position mode only:
#     https://docs.px4.io/main/en/computer_vision/collision_prevention.html
#     The edge's reposition flight is not Position mode, so PX4 is never
#     reported as avoiding.
# The parameter names and the thresholds below come from those pages. Nothing
# here has been checked against a real autopilot; docs/open-drone-support.md
# lists what is verified.

#: ArduCopter OA_TYPE values that plan a path in GUIDED: 1 BendyRuler, 2 Dijkstra, 3 both.
_AP_OA_TYPES = frozenset({1, 2, 3})
#: OA_TYPE values that include BendyRuler (which uses OA_BR_LOOKAHEAD).
_AP_OA_BENDY_TYPES = frozenset({1, 3})
#: Smallest keep-out distance (OA_MARGIN_MAX, metres) that counts as avoidance,
#: from the registry row in centimetres.
MIN_OA_MARGIN_M = _registry_default("avoid.autopilot_min_margin_cm") / 100.0
#: Smallest BendyRuler probe distance (OA_BR_LOOKAHEAD, metres), from the
#: registry row in centimetres.
MIN_OA_LOOKAHEAD_M = _registry_default("avoid.autopilot_min_lookahead_cm") / 100.0

#: Every parameter ``avoidance_problems`` reads, per autopilot. PX4 has none:
#: it is never reported as avoiding, whatever its parameters say.
AVOIDANCE_PARAMS: dict[str, tuple[str, ...]] = {
    ARDUPILOT: ("OA_TYPE", "PRX1_TYPE", "OA_MARGIN_MAX", "OA_BR_LOOKAHEAD"),
    PX4: (),
}


def avoidance_problems(values: Mapping[str, float | None], autopilot: str | None) -> list[str]:
    """Why the autopilot does not avoid obstacles on the edge's lanes, as operator text (empty when it does).

    *values* maps parameter names (``AVOIDANCE_PARAMS``) to the value read,
    or None when it does not exist or could not be read; an unreadable
    parameter is a problem (fails closed). ArduPilot needs path planning on
    (``OA_TYPE`` 1, 2 or 3), a proximity source (``PRX1_TYPE`` not 0), a
    keep-out distance of at least ``MIN_OA_MARGIN_M`` and, with BendyRuler, a
    probe distance of at least ``MIN_OA_LOOKAHEAD_M``. PX4 always has a
    problem: its collision prevention does not run in the mode the edge flies.
    Whether a configured ArduCopter really stops short of an obstacle has not
    been flown.
    """
    if autopilot == PX4:
        return ["PX4 has no onboard avoidance here: its collision prevention runs in Position mode only, "
                "and the edge flies reposition targets"]
    if autopilot != ARDUPILOT:
        return [f"autopilot type unknown ({autopilot!r}); cannot check its obstacle avoidance"]
    problems: list[str] = []

    def value(name: str) -> float | None:
        v = values.get(name)
        return float(v) if _finite(v) else None

    oa_type = value("OA_TYPE")
    if oa_type is None:
        problems.append("cannot read OA_TYPE; need 1 (BendyRuler), 2 (Dijkstra) or 3 (both)")
    elif not _int_in(oa_type, _AP_OA_TYPES):
        problems.append(f"OA_TYPE={oa_type:g}; need 1 (BendyRuler), 2 (Dijkstra) or 3 (both) so GUIDED plans around obstacles")
    prx = value("PRX1_TYPE")
    if prx is None:
        problems.append("cannot read PRX1_TYPE; need a proximity source (not 0)")
    elif prx == 0:
        problems.append("PRX1_TYPE=0; need a proximity source (lidar, rangefinders or MAVLink distance messages)")
    margin = value("OA_MARGIN_MAX")
    if margin is None:
        problems.append("cannot read OA_MARGIN_MAX")
    elif margin < MIN_OA_MARGIN_M:
        problems.append(f"OA_MARGIN_MAX={margin:g} m; need at least {MIN_OA_MARGIN_M:g} m")
    if oa_type is not None and _int_in(oa_type, _AP_OA_BENDY_TYPES):
        lookahead = value("OA_BR_LOOKAHEAD")
        if lookahead is None:
            problems.append("cannot read OA_BR_LOOKAHEAD")
        elif lookahead < MIN_OA_LOOKAHEAD_M:
            problems.append(f"OA_BR_LOOKAHEAD={lookahead:g} m; need at least {MIN_OA_LOOKAHEAD_M:g} m")
    return problems


def rtl_altitude_cm(autopilot: str | None, read: Callable[[str], float | None]) -> float | None:
    """The autopilot's return-to-launch altitude in centimetres above home, or None if unreadable.

    ArduPilot reads ``RTL_ALT_M`` (metres, Copter 4.7 and later) first, then ``RTL_ALT`` (centimetres).
    """
    names = _RETURN_ALTITUDE_PARAMS.get(autopilot or "")
    return None if names is None else _read_first(read, names)[0]


# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------


def preflight_problems(
    state: AutopilotState,
    *,
    stale_after_s: float,
    min_satellites: int = DEFAULT_MIN_SATELLITES,
    param_problems: list[str] | None = None,
) -> list[str]:
    """Why the autopilot is not ready for an edge-commanded takeoff (empty when ready).

    Fails closed: a value that was never reported counts as not ready. The
    checks are the link (fresh telemetry), a known autopilot type, a 3D GPS
    fix with at least *min_satellites*, the autopilot's own global-position
    and home-position health flags, a battery reading, the
    autopilot's own arming checks (``armable``), and *param_problems* (the
    failsafe checks, read separately because parameter reads are slow).
    """
    if not state.connected:
        return ["autopilot not connected"]
    if not state.fresh(stale_after_s):
        age = state.telemetry_age_s
        return [f"autopilot telemetry stale ({'never received' if age is None else f'{age:.0f} s old'})"]
    problems: list[str] = []
    if state.stream_age_s:
        # A stream that ended keeps its last values; refuse on stale ones.
        stale = [name for name in ("position", "gps", "health", "battery")
                 if not state.stream_fresh(name, stale_after_s)]
        if stale:
            problems.append(f"telemetry stale or missing: {', '.join(stale)}")
    if state.autopilot not in AUTOPILOTS:
        problems.append("autopilot type unknown (PX4 or ArduPilot required)")
    fix = state.gps_fix_type
    if fix is None or fix < GPS_FIX_3D:
        problems.append(f"no 3D GPS fix (fix type {fix})")
    sats = state.satellites
    if sats is None or sats < min_satellites:
        problems.append(f"{sats} GPS satellites, need {min_satellites}")
    if state.global_position_ok is not True:
        problems.append("autopilot reports no global position estimate")
    # ArduPilot SITL reports the home-position health flag but MAVSDK's home
    # stream can stay silent (verified in SITL), so the flag is what counts.
    if state.home_position_ok is not True:
        problems.append("home position not set")
    if not state.has_position:
        problems.append("no position reported")
    if not _finite(state.battery_pct):
        problems.append("battery level unknown")
    if state.armable is not True:
        problems.append("autopilot arming checks fail (not armable)")
    if param_problems:
        problems.extend(param_problems)
    return problems


def params_reader(params: Mapping[str, float]) -> Callable[[str], float | None]:
    """A *read* function over a mapping, for tests and cached parameter sets."""
    return lambda name: params.get(name)
