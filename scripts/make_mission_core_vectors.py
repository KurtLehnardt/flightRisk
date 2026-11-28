#!/usr/bin/env python3
"""Driver for the generated golden vectors of the phone mission core (plan section 2.8).

Discovers every ``scripts/mission_vectors/*.py`` generator module (files starting with an underscore are skipped).
A generator module exposes ``OUTPUTS``, a dict of output file name to a zero-argument builder, and ``render(obj)``,
which turns a built object into the file text. The driver builds every output in memory and, with ``--check``,
fails on any difference from ``tests/fixtures/mission_core/`` (and on a missing file); with ``--write`` it
rewrites the files. Hand-authored files in that directory are not touched.

Usage: ``python scripts/make_mission_core_vectors.py --check`` or ``--write``.
"""

from __future__ import annotations

import argparse
import importlib.util
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GENERATORS = ROOT / "scripts" / "mission_vectors"
OUT_DIR = ROOT / "tests" / "fixtures" / "mission_core"


def discover() -> list[tuple[str, object]]:
    """The generator modules, in name order, each loaded from its path."""
    modules = []
    for path in sorted(GENERATORS.glob("*.py")):
        if path.name.startswith("_"):
            continue
        spec = importlib.util.spec_from_file_location("mission_vectors_" + path.stem, path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        modules.append((path.name, module))
    return modules


def build_all() -> dict[str, str]:
    """Output file name to its fresh text. Raises ``SystemExit`` on a malformed or clashing generator."""
    texts: dict[str, str] = {}
    owner: dict[str, str] = {}
    for file_name, module in discover():
        outputs = getattr(module, "OUTPUTS", None)
        render = getattr(module, "render", None)
        if not isinstance(outputs, dict) or not callable(render):
            raise SystemExit("%s must define OUTPUTS (a dict) and render()" % file_name)
        for name, builder in outputs.items():
            if name in owner:
                raise SystemExit("%s and %s both generate %s" % (owner[name], file_name, name))
            owner[name] = file_name
            texts[name] = render(builder())
    return texts


def _shown(path: Path) -> str:
    try:
        return str(path.relative_to(ROOT))
    except ValueError:
        return str(path)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="fail if a committed file differs from a fresh build")
    mode.add_argument("--write", action="store_true", help="rewrite every generated file")
    args = parser.parse_args(argv)
    status = 0
    for name, text in build_all().items():
        path = OUT_DIR / name
        if args.write:
            path.write_text(text, encoding="utf-8")
            print("wrote %s" % _shown(path))
        elif not path.exists():
            print("%s is missing" % _shown(path), file=sys.stderr)
            status = 1
        elif path.read_text(encoding="utf-8") != text:
            print("%s differs from a fresh build" % _shown(path), file=sys.stderr)
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main())
