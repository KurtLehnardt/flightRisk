"""Generate the diagnostics vectors in tests/fixtures/diag/ from the Python reference.

Every module in scripts/diag_reference/ that defines ``OUTPUTS`` contributes files: a mapping from
the file name to a function that returns the JSON document. Run with ``--check`` to regenerate in
memory and fail on any difference from the committed files (the G-VEC gate), or with ``--write``
to rewrite them. The format is fixed (indent 1, ASCII only, a final newline) so the files diff
cleanly.
"""

from __future__ import annotations

import argparse
import importlib
import json
import pkgutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts"
OUT_DIR = ROOT / "tests" / "fixtures" / "diag"

if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))


def outputs() -> dict:
    """Every fixture file name mapped to its builder, in a stable order."""
    import diag_reference

    found: dict = {}
    for info in sorted(pkgutil.iter_modules(diag_reference.__path__), key=lambda i: i.name):
        module = importlib.import_module("diag_reference." + info.name)
        for name, build in getattr(module, "OUTPUTS", {}).items():
            if name in found:
                raise SystemExit("two modules build %s" % name)
            found[name] = build
    return dict(sorted(found.items()))


def render(obj) -> str:
    return json.dumps(obj, indent=1, ensure_ascii=True, allow_nan=False) + "\n"


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="fail if a committed file differs from a fresh build")
    mode.add_argument("--write", action="store_true", help="rewrite the files")
    args = parser.parse_args(argv)
    status = 0
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    for name, build in outputs().items():
        path = OUT_DIR / name
        text = render(build())
        if args.write:
            if not path.exists() or path.read_text(encoding="utf-8") != text:
                path.write_text(text, encoding="utf-8")
                print("wrote %s" % path.relative_to(ROOT))
        elif not path.exists() or path.read_text(encoding="utf-8") != text:
            print("%s differs from a fresh build; run scripts/make_diag_vectors.py --write" % path.relative_to(ROOT), file=sys.stderr)
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main())
