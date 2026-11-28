"""Oracles for the fleet and the fake Tello. Each returns ``(ok, message)``; none raises on a failed check."""

from __future__ import annotations

import json
import re
from datetime import datetime
from pathlib import Path

LAND_ALL_MARKER = "emergency_land_all received from ground"
_TS = re.compile(r"(\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d(?:[.,]\d+)?)")


def _line_time(line: str) -> float | None:
    m = _TS.search(line)
    if not m:
        return None
    try:
        return datetime.fromisoformat(m.group(1).replace(",", ".").replace("T", " ")).timestamp()
    except ValueError:
        return None


def land_all_oracle(edge_logs: dict[str, Path], tapped_at: float, within_s: float = 5.0) -> tuple[bool, str]:
    """Every edge must have logged ``emergency_land_all`` within ``within_s`` of the tap (epoch seconds).

    Lines without a parseable timestamp count as seen but unmeasured, and pass only the "seen" half.
    """
    for drone, path in sorted(edge_logs.items()):
        if not Path(path).exists():
            return False, f"land-all oracle: {drone} has no log at {path}"
        hit = None
        for line in Path(path).read_text(errors="replace").splitlines():
            if LAND_ALL_MARKER in line:
                hit = line
                t = _line_time(line)
                if t is None or t >= tapped_at - 1.0:
                    break
        if hit is None:
            return False, f"land-all oracle: {drone} did not log emergency_land_all within {within_s:g} s"
        t = _line_time(hit)
        if t is not None and t - tapped_at > within_s:
            return False, f"land-all oracle: {drone} logged emergency_land_all {t - tapped_at:.1f} s after the tap"
    return True, "land-all oracle: every edge logged emergency_land_all"


def read_commands(path: Path | str) -> list[dict]:
    return [json.loads(l) for l in Path(path).read_text().splitlines() if l.strip()]


def commands_oracle(path: Path | str, expect: list[str], strict_order: bool = True) -> tuple[bool, str]:
    """The fake Tello's ``commands.jsonl`` must contain ``expect`` (verb prefixes) in order (default) or at all."""
    sent = [r["cmd"] for r in read_commands(path) if "cmd" in r and not r["cmd"].startswith("rc ")]
    if strict_order:
        i = 0
        for c in sent:
            if i < len(expect) and c.split()[0] == expect[i]:
                i += 1
        ok = i == len(expect)
    else:
        verbs = {c.split()[0] for c in sent}
        ok = all(e in verbs for e in expect)
    return ok, "tello commands ok" if ok else f"tello commands {sent} lack {expect}"


def emergency_oracle(path: Path | str) -> tuple[bool, str]:
    sent = [r["cmd"] for r in read_commands(path) if "cmd" in r]
    ok = "emergency" in sent or "land" in sent
    return ok, "tello got emergency or land" if ok else f"tello got neither emergency nor land: {sent}"
