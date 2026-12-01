"""Identifier lint (E2E plan section 2.1, phone-only plan W1-5).

Merges e2e/ids/*.yaml, then checks:
  - names follow <screen>.<element>[.<id>] and no id is declared in two files;
  - source files exist;
  - every mission.* and diag.* id is carried by both apps;
  - Maestro flows select only by id, use no text: selector and no bare-string selector command,
    and every id they use is declared. Files listed under `system_ui_subflows:` are exempt;
  - with --platform, each id the platform carries appears in its source files.
--only <prefix> limits every check to ids (declared or used) that start with the prefix.
"""
from __future__ import annotations

import argparse
import glob
import os
import re
import sys

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
NAME_RE = re.compile(r"^[a-z][A-Za-z0-9]*(\.([A-Za-z0-9-]+|<[a-z]+>))+$")
BOTH_PREFIXES = ("mission.", "diag.")
SELECTOR_COMMANDS = {"tapOn", "longPressOn", "doubleTapOn", "assertVisible", "assertNotVisible"}


def load_registry(root=ROOT):
    """Return (ids, system_subflows, errors). ids maps name to its entry plus '_file'."""
    ids, subflows, errors = {}, set(), []
    for path in sorted(glob.glob(os.path.join(root, "e2e", "ids", "*.yaml"))):
        rel = os.path.relpath(path, root).replace(os.sep, "/")
        try:
            data = yaml.safe_load(open(path)) or {}
        except yaml.YAMLError as e:
            errors.append(f"{rel}: invalid YAML: {e}")
            continue
        subflows.update(data.get("system_ui_subflows") or [])
        for name, entry in (data.get("ids") or {}).items():
            if name in ids:
                errors.append(f"{rel}: id {name} already declared in {ids[name]['_file']}")
                continue
            ids[name] = {**(entry or {}), "_file": rel}
    return ids, subflows, errors


def _sources(entry):
    s = entry.get("source")
    return [s] if isinstance(s, str) else list(s or [])


def _pattern(name):
    return re.compile("^" + re.sub(r"<[a-z]+>", "[^.]+", re.escape(name).replace("\\<", "<").replace("\\>", ">")) + "$")


def _literal(name):
    return name.split("<")[0]


def check_registry(ids, root, only=""):
    errors = []
    for name, e in ids.items():
        if only and not name.startswith(only):
            continue
        f = e["_file"]
        if not NAME_RE.match(name):
            errors.append(f"{f}: bad id name {name}")
        if name.startswith(BOTH_PREFIXES) and not (e.get("android") is True and e.get("ios") is True):
            errors.append(f"{f}: {name} must be carried by both android and ios")
        for src in _sources(e):
            if not os.path.exists(os.path.join(root, src)):
                errors.append(f"{f}: {name}: source {src} does not exist")
    return errors


def check_sources(ids, root, platform, only=""):
    errors = []
    for name, e in ids.items():
        if (only and not name.startswith(only)) or e.get(platform) is not True:
            continue
        lit = _literal(name)
        found = False
        for src in _sources(e):
            p = os.path.join(root, src)
            if os.path.isfile(p) and lit in open(p, errors="ignore").read():
                found = True
                break
        if not found:
            errors.append(f"{e['_file']}: {name} not found in its {platform} sources")
    return errors


def _walk(node, rel, used, errors, cmd=None):
    if isinstance(node, dict):
        for k, v in node.items():
            if k == "text":
                errors.append(f"{rel}: text: selector is not allowed")
            elif k == "id" and isinstance(v, str):
                used.add(v)
            elif k in SELECTOR_COMMANDS and isinstance(v, str):
                errors.append(f"{rel}: bare-string {k} ({v!r}) is not allowed")
            _walk(v, rel, used, errors, k)
    elif isinstance(node, list):
        for v in node:
            if isinstance(v, str) and cmd in SELECTOR_COMMANDS:
                errors.append(f"{rel}: bare-string {cmd} ({v!r}) is not allowed")
            _walk(v, rel, used, errors, cmd)


def check_flows(ids, subflows, root, only=""):
    errors = []
    pats = [(_pattern(n), n) for n in ids]
    files = sorted(glob.glob(os.path.join(root, "e2e", "maestro", "**", "*.yaml"), recursive=True))
    for path in files:
        rel = os.path.relpath(path, root).replace(os.sep, "/")
        if rel in subflows:
            continue
        used, errs = set(), []
        try:
            for doc in yaml.safe_load_all(open(path)):
                _walk(doc, rel, used, errs)
        except yaml.YAMLError as e:
            errs.append(f"{rel}: invalid YAML: {e}")
        errors.extend(errs)
        for u in sorted(used):
            if only and not u.startswith(only):
                continue
            if not any(p.match(u) for p, _ in pats):
                errors.append(f"{rel}: id {u} is not declared in e2e/ids")
    return errors


def run(root=ROOT, platform=None, only=""):
    ids, subflows, errors = load_registry(root)
    errors += check_registry(ids, root, only)
    if platform:
        errors += check_sources(ids, root, platform, only)
    errors += check_flows(ids, subflows, root, only)
    return errors


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--platform", choices=("android", "ios"))
    p.add_argument("--only", default="", help="limit checks to ids with this prefix")
    p.add_argument("--root", default=ROOT)
    a = p.parse_args(argv)
    errors = run(a.root, a.platform, a.only)
    for e in errors:
        print(e, file=sys.stderr)
    print(f"check_ids: {'FAILED, %d problem(s)' % len(errors) if errors else 'ok'}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
