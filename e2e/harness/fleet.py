"""Wrapper that runs ``scripts/demo_fake_fleet.py`` (ground station plus N fake edges) for an E2E run.

Everything binds to 127.0.0.1. The Android emulator reaches the dashboard at 10.0.2.2:5555 and the iOS simulator
at 127.0.0.1:5555. Each child's output goes to ``<log_dir>/<label>.log`` (``ground``, ``drone-1`` and so on).
"""

from __future__ import annotations

import os
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "demo_fake_fleet.py"
LOOPBACK = "127.0.0.1"


def build_command(n: int, log_dir: Path | str, dashboard_port: int = 5555, edge_port: int = 9000,
                  extra: tuple[str, ...] = (), python: str = sys.executable) -> list[str]:
    if not 1 <= n <= 16:
        raise ValueError("n must be between 1 and 16")
    return [python, str(SCRIPT), "--n", str(n), "--log-dir", str(log_dir), "--dashboard-port", str(dashboard_port),
            "--edge-port", str(edge_port), *extra]


def port_open(port: int, host: str = LOOPBACK) -> bool:
    with socket.socket() as s:
        s.settimeout(0.3)
        return s.connect_ex((host, port)) == 0


class Fleet:
    def __init__(self, n: int, log_dir: Path | str, dashboard_port: int = 5555, edge_port: int = 9000,
                 extra: tuple[str, ...] = ()):
        self.n = n
        self.log_dir = Path(log_dir)
        self.dashboard_port = dashboard_port
        self.argv = build_command(n, self.log_dir, dashboard_port, edge_port, extra)
        self.proc: subprocess.Popen | None = None

    def edge_logs(self) -> dict[str, Path]:
        return {f"drone-{k}": self.log_dir / f"drone-{k}.log" for k in range(1, self.n + 1)}

    def start(self, ready_timeout_s: float = 120.0) -> "Fleet":
        self.log_dir.mkdir(parents=True, exist_ok=True)
        self.proc = subprocess.Popen(self.argv, cwd=ROOT, start_new_session=True,
                                     stdout=(self.log_dir / "fleet.out").open("wb"), stderr=subprocess.STDOUT)
        deadline = time.monotonic() + ready_timeout_s
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError(f"fleet exited early with {self.proc.returncode}; see {self.log_dir}/fleet.out")
            if port_open(self.dashboard_port):
                return self
            time.sleep(0.5)
        self.stop()
        raise TimeoutError(f"dashboard port {self.dashboard_port} did not open in {ready_timeout_s} s")

    def stop(self, grace_s: float = 10.0) -> None:
        p, self.proc = self.proc, None
        if p is None or p.poll() is not None:
            return
        os.killpg(p.pid, signal.SIGTERM)
        try:
            p.wait(grace_s)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
            p.wait(5)

    def __enter__(self) -> "Fleet":
        return self.start()

    def __exit__(self, *exc) -> None:
        self.stop()
