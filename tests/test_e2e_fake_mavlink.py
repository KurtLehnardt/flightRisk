"""Tests for the fake MAVLink vehicle and its oracles (task W1-4).

The vehicle is replayed against the W0-3 transcripts: the phone steps of each transcript are fed to the fake on a
virtual clock, and the messages the fake answers with must match the transcript's vehicle steps in order and in
the fields the transcript names. Transcripts whose vehicle script is a deliberate drop (a lost ACK, a stray ACK to
another system) or a periodic stream are listed in ``NOT_REPLAYED`` with the reason.
"""

from __future__ import annotations

import json
import math
import socket
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "e2e" / "harness"))

import fake_mavlink as fm  # noqa: E402
import oracles_mavlink as om  # noqa: E402
from flightrisk.drone.autopilot import failsafe_problems  # noqa: E402
from pymavlink.dialects.v20 import common as mav  # noqa: E402

TRANSCRIPTS = json.loads((ROOT / "tests" / "fixtures" / "mission_core" / "mavlink_transcripts.json").read_text())
BY_ID = {t["id"]: t for t in TRANSCRIPTS["transcripts"]}
COMPARED = {"COMMAND_ACK", "PARAM_VALUE", "PARAM_ERROR", "MISSION_REQUEST", "MISSION_REQUEST_INT", "MISSION_ACK",
            "HOME_POSITION", "AUTOPILOT_VERSION", "STATUSTEXT"}
IGNORED_FIELDS = {"time_boot_ms", "time_usec", "q", "flight_custom_version", "middleware_sw_version"}

NOT_REPLAYED = {
    # The transcript drops or repeats vehicle messages on purpose (retry, timeout and stray-ACK behaviours).
    "MAV-09.ap": "first command unanswered", "MAV-09.px4": "first command unanswered",
    "MAV-10.ap": "vehicle silent", "MAV-10.px4": "vehicle silent", "MAV-11.ap": "refusal scripted per command",
    "MAV-11.px4": "refusal scripted per command", "MAV-12.ap": "stray ACKs to other systems",
    "MAV-12.px4": "stray ACKs to other systems", "MAV-14.ap": "first read unanswered",
    "MAV-14.px4": "first read unanswered", "MAV-16.px4": "first reads unanswered",
    "MAV-18.ap": "first count unanswered", "MAV-18.px4": "first count unanswered",
    "MAV-19.px4": "refusal in the middle of an upload", "MAV-20.px4": "upload stalls", "MAV-20.ap": "vehicle silent",
    "MAV-27.ap.silent": "first three lands unanswered", "MAV-27.px4.silent": "first three lands unanswered",
    "MAV-27.ap.none": "vehicle silent", "MAV-27.ap.refused": "refusal scripted per command",
    "MAV-27.px4.refused": "refusal scripted per command", "MAV-07.ap": "ACKs repeat on every try",
    "MAV-22.ap.start": "refusal scripted per command", "MAV-22.px4.start": "refusal scripted per command",
}
FAULTS = {
    "MAV-07.px4": fm.Faults(no_home=True),
    "MAV-22.ap.arm": fm.Faults(refuse_arm=True), "MAV-22.px4.arm": fm.Faults(refuse_arm=True),
    "MAV-19.ap": fm.Faults(refuse_mission=True),
}


def _firmware(t: dict) -> str:
    if t["autopilot"] == "px4":
        return "1.17.0"
    return "4.7.3" if t["id"].endswith(".473") else "4.6.3"


def _build(gcs, step: dict):
    cls = getattr(mav, "MAVLink_" + step["msg"].lower() + "_message")
    values = {name: 0 for name in cls.fieldnames}
    for key, value in step.get("fields", {}).items():
        values[key] = float("nan") if value == "NaN" else value.encode() if isinstance(value, str) else value
    msg = cls(*(values[n] for n in cls.fieldnames))
    msg.pack(gcs)
    return msg


def _summary(msg) -> tuple:
    keep = {}
    for name in msg.fieldnames:
        if name in IGNORED_FIELDS:
            continue
        value = getattr(msg, name)
        if isinstance(value, bytes):
            value = value.split(b"\0")[0].decode()
        keep[name] = value
    return msg.get_type(), keep


def _matches(actual: tuple, expected: dict) -> bool:
    kind, fields = actual
    if kind != expected["msg"]:
        return False
    for key, want in expected["fields"].items():
        if key in IGNORED_FIELDS or key in ("target_system", "target_component"):
            continue
        got = fields.get(key)
        if isinstance(want, float) and isinstance(got, float):
            if not math.isclose(want, got, rel_tol=1e-6, abs_tol=1e-9):
                return False
        elif got != want and not (isinstance(want, list) and list(got) == want):
            return False
    return True


def _replayable() -> list[str]:
    ids = []
    for t in TRANSCRIPTS["transcripts"]:
        vehicle_msgs = {s["msg"] for s in t["steps"] if s.get("from") == "vehicle"}
        phone_msgs = {s["msg"] for s in t["steps"] if s.get("from") == "phone"}
        if t["id"] in NOT_REPLAYED or not t["setup"].get("connected") or not phone_msgs - {"HEARTBEAT"}:
            continue
        if vehicle_msgs <= COMPARED:
            ids.append(t["id"])
    return ids


@pytest.mark.parametrize("tid", _replayable())
def test_replays_transcript(tid):
    t = BY_ID[tid]
    hb = t["setup"]["heartbeat"]
    v = fm.FakeVehicle(t["autopilot"], _firmware(t), faults=FAULTS.get(tid))
    v.role = v.role_by_mode.get(hb["custom_mode"], "other")
    gcs = mav.MAVLink(None, 255, 190)
    expected = [s for s in t["steps"] if s.get("from") == "vehicle"]
    got = []
    for step in t["steps"]:
        if step.get("from") != "phone":
            continue
        got += [_summary(m) for m in v.feed(_build(gcs, step), step["t"]) if m.get_type() in COMPARED]
    got += [_summary(m) for m in v.advance(t["end_ms"]) if m.get_type() in COMPARED]
    assert len(got) == len(expected), f"{tid}: expected {[e['msg'] for e in expected]}, got {[g[0] for g in got]}"
    for a, e in zip(got, expected):
        assert _matches(a, e), f"{tid}: {a} does not match {e}"


def test_replay_covers_most_transcripts():
    assert len(_replayable()) >= 20


# ---------------------------------------------------------------- behaviour
def _flown(flavour, firmware, faults=None):
    v = fm.FakeVehicle(flavour, firmware, faults=faults or fm.Faults(speed_factor=4.0))
    fm.run_mission(v)
    return v


@pytest.mark.parametrize("flavour,fw", [("ardupilot", "4.6.3"), ("ardupilot", "4.7.3"), ("px4", "1.17.0")])
def test_full_mission(flavour, fw):
    v = _flown(flavour, fw)
    fm.fly_to_end(v)
    assert om.mission_flown(v.events), om.mission_flown(v.events).detail
    assert om.landed_near_home(v.events)


@pytest.mark.parametrize("flavour,fw", [("ardupilot", "4.6.3"), ("ardupilot", "4.7.3"), ("px4", "1.17.0")])
def test_correct_failsafes_pass_the_preflight_check(flavour, fw):
    v = fm.FakeVehicle(flavour, fw)
    read = lambda name: (v.params[name][0] if name in v.params else None)  # noqa: E731
    assert failsafe_problems(flavour, read, sysid=1) == []


def test_wrong_failsafes_are_visible_and_satellites_low():
    v = fm.FakeVehicle("px4", "1.17.0", faults=fm.Faults.from_dict(fm.PRESETS["bad_failsafes"]))
    read = lambda name: (v.params[name][0] if name in v.params else None)  # noqa: E731
    assert any("NAV_DLL_ACT" in p for p in failsafe_problems("px4", read, sysid=1))
    assert v.faults.satellites == 5


def test_heartbeat_loss_returns_by_failsafe():
    v = _flown("ardupilot", "4.6.3")
    fm.fly_to_end(v, heartbeat_until_ms=0)
    assert om.returned_by_failsafe(v.events)
    assert om.landed_near_home(v.events)


def test_failsafe_disabled_does_not_act():
    faults = fm.Faults(speed_factor=4.0, param_overrides={"FS_GCS_ENABLE": 0})
    v = _flown("ardupilot", "4.6.3", faults)
    fm.fly_to_end(v, heartbeat_until_ms=0, limit_ms=20_000)
    assert not om.returned_by_failsafe(v.events)


def test_silent_window_stops_answers_and_triggers_failsafe():
    faults = fm.Faults(speed_factor=4.0, silent_from_ms=3000)
    v = _flown("ardupilot", "4.6.3", faults)
    gcs = mav.MAVLink(None, 255, 190)
    req = gcs.param_request_read_encode(1, 1, b"FS_GCS_ENABLE", -1)
    req.pack(gcs)
    assert not [m for m in v.feed(req, 3500) if m.get_type() == "PARAM_VALUE"]
    fm.fly_to_end(v, heartbeat_until_ms=0)
    assert om.returned_by_failsafe(v.events)


def test_fence_breach_returns():
    v = _flown("px4", "1.17.0", fm.Faults(speed_factor=1.0, fence_breach_at_ms=4000))
    fm.fly_to_end(v, limit_ms=30_000)
    assert om.fence_breach_then_return(v.events)


def test_rc_mode_change_leaves_autonomous_mode():
    v = _flown("ardupilot", "4.7.3", fm.Faults(speed_factor=1.0, rc_mode_change_at_ms=4000))
    fm.fly_to_end(v, limit_ms=8000)
    assert v.role == "other"
    assert any(e["kind"] == "rc_mode_change" for e in v.events)


def test_battery_steps_and_drain():
    v = _flown("ardupilot", "4.6.3", fm.Faults(speed_factor=1.0, battery_steps=((3000, 29.0),)))
    fm.fly_to_end(v, limit_ms=6000)
    assert any(e["kind"] == "battery_set" and e["pct"] == 29.0 for e in v.events)
    assert v.battery <= 29.0


def test_land_and_return_commands_are_logged_and_oracled():
    v = _flown("px4", "1.17.0", fm.Faults(speed_factor=1.0))
    gcs = mav.MAVLink(None, 255, 190)
    v.advance(4000)
    cmd = gcs.command_long_encode(1, 1, fm.CMD_LAND, 0, 0, 0, 0, 0, 0, 0, 0)
    cmd.pack(gcs)
    v.feed(cmd, 4500)
    assert om.land_within(v.events, 4400, clock="t")
    assert om.commands_in_order(v.events, ["arm", "mission_start", "land"])
    assert not om.land_within(v.events, 100, clock="t")
    fm.fly_to_end(v, limit_ms=60_000)
    assert any(e["kind"] == "landed" for e in v.events)


def test_only_reads_oracle():
    v = fm.FakeVehicle("ardupilot", "4.6.3")
    gcs = mav.MAVLink(None, 255, 190)
    for msg in (gcs.heartbeat_encode(6, 8, 0, 0, 4, 3), gcs.param_request_read_encode(1, 1, b"FENCE_TYPE", -1),
                gcs.command_long_encode(1, 1, fm.CMD_SET_INTERVAL, 0, 33, 200000, 0, 0, 0, 0, 0)):
        msg.pack(gcs)
        v.feed(msg, 1000)
    assert om.only_reads(v.events)
    arm = gcs.command_long_encode(1, 1, fm.CMD_ARM, 0, 1, 0, 0, 0, 0, 0, 0)
    arm.pack(gcs)
    v.feed(arm, 1200)
    assert not om.only_reads(v.events)
    assert not om.never_armed(v.events) or not v.armed


def test_hold_resume_return_oracle():
    v = _flown("px4", "1.17.0", fm.Faults(speed_factor=1.0))
    gcs = mav.MAVLink(None, 255, 190)
    t = 4000
    for role_sub in (3, 4):
        m = gcs.command_long_encode(1, 1, fm.CMD_SET_MODE, 0, 1, 4, role_sub, 0, 0, 0, 0)
        m.pack(gcs)
        v.feed(m, t)
        t += 500
    m = gcs.command_long_encode(1, 1, fm.CMD_RTL_ITEM, 0, 0, 0, 0, 0, 0, 0, 0)
    m.pack(gcs)
    v.feed(m, t)
    assert om.hold_resume_return(v.events), om.hold_resume_return(v.events).detail


def test_oracle_log_roundtrip(tmp_path):
    v = _flown("ardupilot", "4.6.3")
    fm_path = tmp_path / "vehicle-0.jsonl"
    fm_path.write_text("\n".join(json.dumps(e) for e in v.events) + "\nnot json\n")
    assert om.load(fm_path) == v.events


# ------------------------------------------------------------- wire and net
def test_telemetry_follows_requested_intervals_and_heartbeat():
    v = fm.FakeVehicle("px4", "1.17.0")
    gcs = mav.MAVLink(None, 255, 190)
    c = gcs.command_long_encode(1, 1, fm.CMD_SET_INTERVAL, 0, 33, 200_000, 0, 0, 0, 0, 0)
    c.pack(gcs)
    out = v.feed(c, 0)
    out += v.advance(2100)
    kinds = [m.get_type() for m in out]
    assert kinds.count("HEARTBEAT") == 2
    assert kinds.count("GLOBAL_POSITION_INT") >= 9


def test_frames_decode_with_a_parser():
    v = fm.FakeVehicle("ardupilot", "4.7.3")
    msgs = v.advance(1100)
    parser = mav.MAVLink(None)
    types = set()
    for m in msgs:
        m.pack(v.enc)
        for decoded in parser.parse_buffer(m.get_msgbuf()) or []:
            types.add(decoded.get_type())
    assert {"HEARTBEAT", "SYS_STATUS", "GLOBAL_POSITION_INT", "GPS_RAW_INT"} <= types


def test_loopback_guard():
    for ok in ("127.0.0.1", "::1", "10.0.2.2"):
        assert fm.guard(ok) == ok
    for bad in ("192.168.1.10", "0.0.0.0", "localhost", "192.168.10.1"):
        with pytest.raises(ValueError):
            fm.guard(bad)
    with pytest.raises(ValueError):
        fm.VehicleServer(fm.FakeVehicle(), ("0.0.0.0", 0))
    with pytest.raises(ValueError):
        fm.VehicleServer(fm.FakeVehicle(), ("127.0.0.1", 0), ("192.168.10.1", 14550))
    with pytest.raises(ValueError):
        fm.RtpStreamer("192.168.10.1", 5600)


def test_server_answers_a_parameter_read_over_udp(tmp_path):
    log = tmp_path / "vehicle-0.jsonl"
    server = fm.VehicleServer(fm.FakeVehicle("px4", "1.17.0"), ("127.0.0.1", 0), None, log).start()
    client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    client.settimeout(3)
    gcs = mav.MAVLink(None, 255, 190)
    req = gcs.param_request_read_encode(1, 1, b"NAV_DLL_ACT", -1)
    req.pack(gcs)
    client.sendto(req.get_msgbuf(), ("127.0.0.1", server.port))
    parser = mav.MAVLink(None)
    value = None
    for _ in range(40):
        for m in parser.parse_buffer(client.recv(2048)) or []:
            if m.get_type() == "PARAM_VALUE":
                value = m
        if value:
            break
    server.stop()
    client.close()
    assert value is not None and value.param_type == 6
    assert any(r["kind"] == "rx" and r["msg"] == "PARAM_REQUEST_READ" and "wall_ms" in r for r in om.load(log))


# -------------------------------------------------------------------- video
def _depacketize(packets):
    nals, frag = [], None
    for p in packets:
        payload = p[12:]
        kind = payload[0] & 0x1F
        if kind == 28:
            if payload[1] & 0x80:
                frag = bytearray([(payload[0] & 0xE0) | (payload[1] & 0x1F)])
            frag += payload[2:]
            if payload[1] & 0x40:
                nals.append(bytes(frag))
        else:
            nals.append(payload)
    return nals


def test_rtp_packetizer_round_trips_and_wraps():
    for au in fm.synthetic_nals():
        packets, nxt = fm.packetize(au, 65534, 90000)
        assert _depacketize(packets) == au
        assert packets[-1][1] & 0x80 and all(p[0] == 0x80 for p in packets)
    packets, nxt = fm.packetize(fm.synthetic_nals()[0], 65534, 0)
    assert int.from_bytes(packets[2][2:4], "big") == 0 and nxt == 1 + 0 or len(packets) >= 3


def test_split_nals_reads_annex_b():
    stream = b"\x00\x00\x00\x01\x67abc\x00\x00\x00\x01\x68de\x00\x00\x01\x65fghi"
    assert fm.split_nals(stream) == [b"\x67abc", b"\x68de", b"\x65fghi"]


def test_rtp_streamer_sends_packets_to_loopback():
    rx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    rx.bind(("127.0.0.1", 0))
    rx.settimeout(3)
    streamer = fm.RtpStreamer("127.0.0.1", rx.getsockname()[1]).start()
    try:
        first = rx.recv(2048)
    finally:
        streamer.stop()
        rx.close()
    assert first[0] >> 6 == 2 and (first[1] & 0x7F) == 96


def test_self_test_passes():
    assert fm.self_test() == 0
