#!/usr/bin/env python3
"""Check the phone code boundaries.

Rule 1: UI code never names a FACT parameter id or a Tello tuning id (``tello.*``, ``takeoff.*`` facts).
Rule 2: no drone-type branches outside ``drone/`` (Kotlin) and ``DroneLinks`` (Swift). Code that must know the
drone type is an adapter; everything else reads the profile the adapter declares.

Generated parameter files are exempt, as are comment lines. Exit 0 when clean, 1 with a list of hits.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path
from typing import Iterable, Optional

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

KM = "mobile/mission/src/main/kotlin/com/flightrisk/mission"
APP = "mobile/app/src/main/java/com/flightrisk/app"

#: Directories holding screens and string tables.
UI_DIRS = (f"{APP}/ui", "ios/FlightRisk/UI", "ios/FlightRiskGround/Sources/MissionUI")
#: Directories where a drone-type branch is not allowed (adapters live elsewhere).
BRANCH_DIRS = (KM, "ios/FlightRiskGround/Sources/MissionCore", "ios/FlightRiskGround/Sources/MissionUI",
               f"{APP}/ui", "ios/FlightRisk/UI")
#: Path fragments exempt from both rules.
EXEMPT = (f"{KM}/drone/", f"{KM}/params/", "Sources/MissionCore/Params/", "Sources/DroneLinks/")
SUFFIXES = {".kt", ".swift"}

_BRANCH = re.compile(
    r"(==|!=|===|!==)\s*\"?(tello|px4|ardupilot|mavlink)\b"
    r"|\bis(Tello|Px4|ArduPilot|Mavlink)\b"
    r"|\bcase\s+\.(tello|px4|ardupilot|mavlink)\b"
    r"|\bis\s+Tello\w*"
    r"|\bDroneType\b|\bdroneType\b",
    re.IGNORECASE,
)
_COMMENT = re.compile(r"^\s*(//|/\*|\*)")


#: The id prefix of the Tello development profile's rows, which UI code must never name.
DEV_PROFILE_PREFIX = "tello."


def fact_tokens() -> set[str]:
    """Registry ids a UI must never mention: every FACT row and every ``tello.*`` row."""
    from flightrisk.params import table

    tokens = set()
    for spec in table.TABLE:
        if spec.id.startswith(DEV_PROFILE_PREFIX) or any(e.value == "fact" for e in spec.edit.values()):
            tokens.add(spec.id)
    return tokens


def _files(root: Path, dirs: Iterable[str]) -> Iterable[Path]:
    for d in dirs:
        base = root / d
        if base.is_dir():
            for p in sorted(base.rglob("*")):
                if p.suffix in SUFFIXES and p.is_file():
                    yield p


def _exempt(rel: str) -> bool:
    return any(frag in rel for frag in EXEMPT)


def scan(root: Path = ROOT, tokens: Optional[set[str]] = None) -> list[str]:
    tokens = fact_tokens() if tokens is None else tokens
    hits: list[str] = []
    seen: set[tuple[str, int, str]] = set()
    for path in _files(root, UI_DIRS):
        rel = path.relative_to(root).as_posix()
        if _exempt(rel):
            continue
        for n, line in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
            for tok in tokens:
                if tok in line:
                    seen.add((rel, n, f"fact or Tello tuning id in UI code: {tok}"))
    for path in _files(root, BRANCH_DIRS):
        rel = path.relative_to(root).as_posix()
        if _exempt(rel):
            continue
        for n, line in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
            if not _COMMENT.match(line) and _BRANCH.search(line):
                seen.add((rel, n, "drone-type branch outside drone/ and DroneLinks"))
    for rel, n, why in sorted(seen):
        hits.append(f"{rel}:{n}: {why}")
    return hits


def main() -> int:
    hits = scan()
    for h in hits:
        print(h, file=sys.stderr)
    return 1 if hits else 0


if __name__ == "__main__":
    sys.exit(main())
