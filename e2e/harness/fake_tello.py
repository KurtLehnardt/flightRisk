"""Fake Tello: a loopback UDP shim for the Android Search tab and the phone mission core's Tello link.

It applies Tello SDK verbs to the repository's simulated Tello (``FakeTelloController``), answers on the command
port (default 8889), sends state at 10 Hz to the state port (8890), streams the looped synthetic H.264 clip to
the video port (11111) after ``streamon``, and writes every received command to ``commands.jsonl``.

Scripted faults (``--faults a,b``):
  late_takeoff  the takeoff reply is delayed by ``late_takeoff_s``.
  imu_refusal   takeoff is refused with ``error No valid imu``.
  silence       after ``silence_after_s`` the shim stops replying, and stops sending state and video.
  drain         the battery falls by ``drain_pct_per_s`` percent per second once the first command arrives.
Independent of faults, a flying drone with no command for ``auto_land_s`` (15 s, like the real drone) lands
itself and logs an ``auto_land`` event.

Every address the shim binds or sends to goes through ``assert_loopback``: only 127.0.0.1, ::1 and 10.0.2.2.
"""

from __future__ import annotations

import argparse
import json
import socket
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))

from flightrisk.drone.tello import FakeTelloController  # noqa: E402

CLIP = ROOT / "e2e" / "fixtures" / "tello_testsrc2.h264"
ALLOWED_HOSTS = ("127.0.0.1", "::1", "10.0.2.2")
KNOWN_FAULTS = ("late_takeoff", "imu_refusal", "silence", "drain")
MOVES = ("up", "down", "left", "right", "forward", "back")
CHUNK = 1460


def assert_loopback(host: str) -> str:
    if host not in ALLOWED_HOSTS:
        raise ValueError(f"refusing non-loopback address {host!r}; allowed: {', '.join(ALLOWED_HOSTS)}")
    return host


def split_nals(data: bytes) -> list[bytes]:
    """Split an Annex B stream into NAL units, each keeping its start code."""
    starts = []
    i = 0
    while True:
        j = data.find(b"\x00\x00\x01", i)
        if j < 0:
            break
        starts.append(j - 1 if j > 0 and data[j - 1] == 0 else j)
        i = j + 3
    return [data[a:b] for a, b in zip(starts, starts[1:] + [len(data)])]


def nal_type(nal: bytes) -> int:
    off = 4 if nal[:4] == b"\x00\x00\x00\x01" else 3
    return nal[off] & 0x1F


class FakeTello:
    def __init__(self, host: str = "127.0.0.1", command_port: int = 8889, state_port: int = 8890,
                 video_port: int = 11111, log_dir: Path | str = ".", faults: tuple[str, ...] = (),
                 late_takeoff_s: float = 3.0, silence_after_s: float = 5.0, drain_pct_per_s: float = 5.0,
                 auto_land_s: float = 15.0, battery: int = 100, clip: Path = CLIP):
        unknown = set(faults) - set(KNOWN_FAULTS)
        if unknown:
            raise ValueError(f"unknown faults: {sorted(unknown)}")
        self.host = assert_loopback(host)
        self.state_dest = (self.host, state_port)
        self.video_dest = (self.host, video_port)
        self.faults = set(faults)
        self.late_takeoff_s = late_takeoff_s
        self.silence_after_s = silence_after_s
        self.drain_pct_per_s = drain_pct_per_s
        self.auto_land_s = auto_land_s
        self.clip = clip
        self.ctl = FakeTelloController(name="fake-tello", battery=battery)
        self.ctl.connect()
        self.sdk_mode = False
        self.streaming = False
        self._battery_f = float(battery)
        self._t0: float | None = None
        self._last_cmd = time.monotonic()
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._threads: list[threading.Thread] = []
        self.log_path = Path(log_dir) / "commands.jsonl"
        self.log_path.parent.mkdir(parents=True, exist_ok=True)
        self.log_path.write_text("")
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind((self.host, command_port))
        self.sock.settimeout(0.05)
        self.command_port = self.sock.getsockname()[1]
        self.out = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)

    # logging
    def _log(self, **rec) -> None:
        rec["t"] = round(time.time(), 3)
        with self._lock, self.log_path.open("a") as f:
            f.write(json.dumps(rec) + "\n")

    def _silent(self) -> bool:
        return ("silence" in self.faults and self._t0 is not None
                and time.monotonic() - self._t0 >= self.silence_after_s)

    # SDK verbs
    def handle(self, cmd: str) -> str | None:
        """Apply one SDK verb; return the reply text, or None when the real drone sends none."""
        parts = cmd.split()
        if not parts:
            return "error"
        verb, args = parts[0], parts[1:]
        if verb == "command":
            self.sdk_mode = True
            return "ok"
        if verb == "rc":
            if self.sdk_mode and len(args) == 4:
                try:
                    self.ctl.rc_control(*(int(a) for a in args))
                except ValueError:
                    pass
            return None
        if not self.sdk_mode:
            return "error"
        st = self.ctl.state
        if verb == "takeoff":
            if "imu_refusal" in self.faults:
                return "error No valid imu"
            if "late_takeoff" in self.faults:
                self._stop.wait(self.late_takeoff_s)
            return "ok" if self.ctl.takeoff() else "error"
        if verb == "land":
            self.ctl.land()
            return "ok"
        if verb == "emergency":
            self.ctl.land()
            return "ok"
        if verb == "streamon":
            self.streaming = True
            return "ok"
        if verb == "streamoff":
            self.streaming = False
            return "ok"
        if verb in MOVES and len(args) == 1 and args[0].isdigit():
            if not st.is_flying:
                return "error Not joystick"
            return "ok" if self.ctl.move(verb, int(args[0])) else "error"
        if verb in ("cw", "ccw") and len(args) == 1 and args[0].isdigit():
            if not st.is_flying:
                return "error Not joystick"
            self.ctl.rotate(int(args[0]) * (1 if verb == "cw" else -1))
            return "ok"
        queries = {"battery?": st.battery, "height?": f"{st.height}dm", "speed?": "10.0", "time?": f"{st.flight_time}s",
                   "temp?": "60~62C", "wifi?": "90", "sdk?": "20", "sn?": "FAKE0000000000"}
        if verb in queries:
            return str(queries[verb])
        return "error"

    def state_string(self) -> bytes:
        st = self.ctl.state
        return (f"pitch:0;roll:0;yaw:0;vgx:0;vgy:0;vgz:0;templ:60;temph:62;tof:{st.height};h:{st.height};"
                f"bat:{st.battery};baro:12.5;time:{st.flight_time};agx:0.00;agy:0.00;agz:-1000.00;\r\n").encode()

    # loops
    def _command_loop(self) -> None:
        while not self._stop.is_set():
            try:
                data, peer = self.sock.recvfrom(2048)
            except socket.timeout:
                continue
            except OSError:
                return
            if self._t0 is None:
                self._t0 = time.monotonic()
            self._last_cmd = time.monotonic()
            cmd = data.decode("utf-8", "replace").strip()
            if self._silent():
                self._log(cmd=cmd, reply=None, fault="silence")
                continue
            reply = self.handle(cmd)
            self._log(cmd=cmd, reply=reply)
            if reply is not None and not self._silent():
                self.sock.sendto((reply + "\r\n").encode() if reply.startswith(("error", "ok")) else reply.encode(), peer)

    def _state_loop(self) -> None:
        last = time.monotonic()
        while not self._stop.wait(0.1):
            now = time.monotonic()
            if "drain" in self.faults and self._t0 is not None:
                self._battery_f = max(0.0, self._battery_f - self.drain_pct_per_s * (now - last))
                self.ctl.state.battery = int(self._battery_f)
            last = now
            if self.ctl.state.is_flying and now - self._last_cmd >= self.auto_land_s:
                self.ctl.land()
                self._log(event="auto_land")
            if not self._silent():
                self.out.sendto(self.state_string(), self.state_dest)

    def _video_loop(self) -> None:
        nals = split_nals(self.clip.read_bytes()) if self.clip.exists() else []
        while not self._stop.is_set() and nals:
            for nal in nals:
                while not (self.streaming and not self._silent()):
                    if self._stop.wait(0.05):
                        return
                for i in range(0, len(nal), CHUNK):
                    self.out.sendto(nal[i:i + CHUNK], self.video_dest)
                if nal_type(nal) in (1, 5) and self._stop.wait(1 / 30):
                    return

    def start(self) -> "FakeTello":
        for fn in (self._command_loop, self._state_loop, self._video_loop):
            t = threading.Thread(target=fn, daemon=True)
            t.start()
            self._threads.append(t)
        return self

    def stop(self) -> None:
        self._stop.set()
        for t in self._threads:
            t.join(2)
        self.sock.close()
        self.out.close()

    def commands(self) -> list[dict]:
        return [json.loads(line) for line in self.log_path.read_text().splitlines() if line]


# self-test

def _ask(sock: socket.socket, port: int, cmd: str, wait: float = 2.0) -> str | None:
    sock.sendto(cmd.encode(), ("127.0.0.1", port))
    sock.settimeout(wait)
    try:
        return sock.recvfrom(2048)[0].decode().strip()
    except socket.timeout:
        return None


def _bound(timeout: float = 2.0) -> socket.socket:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("127.0.0.1", 0))
    s.settimeout(timeout)
    return s


def _self_test_base(tmp: Path) -> None:
    st, vid = _bound(), _bound()
    fake = FakeTello(command_port=0, state_port=st.getsockname()[1], video_port=vid.getsockname()[1],
                     log_dir=tmp / "base", auto_land_s=0.6).start()
    c = _bound()
    try:
        p = fake.command_port
        assert _ask(c, p, "takeoff") == "error", "verbs before 'command' must be refused"
        assert _ask(c, p, "command") == "ok"
        assert _ask(c, p, "forward 50") == "error Not joystick"
        assert _ask(c, p, "battery?") == "100"
        assert _ask(c, p, "streamon") == "ok"
        assert _ask(c, p, "takeoff") == "ok"
        assert _ask(c, p, "up 30") == "ok" and _ask(c, p, "cw 90") == "ok"
        c.sendto(b"rc 0 0 0 0", ("127.0.0.1", p))
        assert b"bat:100" in st.recvfrom(2048)[0], "state must stream"
        got = b""
        while len(got) < 20000:
            got += vid.recvfrom(2048)[0]
        assert got.startswith(b"\x00\x00\x00\x01"), "video must start at a start code"
        time.sleep(1.0)
        assert any(r.get("event") == "auto_land" for r in fake.commands()), "auto land after idle"
        assert _ask(c, p, "land") == "ok"
    finally:
        fake.stop()
    cmds = [r["cmd"] for r in fake.commands() if "cmd" in r]
    assert cmds[:3] == ["takeoff", "command", "forward 50"], cmds


def _fault_run(name: str, tmp: Path) -> None:
    st = _bound()
    kw = dict(command_port=0, state_port=st.getsockname()[1], video_port=1, log_dir=tmp / name, faults=(name,),
              late_takeoff_s=0.5, silence_after_s=0.4, drain_pct_per_s=50.0)
    fake = FakeTello(**kw).start()
    c = _bound()
    try:
        p = fake.command_port
        assert _ask(c, p, "command") == "ok"
        if name == "late_takeoff":
            t = time.monotonic()
            assert _ask(c, p, "takeoff", 3) == "ok"
            assert time.monotonic() - t >= 0.45, "takeoff reply must be late"
        elif name == "imu_refusal":
            assert _ask(c, p, "takeoff") == "error No valid imu"
            assert not fake.ctl.state.is_flying
        elif name == "silence":
            assert _ask(c, p, "battery?") == "100"
            time.sleep(0.6)
            assert _ask(c, p, "battery?", 0.5) is None, "silent drone must not reply"
        elif name == "drain":
            time.sleep(1.0)
            assert int(_ask(c, p, "battery?")) < 70, "battery must fall"
    finally:
        fake.stop()


def self_test(faults: list[str]) -> int:
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        _self_test_base(tmp)
        print("self-test base: ok")
        for f in faults:
            _fault_run(f, tmp)
            print(f"self-test fault {f}: ok")
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--faults", default="", help="comma-separated: " + ",".join(KNOWN_FAULTS))
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--command-port", type=int, default=8889)
    ap.add_argument("--state-port", type=int, default=8890)
    ap.add_argument("--video-port", type=int, default=11111)
    ap.add_argument("--log-dir", default="e2e-out/tello")
    ap.add_argument("--late-takeoff-s", type=float, default=3.0)
    ap.add_argument("--silence-after-s", type=float, default=5.0)
    ap.add_argument("--drain-pct-per-s", type=float, default=5.0)
    args = ap.parse_args(argv)
    faults = [f for f in args.faults.split(",") if f]
    unknown = set(faults) - set(KNOWN_FAULTS)
    if unknown:
        ap.error(f"unknown faults: {sorted(unknown)}")
    if args.self_test:
        return self_test(faults)
    fake = FakeTello(args.host, args.command_port, args.state_port, args.video_port, args.log_dir, tuple(faults),
                     args.late_takeoff_s, args.silence_after_s, args.drain_pct_per_s).start()
    print(f"fake tello on {args.host}:{fake.command_port}, log {fake.log_path}", flush=True)
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        fake.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
